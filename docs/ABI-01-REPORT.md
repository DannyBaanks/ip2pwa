# ABI-01 — MetadataResponse y `swift_getSingletonMetadata`

Fecha 2026-11-30. Artefacto: `ISyWebKit-unsigned.ipa`, sha256 `21d1d8a9…`,
producido localmente (ver `SOURCES-PROVENANCE.md`).

## Corrección

El informe anterior decía que el segundo registro de retorno era un puntero a la
ValueWitnessTable. **Es falso.** La fuente primaria
(`docs/sources/ABI_Metadata.h`, sha `c50e2bda…`) define:

```cpp
struct MetadataResponse {
  const Metadata *Value;
  MetadataState State;
};
```

Y el comentario del propio fichero: *"functions returning this type must use
SWIFT_CC so that the components are returned as separate values"* → **x0 = Value,
x1 = State**.

La VWT no se devuelve: está en `metadata[-1]` (`TypeMetadata.rst` §Common
Metadata Layout). Es un contrato distinto.

Entidades, ya separadas:

| entidad | qué es | dónde vive |
|---|---|---|
| `MetadataRequest` | `FlagSet<size_t>`; bits 0..7 = estado pedido; 0 = complete+blocking | **x0 a la entrada** |
| `TypeContextDescriptor *` | descriptor del tipo | **x1 a la entrada** (camino lento) |
| `Metadata *` | address point de la metadata | **x0 a la salida** |
| `MetadataState` | estado alcanzado (0 = Complete) | **x1 a la salida** |
| `ValueWitnessTable *` | tabla de testigos | `*(metadata - 1)`, nunca en un registro de retorno |

## Evidencia en el artefacto (no deducida)

Hay **cinco** llamadas en todo el binario, todas al stub `0x100038674`:

```
0x10000671c  bl  0x100038674
0x100014ab8  bl  0x100038674
0x10001ce58  bl  0x100038674
0x1000267ec  bl  0x100038674
0x10003619c  bl  0x100038674
```

(Un `grep -m2` anterior me hizo reportar sólo dos; el gate las recorre todas y
ese número era un error de medición, no del artefacto.)

Contexto idéntico en las dos (aquí la de `DiagnosticsViewVMa`, 0x1000066f0):

```
1000066f0:  mov  x8, x0          ; guarda el REQUEST
1000066f8:  ldr  x0, #literal    ; caché de metadata
1000066fc:  cbz  x0, slow
100006700:  mov  x1, #0x0        ; <-- State = Complete(0)
100006704:  ret                  ; devuelve {x0=metadata, x1=state}
slow:
100006710:  adr  x1, #243068     ; <-- DESCRIPTOR
100006718:  mov  x0, x8          ; <-- REQUEST
10000671c:  bl   _swift_getSingletonMetadata
```

Y el llamador del accessor (0x100004aa8):

```
100004aa4:  mov  x0, #0x0        ; request = 0  (complete + blocking)
100004aa8:  bl   ...StateVMa     ; -> x0 = metadata, x1 = state
100004aac:  mov  x2, x0
100004ab0:  ldur x8, [x0, #-8]   ; VWT = *(metadata - 1)
100004ab4:  ldr  x8, [x8, #0x10] ; slot de la VWT
```

Dos formas de pasar el descriptor, ambas con el mismo contrato de retorno:

```
; accessor de tipo local (descriptor inmediato)
100006710:  adr  x1, #243068
100006714:  nop                    ; relleno del pool de literales
100006718:  mov  x0, x8            ; request
10000671c:  bl   _swift_getSingletonMetadata

; descriptor recibido como parámetro (viene en x2)
10001ce50:  mov  x0, x8            ; request
10001ce54:  mov  x1, x2            ; descriptor
10001ce58:  bl   _swift_getSingletonMetadata
```

Cada registro aparece con su papel: el request en x0 antes, el descriptor en x1,
la metadata y el estado al volver, y la VWT leída desde `metadata-1`.

## Por qué el shim anterior reventaba

El shim era un cuerpo vacío: devolvía con **x0 = request (0)** y **x1 =
descriptor**. El llamador hacía `ldur x8, [x0, #-8]` = `[0 - 8]` → dirección no
mapeada → fault.

No era "falta calcular metadata": era **ABI inválido**. Ambas cosas son ciertas,
pero el orden importa.

## Gate ABI-01

Reproducible con:

```
ip2pwa abi01 <ipa>
```

Comprueba mecánicamente, sobre las palabras crudas de `__TEXT` (sin decodificar
por bloques, para no depender del pool de literales):

1. que cada `bl` al stub vaya precedido de `mov x0, xN` (request desde registro,
   no una dirección);
2. que `x1` sea el descriptor, ya por `adr x1, imm` (con destino mapeado) ya por
   `mov x1, xN` cuando el descriptor llega como parámetro;
3. que en el mismo accessor exista el camino rápido `movz x1,#0 ; ret` (estado
   Complete) alcanzable antes de la llamada;
4. que exista un consumidor que lea `ldur xN, [x0, #-8]` sobre el retorno de una
   llamada (VWT en `metadata-1`).

Salida real (2026-11-30, IPA sha256 `21d1d8a9…`):

```
  [1] stub 0x39674 (vm 0x100038674)  PASS
  [2] bl 0x10000671c: x0<-reg [PASS] | x1=adr [PASS] | fastpath [PASS]
  [2] bl 0x100014ab8: x0<-reg [PASS] | x1=adr [PASS] | fastpath [PASS]
  [2] bl 0x10001ce58: x0<-reg [PASS] | x1=reg [PASS] | fastpath [PASS]
  [2] bl 0x1000267ec: x0<-reg [PASS] | x1=reg [PASS] | fastpath [PASS]
  [2] bl 0x10003619c: x0<-reg [PASS] | x1=adr [PASS] | fastpath [PASS]
  [4] VWT=metadata-1 tras llamada: 344 sitios [PASS]
  resumen: calls=5 x0_from_reg=5 x1_descriptor=5 fastpath=5 vwt=344
  -> ABI-01 PASS
```

Las cinco entidades quedan separadas: `MetadataRequest` entra en x0; el
`TypeContextDescriptor` entra en x1 (3 por `adr`, 2 por registro); la `Metadata`
sale en x0; el `MetadataState` sale en x1; y la `ValueWitnessTable` no viaja en
ningún registro de retorno, se lee en `metadata-1`.

Clasificación: **DEMONSTRATED** para las cinco entidades citadas.

Límite: la comprobación [4] cuenta cualquier `ldur [x0,#-8]` sobre el retorno de
una llamada, no sólo el retorno de este accessor; es evidencia de la convención
`metadata-1`, no una prueba de un tipo concreto. La prueba por tipo es META-01,
que sigue **NOT_DEMONSTRATED**.
