# Matriz de gates — 2026-11-30 (Phase II)

Rama `exp/abi-recovery`. Base del turno `1569a67`; HEAD al cerrar: ver
`git log`.

| Gate | Resultado | Evidencia |
|---|---|---|
| G01 baseline | **DEMONSTRATED** | HEADs registrados; `tools/gate.sh` y `tools/isywebkit_gate.sh` verdes antes y después de cada fase |
| G02 fuentes | **DEMONSTRATED** | `docs/SOURCES-PROVENANCE.md` + `docs/sources/` (7 ficheros con SHA-256) |
| G03 MetadataResponse | **DEMONSTRATED** | `ip2pwa abi01` → PASS (5 llamadas, x0/x1 separados) |
| G04 identidad de tipos | **DEMONSTRATED** (nominal) | `tools/typeid_oracle.sh`: 98/98 identidad == demangler, 0 discrepancias; negativo 1 discrepancia; artefacto sin símbolos 98/98. `docs/G04-TYPEID-REPORT.md` |
| G05 Mach-O | **DEMONSTRATED** | segmentos/rangos/overflow; toda referencia validada contra memoria mapeada |
| G06 denominador | **DEMONSTRATED** | gramática define 1269 referencias; 1210 de kinds implementados; 59 no soportadas |
| G07 externas | **DEMONSTRATED** niveles 1–3 · **NOT** 4–5 | 1112 indirectas = 1046 bind + 43 descriptor + 23 nombre, 0 sin clasificar; fixture de dos imágenes identifica `_fixture_callee`. `docs/G07-EXTERNAL-REFS-REPORT.md` |
| G08 metadata | **DEMONSTRATED** para un tipo acotado | `ProviderSnapshot`: accessor real devuelve `0x520b0`, State 0; VWT en `-8`; negativo `--no-meta` trap. `docs/G08-METADATA-REPORT.md` |
| G09 retorno múltiple | **DEMONSTRATED** (fixtures) | `tools/two_reg_gate.sh`: 24 casos O0/O2, native == interp == wasm en x0 **y** x1; negativo sin contrato falla. `docs/G09-MULTI-REG-REPORT.md` |
| G10 nueva ejecución semántica | **NOT_DEMONSTRATED** | el accessor ejecutado valida metadata, pero su "resultado" es el propio objeto de metadata. No hay aún función del artefacto con oráculo externo independiente ejecutada de extremo a extremo |
| G11 sin regresiones | **DEMONSTRATED** | corpus (5 rutas, O0+O2, control negativo) y artefacto real (6 vectores) verdes |
| G12 repos preservados | **DEMONSTRATED** | iLoader Music no se abrió; ISyMusic `4ecb409` dirty=0; ISyWebKit `003c547` dirty=4 (ajenos) |

## Correcciones a resultados anteriores

1. **`descriptor.Name` es un nombre local sin mangling**, no un manglado
   (CORR-02, issue swiftlang/swift#46511). La hipótesis "Name es manglado" sigue
   falsificada; se retira la atribución a compilador/enlazador.
2. **"1112/1112 resolubles"** medía sólo aritmética dentro de memoria mapeada.
   La descomposición real es 1046 externas + 43 internas + 23 por nombre.
3. **"2 llamadas a swift_getSingletonMetadata"** era un error de medición; son 5.

## Riesgos residuales

1. **`MetadataRequest` sólo en 0.** Los bits de no-bloqueo no se han observado;
   no se implementan ni se adivinan.
2. **Un solo tipo con metadata ejecutada**, y es un struct vacío. No generaliza.
3. **size/stride sin oráculo de compilador** (TOOLCHAIN-01 bloqueado): se
   contrastan contra la recuperación estática del mismo artefacto.
4. **Accessors de `AppModel`/`DiagnosticsView`** no se traducen
   (`UnsupportedInstruction`): la cobertura real es 1 de 5 sitios.
5. **Dependencias externas identificadas, no resueltas**: SwiftUI (60 símbolos),
   Foundation, Combine, Dispatch. No se simulan.
6. **`--no-meta` es un interruptor de control**, no una configuración de
   producto: retirarlo del código no debe cambiar el comportamiento por defecto.

## Próximo experimento falsable

> En una función real del artefacto que consuma la metadata recién habilitada
> (p. ej. un `body` de vista que lea un campo de `ProviderSnapshot`), el
> resultado WASM coincide con un oráculo nativo independiente.

Falsación: si el accessor devuelve la metadata correcta pero la función que la
consume diverge, la capacidad es sólo nominal. Requiere resolver antes los
`UnsupportedInstruction` que bloquean `AppModel`/`DiagnosticsView`.
