# Matriz de gates — 2026-11-30 (Phase III)

Rama `exp/abi-recovery`. Base `a67062e`.

| Gate | Resultado | Evidencia |
|---|---|---|
| BASE-01 | **DEMONSTRATED** | HEADs reproducidos; los cuatro gates anteriores verdes antes y después. **Nota:** `ISyMusic` estaba en `4ecb409` y ahora está en `f374256` (commit de otro agente, `dirty=0`); no se tocó |
| ISA-01 | **DEMONSTRATED** | `LDR (literal)` (0x581DFFE0 en `0x15a94`) en decoder/intérprete/WASM + 3 tests; `docs/ISA-01-REPORT.md` |
| ACCESSOR-01 | **DEMONSTRATED** 4/5 ejecutados | `DiagnosticsView`, `ContainerState`, `ProviderSnapshot`, `TrackMetadata` devuelven `x0`/`x1=0`; `AppModel` (clase) bloqueado por layout de clase; `docs/ACCESSOR-01-REPORT.md` |
| ORACLE-01 | **DEMONSTRATED** | oráculo Swift 6.4 Linux ejecutable: `Empty 0/1/1`, `OneField 8/8/8`, `TwoFields 9/16/8`, `TrackMetadataLikeness 105/112/8`; `corpus/009_swift_layout_oracle/` |
| META-05 | **DEMONSTRATED** (falsificación) | demuestra que el layout de G08 era falso: `ProviderSnapshot` tiene 5 campos; `stride=0` imposible; `[-1]` no es una VWT; `docs/META-05-ORACLE-REPORT.md`. Validación positiva de un tipo con campos: **NOT_DEMONSTRATED** |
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

> Para un tipo con campos (p. ej. `TrackMetadata`), el address point real y su
> VWT están en la imagen, y `size/stride/align` leídos allí coinciden con el
> oráculo (105/112/8).

Falsación: si no existe en la imagen ningún par `(105,112)` consecutivo ni
ninguna VWT con 8 testigos cuya primera entrada sea un puntero a código, el
modelo «metadata estática completa» es falso para estos tipos y hay que pasar a
metadata instanciada por el runtime.
