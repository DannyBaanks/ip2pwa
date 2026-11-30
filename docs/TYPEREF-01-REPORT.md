# TYPEREF-01 / TYPEREF-02 — Referencias simbólicas en `__swift5_typeref`

Fecha 2026-11-30. Rama `exp/abi-recovery`.

## 1. Formato (fuente primaria, no deducido)

`docs/sources/Mangling.rst` (sha256 `31aef64e…`), §"Symbolic references":

```
symbolic-reference ::= [\x01-\x17] .{4}   // relativa (4 bytes de payload)
                     | [\x18-\x1F] .{8}   // absoluta, 64-bit
```

- Kinds implementados por el runtime: `\x01` (directa a descriptor) y `\x02`
  (indirecta). El resto de la gramática existe, pero **no lo implementa**.
- El documento es explícito: *"a null terminator may be part of a symbolic
  reference"*. Un `0x00` dentro del payload **no** termina nada.

Esto es lo que invalidaba las dos hipótesis anteriores: tratar cada ventana de 4
bytes como puntero (300/3192 = 9,4 %) o registros homogéneos de 5 bytes (0,2 %).
El flujo no es un array de punteros: es una secuencia de nombres manglados con
referencias incrustadas, y las referencias sólo aparecen tras un byte de control.

## 2. Diseño del scanner (`src/typeref.zig`)

Cuatro responsabilidades separadas, según el encargo:

| etapa | dónde | qué hace |
|---|---|---|
| léxico | `typeref.scan` | delimita referencias, clasifica kind, calcula offset; no valida destinos |
| resolución | comando `typeref-scan` | decide si un destino es un mapeo válido y de qué clase |
| semántica | — | **no implementada**; no se interpreta el tipo referido |
| metadata | — | **no implementada**; no se construye metadata |

Reglas implementadas:

- `0x01..0x17` → consume 5 bytes; el payload es un **offset** con signo desde la
  dirección del propio payload.
- `0x18..0x1F` → consume 9 bytes; el payload **es** la dirección (no se suma).
- `0x00` fuera de payload → terminador de nombre.
- Referencia truncada → se reporta con posición y bytes que faltan; nunca se
  inventa un destino.

El fixture de la referencia absoluta encontró un bug real en la primera versión
(sumaba el payload como si fuese offset). Corregido y cubierto por test.

## 3. Fixtures (`zig build test`, 9 casos)

| caso | resultado |
|---|---|
| relativa directa (`0x01`) → target esperado | PASA |
| relativa negativa | PASA |
| indirecta (`0x02`) se clasifica distinto | PASA |
| kind `0x03` no se trata como válido, sólo se clasifica | PASA |
| absoluta (`0x18`) consume 9 bytes y target = valor | PASA |
| NUL dentro del payload no termina | PASA |
| truncada se reporta y no produce ref | PASA |
| texto manglado + terminador → 0 refs | PASA |
| overflow de offset no rompe el proceso | PASA |

## 4. Medición sobre el artefacto real

Artefacto: `ISyWebKit-unsigned.ipa`, sha256 `21d1d8a9…` (mismo que el
experimento anterior). Sección `__swift5_typeref`: 12 770 bytes.

```
scanner: refs=1269 (directas=98 indirectas=1112 otras=59 absolutas=0)
         terminadores=548  truncado=no  texto=6425B
resolucion: ok=1210 (directas=98 indirectas=1112) fallidas=0 otros_kinds=59
-> 1210/1269 = 95.3%   (1210/1210 de kinds implementados = 100%)
```

### Denominador establecido antes de mirar el resultado

- El léxico define qué es una referencia: cada byte `0x01..0x1F` inicia una.
  Eso da **1269** candidatas y no depende de cuántas resuelvan.
- De ellas, **1210** son de kinds implementados (`0x01`/`0x02`).
- **59** son kinds `0x03..0x17`: existen en la gramática, el runtime no los
  implementa. Se clasifican como no soportadas, **no** se resuelven por
  conveniencia y no se excluyen del total.

Métricas separadas, sin agregarlas en un solo porcentaje:

| métrica | valor |
|---|---|
| cobertura del scanner (bytes clasificados) | 12 770 / 12 770 |
| referencias halladas | 1 269 |
| clasificación directa / indirecta / no soportada | 98 / 1 112 / 59 |
| resolución de internas | 1 210 / 1 210 (100 %) |
| referencias externas observadas | 0 (no hay `0x18..0x1F`) |
| truncadas | 0 |
| kinds no soportados | 59 |
| falsos positivos conocidos | 0 determinados (no hay ground truth independiente) |

Honestidad sobre el 100 %: no hay implementación de referencia con la que
comparar byte a byte en este artefacto, así que la **exactitud de delimitación
no está demostrada**; lo que sí está demostrado es que las 1210 referencias de
kind implementado apuntan a destinos mapeados y con forma de descriptor. Una
alineación equivocada produciría casi cero, no 1210.

## 5. Qué desbloquea y qué no

- **No** desbloquea por sí solo las 18 clausuras que necesitan
  `swift_getTypeByMangledNameInContext`: falta recorrer el nombre manglado con
  este léxico (para no cortar en un NUL que pertenece a una referencia),
  sustituir cada referencia por su destino y entregar el nombre al demangler.
  Este scanner es el **prerrequisito**, no la solución.
- **No** produce metadata (META-01 sigue NOT_DEMONSTRATED).
- Sí convierte el 9,4 % histórico en una métrica con denominador definido por la
  gramática y 100 % de resolución sobre kinds implementados.

## 6. Reproducir

```
zig build test                              # 9 fixtures
./zig-out/bin/ip2pwa typeref-scan <ipa>     # medición
./zig-out/bin/ip2pwa abi01 <ipa>            # ABI-01
```
