# Matriz de gates — 2026-11-30

Rama `exp/abi-recovery` de `ip2pwa`. Baseline `1ba3dc5`.

| Gate | Criterio | Clasificación | Evidencia |
|---|---|---|---|
| G01 | Baseline reproducido | **DEMONSTRATED** | HEADs `ip2pwa 1ba3dc5`, `ISyMusic 4ecb409`, `ISyWebKit 003c547` (4 ficheros ajenos); `tools/gate.sh` y `tools/isywebkit_gate.sh` verdes antes y después |
| G02 | Fuentes Swift identificadas y fijadas | **DEMONSTRATED** | `docs/SOURCES-PROVENANCE.md`; 6 ficheros con SHA-256 en `docs/sources/` |
| G03 | `MetadataResponse` correctamente interpretado | **DEMONSTRATED** | `docs/ABI-01-REPORT.md`; `ip2pwa abi01` → PASS (5 llamadas, x0=request, x1=descriptor, retorno x0=metadata/x1=state) |
| G04 | Scanner typeref validado con fixtures | **DEMONSTRATED** (léxico) / **NOT_DEMONSTRATED** (semántica) | 9/9 fixtures en `src/typeref.zig`; `docs/TYPEREF-01-REPORT.md` §3 |
| G05 | Resolución Mach-O acotada y segura | **DEMONSTRATED** | `src/image.zig` (segmentos, rangos, overflow, rebases/chained fixups ya demostrados); toda referencia se valida contra segmentos mapeados |
| G06 | Denominador de métricas verificable | **DEMONSTRATED** | Definido por la gramática: 1 269 referencias; kinds implementados 1 210; no soportados 59 |
| G07 | Referencias externas clasificadas | **NOT_DEMONSTRATED** | No hay referencias absolutas (`0x18..0x1F`) en `__swift5_typeref` de este artefacto; sin caso, no se puede clasificar |
| G08 | Metadata real de un tipo acotado | **NOT_DEMONSTRATED** | No se intentó producir metadata; el contrato de retorno está demostrado, la construcción no |
| G09 | ABI ARM64 preservada en WASM | **NOT_DEMONSTRATED** | El retorno de dos valores (x0,x1) **no** se emite todavía; requiere multi-valor wasm o convención por memoria. No se afirma nada |
| G10 | Nueva ejecución semántica demostrada | **NOT_DEMONSTRATED** | Depende de G08/G09; no se ejecutó ruta nueva |
| G11 | Gates anteriores sin regresiones | **DEMONSTRATED** | `GATE PASSED` en corpus (5 rutas, O0+O2, control negativo diverge) y en artefacto real (6 vectores) |
| G12 | Tres repos funcionales sin modificación | **DEMONSTRATED** | `ISyMusic 4ecb409 dirty=0`; `ISyWebKit 003c547 dirty=4` (los 4 ajenos, sin tocar); iLoader Music no se abrió |

## Lo que este turno cambia de verdad

1. **Corrección de un error propio**: el segundo registro de `MetadataResponse`
   no es la VWT, es `MetadataState`. La VWT vive en `metadata-1`.
2. **ABI-01 demostrado con el propio artefacto** y con un gate reproducible
   (`ip2pwa abi01`), no con una hipótesis.
3. **Typeref con formato real**: las dos hipótesis previas (9,4 % y 0,2 %) se
   sustituyen por un léxico derivado de la gramática, con 100 % de resolución
   sobre kinds implementados y un denominador independiente del resultado.
4. **Un dato falso corregido**: eran 5 llamadas a `swift_getSingletonMetadata`,
   no 2 (error de medición por `grep -m2`).

## Lo que este turno NO demuestra

- Que una clausura bloqueada ya ejecute (G10).
- Que se pueda producir metadata válida (G08).
- Que WASM preserve el retorno de dos valores (G09).
- Exactitud de delimitación byte a byte del typeref: no hay implementación de
  referencia con la que comparar; sólo se demuestra que 1 210/1 210 destinos de
  kind implementado resuelven a mapeos válidos.

## Riesgos residuales

1. **`MetadataRequest` no trivial.** El artefacto usa siempre request `0`
   (complete+blocking). Valores con bits de no-bloqueo no se han observado ni
   implementado; asumirlos sería inventar.
2. **Estado no consumido.** En la ruta observada el llamador ignora x1 y usa
   directamente `metadata[-1]`. Un tipo cuya metadata no esté completa haría
   eso incorrecto; sin embargo hoy no se produce metadata alguna.
3. **59 kinds no soportados** en `__swift5_typeref`: si alguna clausura depende
   de uno, seguirá bloqueada. Están enumerables por posición.
4. **`__swift5_typeref` es una sección; `__swift5_reflstr` es otra.** El nombre
   manglado completo de una referencia vive en `__swift5_typeref` como flujo de
   bytes, pero los strings de reflexión pueden contener referencias también. No
   se ha medido esa segunda sección.
5. **`descriptor.Name` no es fiable en este artefacto** (98/98 nombres planos).
   Cualquier ruta que derive el nombre manglado del descriptor producirá basura
   plausible; hay que usar la tabla de símbolos (`$s…Mn`). Ver
   `docs/TYPEREF-01-REPORT.md` §7.
6. **Productor**: el ABI se tomó de `main`; el artefacto se construyó con Swift
   6.4.2 local. Las estructuras citadas son estables desde Swift 5.x, pero la
   coincidencia exacta de versión es INFERRED, no demostrada.

## Próximo experimento falsable

El que propuse en el informe original —"el `Name` del descriptor permite
reconstruir el nombre manglado"— **fue ejecutado y FALSIFICADO en su primer
paso**: 98/98 descriptores devuelven nombres planos (`ContentView`,
`ErrorBanner`) donde `TypeMetadata.rst:371` exige nombre manglado. Ver
`docs/TYPEREF-01-REPORT.md` §7. La prueba que separa "el productor los emite
así" de "el enlazador los reescribe" es compilar un `.o` mínimo con el mismo
toolchain; hoy está **bloqueada** por `error: no such module 'SwiftShims'`
(falta el juego de flags de xtool).

Hipótesis vigente y falsable, sin depender de ese compilador:

> El registro de tipos puede indexarse por el símbolo `$s…Mn` de la tabla de
> símbolos y no por `descriptor.Name`.

Falsación: reconstruir el mismo conjunto de tipos por ambas vías sobre este
artefacto y comprobar que la vía `$s…Mn` cubre al menos todos los tipos que la
vía `Name` cubre, sin colisiones, y que sus nombres demanglean con
`swift-demangle` (oráculo independiente ya disponible). Si la cobertura por
símbolo es menor, la hipótesis cae.

