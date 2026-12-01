# Procedencia de fuentes Swift

Fecha 2026-11-30. Rama `exp/abi-recovery`.

## Revisión consultada

`swiftlang/swift` rama `main`, descargada por HTTPS el 2026-11-30. No hay
checkout local de Swift en las rutas autorizadas (se buscó en
`~/Development`, `~/Development/ISyCo Git`, `~/.local/share`, `~/src`, `~/opt`,
profundidad 5, patrón `*/include/swift/ABI/Metadata.h`): **no existe**.

El toolchain local `swiftly 6.4.2` no incluye cabeceras ABI (solo
`usr/include/swift/{EmbeddedPlatform.h,ExecutorImpl.h,bridging}`).

Los ficheros se guardan en `docs/sources/` para que el análisis sea reproducible
sin red. **No se redistribuye ningún binario ni framework de Apple**; son
cabeceras y documentación del proyecto Swift (Apache-2.0 + runtime exception).

## Manifiesto

| Fichero | Bytes | SHA-256 (primeros 16) | Qué sostiene |
|---|---:|---|---|
| `ABI_Metadata.h` | 209 772 | `c50e2bda6532c0cc` | `MetadataResponse {const Metadata *Value; MetadataState State;}` |
| `MetadataValues.h` | 116 872 | `76aee936c34bc493` | `MetadataState` (Complete=0x00, NonTransitiveComplete=0x01, LayoutComplete=0x3F, Abstract=0xFF); `MetadataRequest : FlagSet<size_t>` con `State_bit=0, State_width=8` |
| `Runtime_Metadata.h` | 47 961 | `2cda20df88254fab` | firma `swift_getSingletonMetadata(MetadataRequest, const TypeContextDescriptor*) -> MetadataResponse` (líneas 227-230) |
| `RelativePointer.h` | 25 030 | `d9fcf1b37589c9ba` | offset con signo de 32 bits desde el campo; bit bajo = indirecto |
| `Mangling.rst` | 80 224 | `31aef64e35b3ffb8` | gramática de referencias simbólicas: `[0x01-0x17] .{4}` relativa, `[0x18-0x1F] .{8}` absoluta; kinds implementados `\x01` (directa) y `\x02` (indirecta); **un NUL puede ser parte del payload** |
| `TypeMetadata.rst` | 35 814 | `bb879f7735f51779` | VWT en `metadata[-1]`, kind en `[0]`, descriptor en `[1]`; estados y `incomplete` |

Rutas URL: `https://raw.githubusercontent.com/swiftlang/swift/main/<ruta>`.

## Toolchain productor del artefacto

- El IPA se construyó **en esta máquina** con `scripts/build-ipa.sh` (xtool +
  SDK Darwin `iPhoneOS27.3`), usando el toolchain local `swiftc 6.4.2`
  (`swift-6.4-RELEASE`). Eso es receta reproducible, no deducción.
- El artefacto **no contiene** cadena de versión de Swift (búsqueda en
  `strings` sin coincidencias). El campo `sdk 16.0` de `LC_BUILD_VERSION` viene
  del argumento `-platform_version`, no del SDK real.
- Clasificación: **INFERRED** que el compilador fue Swift 6.4.x; el ABI usado
  para el análisis está tomado de `main` y las estructuras citadas son estables
  desde Swift 5.x (los valores de `MetadataState` lo confirman en el artefacto).

## Decisiones sustentadas

1. `MetadataResponse` tiene **dos componentes**: metadata y **estado**, no la VWT.
2. La VWT se obtiene en `metadata[-1]` (contrato distinto, `TypeMetadata.rst`).
3. Un `MetadataRequest` de 0 es "complete + blocking"; el estado ocupa los bits
   0..7.
4. En `__swift5_typeref` sólo `\x01` y `\x02` son kinds implementados; el resto
   de `\x03-\x17` existe en la gramática pero el runtime no los implementa.
