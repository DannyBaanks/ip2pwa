# G07 — Referencias externas y fixups (EXT-01 / EXT-02 / EXT-03)

Fecha 2026-11-30. Base `ip2pwa@9d8a543`, rama `exp/abi-recovery`.
Artefacto: `ISyWebKit-unsigned.ipa`, sha256 `21d1d8a9…`.
Comandos: `ip2pwa extrefs <ipa>` y `tools/extrefs_report.sh <ipa>`.

## Hipótesis

> Las 1112 referencias indirectas de `__swift5_typeref` no son todas
> descriptores locales: la mayoría son referencias a tipos de otras imágenes,
> y se pueden clasificar por el estado real de su slot, no por si la aritmética
> cae en memoria mapeada.

Falsación: si no aparecen binds con nombre de símbolo, o si no se puede separar
lo interno de lo externo, la clasificación no vale.

## Corrección de una métrica anterior

El informe de TYPEREF-01 reportó `1112/1112` resolubles. Eso medía sólo que la
aritmética `slot + contenido` caía en memoria mapeada — un slot sin enlazar
apunta a sí mismo y "resuelve" trivialmente. La descomposición real es:

| estado | referencias | qué significa |
|---|---:|---|
| `bind` | **1046** | el slot es una entrada GOT enlazada a un símbolo importado (`_$s…Mn`), con nombre |
| `descriptor_interno` | **43** | el slot apunta a un descriptor de esta imagen |
| `nombre_manglado` | **23** | el slot apunta a texto manglado (el runtime resuelve por nombre) |
| sin clasificar | **0** | |
| total | 1112 | coincide exactamente con el scanner |

Sólo **43** son descriptores locales. El 96 % de las referencias indirectas son
dependencias externas.

## EXT-01 — clasificación (contadores completos)

```
fixups: ptr_format=2 chained=1394 classic_rebases=0 bind_slots=935 got=935
bind=1046  descriptor_interno=43  nombre_manglado=23  no_resueltas=0
```

### Dependencias por framework (84 símbolos únicos, demangler oficial)

| módulo | símbolos |
|---|---:|
| SwiftUI | 60 |
| Swift | 11 |
| tipos de retorno opacos (`<<opaque return type of …`) | 6 |
| Foundation | 2 |
| Dispatch | 2 |
| Combine | 2 |
| CoreGraphics | 1 |

`swift-demangle` no falló en ninguno de los 84 (`sin demanglear: 0`).

Ninguna de estas dependencias se simula. Se identifican y se declaran.

## EXT-02 — mecanismo de fixups del artefacto

Del propio cargador (`image.zig`), no deducido:

- `chained fixups`: **1394** punteros reubicados.
- `classic rebases`: **0** (no hay `LC_DYLD_INFO` clásico en uso).
- `bind_slots`: **935**, todos con nombre (`got=935`).
- `ptr_format=2` (formato de puntero del artefacto, según el parser).

No hay referencias absolutas (`0x18–0x1F`) en `__swift5_typeref`; las externas
llegan por slot indirecto, no por puntero absoluto. Por eso la métrica anterior
de "absolutas = 0" no implicaba "sin dependencias externas".

## EXT-03 — fixture de dos imágenes

`corpus/008_two_image/`: `libA.c` define `fixture_callee`, `libB.c` lo llama.

```
ld64.lld -dylib -install_name @rpath/libA.dylib -o libA.dylib A.o
ld64.lld -dylib -install_name @rpath/libB.dylib -o libB.dylib B.o -L. -lA
```

`libB` declara la dependencia (`LC_LOAD_DYLIB name @rpath/libA.dylib`) e
`ip2pwa needs libB.dylib --sym fixture_caller` responde:

```
  functions=1 instructions=6 externals=1
  necesita simbolo: _fixture_callee
  ABI: undetermined (sin contrato declarado)
  => NOT_RUNNABLE: faltan dependencias
```

Es decir: slot localizado, import identificado y símbolo nombrado, con la
imagen propietaria declarada. **No** se declara resuelto en el sentido
semántico: ip2pwa no carga `libA` ni ejecuta `fixture_callee`.

## Dimensiones del gate (no se agrupan)

| nivel | estado |
|---|---|
| 1. slot interno localizado | DEMONSTRATED |
| 2. puntero indirecto interpretado | DEMONSTRATED |
| 3. import identificado (símbolo + imagen) | DEMONSTRATED |
| 4. símbolo externo resuelto en ejecución | **NOT_DEMONSTRATED** |
| 5. entidad externa semánticamente disponible | **NOT_DEMONSTRATED** |

## Limitaciones

- No hay cargador de imágenes múltiples: ip2pwa identifica la dependencia y se
  detiene. Ejecutar código de SwiftUI/Foundation queda fuera de alcance por
  diseño (no se redistribuyen ni se simulan).
- Los 6 tipos de retorno opacos no se pueden resolver sin el módulo productor.
- No se ha probado un bind malformado ni una referencia weak sin resolver:
  quedan como capacidades no ejercitadas, no como capacidades demostradas.

## Veredicto

G07: **DEMONSTRATED** para clasificación e identificación de dependencias
externas (niveles 1–3) sobre el artefacto real y sobre un fixture de dos
imágenes propio. **NOT_DEMONSTRATED** para resolución semántica de esas
dependencias (niveles 4–5).
