# Matriz de gates — 2026-11-30 (Phase III)

Rama `exp/abi-recovery`. Base `a67062e`.

| Gate | Resultado | Evidencia |
|---|---|---|
| BASE-01 | **DEMONSTRATED** | HEADs reproducidos; los cuatro gates anteriores verdes antes y después. **Nota:** `ISyMusic` estaba en `4ecb409` y ahora está en `f374256` (commit de otro agente, `dirty=0`); no se tocó |
| ISA-01 | **DEMONSTRATED** | `LDR (literal)` (0x581DFFE0 en `0x15a94`) en decoder/intérprete/WASM + 3 tests; `docs/ISA-01-REPORT.md` |
| ACCESSOR-01 | **DEMONSTRATED** (cobertura) · 0/5 con metadata completa | 5/5 traducen; 4/5 llegan a la metadata, pero el artefacto la marca `Incomplete` y el shim ahora falla en vez de inventar `Complete`; `ContentView` (camino rápido) sí es completa 16/16; `docs/ACCESSOR-01-REPORT.md` |
| ORACLE-01 | **DEMONSTRATED** | oráculo Swift 6.4 Linux ejecutable: `Empty 0/1/1`, `OneField 8/8/8`, `TwoFields 9/16/8`, `TrackMetadataLikeness 105/112/8`; `corpus/009_swift_layout_oracle/` |
| META-05 | **DEMONSTRATED** | causa raíz: `Incomplete = 0x00400000` (`MetadataValues.h:167`); los tipos con ese bit tienen size/stride placeholder y el shim ya no los devuelve como Complete. Validación de layout de un tipo con campos: **NOT_DEMONSTRATED** (requiere completar la metadata) |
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

> Completar la metadata de `TrackMetadata` es factible con los datos del
> artefacto: el field descriptor da 7 campos y sus tipos, y el layout resultante
> coincide con el oráculo (105/112/8, o el valor Darwin justificado).

Falsación: si algún campo requiere metadata a su vez incompleta (recursión que no
termina) o el field descriptor no basta para derivar offsets, la completitud no
se puede lograr estáticamente y hay que declarar el límite.
