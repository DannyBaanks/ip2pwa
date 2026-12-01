> **CORREGIDO POR META-05 (2026-11-30).** El layout reportado aquí es
> **incorrecto**: `ProviderSnapshot` tiene 5 campos almacenados, así que
> `size = 0` es imposible, y un struct vacío tiene `stride = 1`, no 0. Un
> oráculo Swift independiente (`docs/META-05-ORACLE-REPORT.md`) lo demuestra.
> Lo que sigue siendo cierto: el accessor ejecutado devuelve `x0`/`x1` como se
> describe, y el objeto tiene cabecera con kind y descriptor. Lo que **no**
> está demostrado es que `[-1]` sea la VWT ni que `size/stride` sean los leídos.
> Este informe se conserva como evidencia histórica del error.

# G08 — Metadata real de un tipo Swift acotado (META-02/03/04)

Fecha 2026-11-30. Base `ip2pwa@dfac6de`. Artefacto: `ISyWebKit-unsigned.ipa`,
sha256 `21d1d8a9…`.

Comandos: `ip2pwa meta <ipa> [--sym <filtro>]`, `ip2pwa translate …`,
`node tools/run_wasm.mjs`.

## Hipótesis

> El artefacto **ya contiene** la metadata de sus tipos no genéricos
> (`símbolos $s…Mf`). No hace falta construirla: basta emparejarla con su
> descriptor y devolverla con el estado coherente al request.

Falsación: si la metadata emparejada no tiene kind válido, no apunta a su
descriptor, o su VWT no es accesible desde el address point, la hipótesis cae.

## META-02 — ¿hay metadata estática recuperable?

Sí. El artefacto tiene 50 símbolos `$s…Mf` y 50 `$s…Mn`, emparejables por
prefijo. `ip2pwa meta` recorre todos los pares:

```
# descriptor   metadata_ap kind  desc_ptr[1] size stride flags vwt
0x100041f78    0x520b0     0x200 0x42f78     0     0      0x400000 0x52038
0x100041c70    0x4e358     0x200 0x42c70     16    16     …        0x4e2f0
```

Detalles que hubo que establecer, no suponer:

- El símbolo `Mf` apunta **al inicio de la asignación**, no al address point: el
  address point es la palabra cuyo campo siguiente ES el descriptor. Se busca en
  los desplazamientos 0/8/16/24/32 y se valida con esa igualdad.
- Los punteros internos del blob están codificados con **chained fixups** y
  quedan reubicados en `img.mem` (por eso `[1]` vale `0x42f78`, no el valor
  codificado).
- Layout de la VWT (`ValueWitness.def`): 8 testigos requeridos y **después**
  `size` (+0x40), `stride` (+0x48), `flags` (+0x50). Leerlos al principio da
  direcciones de funciones, que parecen números plausibles.

## META-03 — contrato del tipo elegido

`ISyWebKitCore.ProviderSnapshot` (struct vacío), descriptor `0x100041f78`:

| campo | valor observado | cómo se obtuvo |
|---|---|---|
| kind | `0x200` (Struct) | `MetadataKind` en el address point |
| descriptor | `0x42f78` (= guest del `Mn`) | campo `[1]` |
| VWT | `0x52038` | `*(metadata-1)` |
| size / stride | `0` / `0` | VWT +0x40 / +0x48 |
| alignment | `1` | `(flags & 0xFF) + 1` |
| estado | `Complete (0)` | segundo registro de retorno |
| identidad | estable entre llamadas | dos llamadas, mismo `x0` |

Un struct vacío es el caso más simple posible: size 0, stride 0, align 1. **No
se generaliza** a structs con campos, genéricos, clases ni protocolos.

## Ejecución (no sólo inspección)

`swift_getSingletonMetadata` se satisface con una tabla
descriptor → address point construida en tiempo de traducción. El stub sólo
responde para descriptores verificados; cualquier otro ejecuta `unreachable`.

```
ip2pwa translate <ipa> --sym '$s13ISyWebKitCore16ProviderSnapshotVMaTm' --out ...
IP2PWA_REGS=1 node tools/run_wasm.mjs .../program.wasm 0 0 274296
```

`274296` = `0x42f78`, el descriptor que el thunk recibe por `x2` (los `Tm`
reciben el descriptor como parámetro; invocarlos con 0 produce trap, que es
justo el control negativo que se ve abajo).

Resultado:

```
run1=336048 run2=336048 estable=true
x0=0x520b0 x1=0 kind=0x200 descriptor=0x42f78 vwt=0x52038 size=0 stride=0 align=1
```

`336048` = `0x520B0`, exactamente el address point de la recuperación estática
independiente.

## Control negativo

Mismo binario, misma entrada, `--no-meta` (tabla vacía):

```
RuntimeError: unreachable
```

El accessor no puede producir metadata y **falla**; no devuelve un valor
fabricado ni un `State = Complete` mentiroso.

## META-04 — memoria e identidad

- Sin allocator: se devuelve el objeto que ya está en la imagen.
- Direcciones guest (0x520b0, 0x52038) dentro de la memoria lineal; ningún
  puntero del host se filtra al módulo.
- Identidad estable entre llamadas repetidas (mismo `x0`).
- Descriptor no emparejado → `unreachable`, fallo seguro.

## MetadataRequest

Sólo se soporta `request == 0` (complete + blocking), que es el único que el
artefacto usa en sus 5 sitios. Cualquier otro valor de request no está
implementado y **no se interpreta**: el stub no lo mira, pero tampoco pretende
soportarlo. Ampliarlo exige evidencia primaria de los bits de no-bloqueo, que
hoy no hay.

## Limitaciones

- Un solo tipo, y el más simple: struct vacío.
- `size`/`stride` no se contrastan con un oráculo de compilador (TOOLCHAIN-01
  sigue bloqueado); se contrastan con la recuperación estática del mismo
  artefacto, que comparte origen. Es evidencia de coherencia, no de corrección
  independiente del layout.
- Los accessors de `AppModel` y `DiagnosticsView` no se traducen todavía
  (`UnsupportedInstruction`), así que la cobertura medida es 1 closure real, no
  las 5.
- No hay inicialización perezosa ni estados intermedios: el objeto ya está
  completo en la imagen.

## Veredicto

G08: **DEMONSTRATED** para un tipo acotado (struct vacío, `ProviderSnapshot`):
metadata auténtica del artefacto, estado coherente con el request, VWT accesible
en `metadata-1`, identidad estable y fallo seguro sin la capacidad. **No** se
generaliza a tipos con layout, genéricos ni clases.
