# Matriz de gates — 2026-11-30 (Phase III)

Rama `exp/abi-recovery`. Base `a67062e` + META-06.

| Gate | Resultado | Evidencia |
|---|---|---|
| BASE-01 | **DEMONSTRATED** | HEADs reproducidos; los cuatro gates anteriores verdes antes y después. **Nota:** `ISyMusic` estaba en `4ecb409` y ahora está en `f374256` (commit de otro agente, `dirty=0`); no se tocó |
| ISA-01 | **DEMONSTRATED** | `LDR (literal)` (0x581DFFE0 en `0x15a94`) en decoder/intérprete/WASM + 3 tests; `docs/ISA-01-REPORT.md` |
| ACCESSOR-01 | **DEMONSTRATED** (cobertura) · 0/5 con metadata completa | 5/5 traducen; 4/5 llegan a la metadata, pero el artefacto la marca `Incomplete` y el shim ahora falla en vez de inventar `Complete`; `ContentView` (camino rápido) sí es completa 16/16; `docs/ACCESSOR-01-REPORT.md` |
| ORACLE-01 | **DEMONSTRATED**, con corrección | oráculo Swift 6.4 Linux ejecutable: `Empty 0/1/1`, `OneField 8/8/8`, `TwoFields 9/16/8`, `TrackMetadataLikeness 105/112/8`; `corpus/009_swift_layout_oracle/`. **Corrección META-06:** `ProviderSnapshotLikeness 171/176` no describía al tipo real (usaba `PlaybackLikeness` 3×Int y `CapabilitiesLikeness` 3×Bool); los reales son `PlaybackSnapshot` 33/40 y `ProviderCapabilities` 7/7, luego el valor correcto es **184/184** |
| META-05 | **DEMONSTRATED** | causa raíz: `Incomplete = 0x00400000` (`MetadataValues.h:167`); los tipos con ese bit tienen size/stride placeholder y el shim ya no los devuelve como Complete |
| META-06 | **DEMONSTRATED** | el bloqueo queda caracterizado: los 4 tipos declaran `initKind=1` (`SingletonMetadataInitialization`) y su `CompletionFunction` vale 0 en el archivo — el completer vive en `libswiftCore`, no en la imagen. El `FieldDescriptor` **no contiene offsets**: sólo `{Flags, MangledTypeName, FieldName}`. `docs/META-06-COMPLETITUD-REPORT.md` |
| LAYOUT-01 | **INFERRED** (gate `GATE PASSED`) | modelo elemental `String=16, String?=16, URL?=16, Int=8, Int?=9, Bool=1, Double?=9`, align = máximo de los campos. Reproduce **5/5** tipos completos con campos del artefacto (`ProviderCapabilities 7/7`, `PlaybackProbe 2/2`, `PlaybackSnapshot 33/40`, `BrowserConfiguration 43/48`, `PageMetadata 136/136`). De ahí `TrackMetadata = 105/112`. Gate: `tools/layout_gate.sh` + `tools/check_layout.mjs` |
| G07.4 | **NOT_DEMONSTRATED** | no se implementó resolución efectiva entre imágenes; sólo identificación (fase anterior) |
| G07.5 | **NOT_DEMONSTRATED** | sin ejecución semántica externa |
| G09+ | **DEMONSTRATED** parcial | el retorno de dos registros se preserva en rutas reales adicionales: los 4 accessors ejecutados devuelven `x0` y `x1=0` |
| CLOSURE-02 | **NOT_DEMONSTRATED** | no se revalidó el catálogo de 994 ni se midió el bloqueo por capacidad |
| G10 | **NOT_DEMONSTRATED** | ninguna función con contrato semántico y oráculo independiente |
| REGRESSION-01 | parcial | 3 tests nuevos de la instrucción; los 4 defectos WASM siguen cubiertos sólo por `two_reg_gate.sh`, sin prueba individual |
| SECURITY-01 | **DEMONSTRATED** (sin cambios) | modelo de memoria y fail-closed intactos; la tabla descriptor→metadata sólo responde a descriptores verificados |
| G11 | **DEMONSTRATED** | corpus + artefacto real + two-reg + typeid verdes |
| G12 | **DEMONSTRATED** | iLoader Music no se abrió; ISyMusic e ISyWebKit sin cambios propios |

## Correcciones a la evidencia histórica

1. **G08 (fase anterior)**: `size=0/stride=0` para `ProviderSnapshot` y
   `TrackMetadata` eran **falsos**. META-05 los reclassifica a FAILED. El error
   vino de asumir que `Mf` es el address point y que `[-1]` es la VWT, sin
   contrastar con el fuente del tipo.
2. **ACCESSOR-01**: la coincidencia `x0 == address point` es **circular**
   (ambos salen de `Mf`); demuestra concordancia tabla/accessor, no validez del
   objeto.
3. **Baseline**: `ISyMusic` se movió de `4ecb409` a `f374256` por otro agente
   durante el turno. No es una modificación de este trabajo.

## Riesgos residuales

1. No se sabe qué es exactamente `Mf` para estos tipos (patrón, caché o address
   point). Es el bloqueo central de META-05.
2. `AppModel` es clase: su metadata no sigue el layout de struct.
3. TOOLCHAIN-01 sigue parcialmente abierto: oráculo Linux sí, Mach-O Darwin no.
4. G07.4/G07.5 sin empezar: la frontera de vinculación externa no está
   demostrada.
5. Los 4 defectos WASM de la fase anterior no tienen prueba individual.

## Próximo experimento falsable

> El modelo elemental de LAYOUT-01 se sostiene contra **todos** los tipos
> completos con campos del artefacto, incluidos los que mezclan `class`,
> `Array`, `Dictionary` y `enum` con payload.

Estado tras META-06: la premisa anterior («el field descriptor basta para
derivar offsets») **quedó falsada** — el record no contiene offsets. La vía que
sí funciona es calibrar contra los tipos completos del propio binario.

Falsación: si un tipo completo con un campo compuesto no resuelto (`class`,
`Array`, `Dictionary`, enum con payload) no cuadra con el modelo, el modelo es
incompleto y `TrackMetadata = 105/112` deja de ser sostenible como INFERRED.
Hay 40 tipos completos en la imagen, así que la prueba es ampliable sin salir
del artefacto.

### Lo que NO se puede hacer

Completar la metadata en runtime: el `MetadataCompleter` de los 4 tipos
incompletos es un GOT slot a 0 en el archivo. Requiere `libswiftCore` o el
toolchain Apple (TOOLCHAIN-01 sigue abierto: el SDK iPhoneOS27.3 exige
`swiftlang-6.4.2`, no el `swift-6.4.2-RELEASE` de Linux).
