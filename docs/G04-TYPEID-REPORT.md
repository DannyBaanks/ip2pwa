# G04 — Identidad semántica de tipos (TYPE-ID-01 / TYPE-ID-02)

Fecha 2026-11-30. Base `ip2pwa@1569a67` + este turno, rama `exp/abi-recovery`.
Artefacto: `ISyWebKit-unsigned.ipa`, sha256 `21d1d8a9d9960855…`.

Código: `src/typeid.zig` (sha256 `920bd0c1dea43ef1…`),
`tools/typeid_oracle.sh` (sha256 `6e3080c256701fb9…`).

## Hipótesis

> La identidad nominal de un tipo se puede recuperar caminando
> `ContextDescriptor.Parent` hasta el módulo y leyendo el nombre local sin
> mangling de cada eslabón, sin depender del `Name` manglado (que no existe desde
> Swift 4.2) ni de la tabla de símbolos.

Falsación: si alguna de las 98 referencias directas produce una cadena que no
coincide con el demangler de su símbolo, la hipótesis cae.

## Contrato implementado (fuente primaria)

| elemento | fuente | valor |
|---|---|---|
| `Flags` en +0, `Parent` en +4 | `ABI_Metadata.h:4120` | `ContextDescriptor` |
| `Name` en +8 | `ABI_Metadata.h:4120` | nombre local **sin** mangling (CORR-02) |
| kind = `Flags & 0x1F` | `MetadataValues.h:1993` | `getKind()` |
| `isUnique` = bit 6, `isGeneric` = bit 7 | `MetadataValues.h:2003` | |
| kinds | `MetadataValues.h:1931` | Module 0, Extension 1, Anonymous 2, Protocol 3, Opaque 4, Class 16, Struct 17, Enum 18 |
| parent relativo con signo desde el propio campo | `Basic/RelativePointer.h` | |

Sólo los kinds `module`, `protocol`, `class`, `struct`, `enum` llevan nombre en
+8. `extension` lleva ahí el contexto extendido y `anonymous` su mangled name:
leerlos como nombre produciría basura plausible, así que se marcan
`<extension>` / `<anonymous>` sin inventarles identidad.

## Tres fuentes independientes

- **A** grafo de contextos (`ip2pwa typeid`).
- **B** símbolos `$s…Mn` del propio artefacto (comprobación, no fundamento).
- **C** `swift-demangle` sobre B (oráculo oficial).

Comando:

```
./tools/typeid_oracle.sh <ipa>
```

Salida real:

```
descriptores con simbolo : 98
  identidad == demangle   : 98
  DISCREPANCIA            : 0
  no demangleable         : 0
  sin simbolo             : 0
```

## Tabla de correspondencias (extracto; 98 filas completas con `ip2pwa typeid`)

| descriptor | kind | identidad (A) | símbolo (B) | demangler (C) |
|---|---|---|---|---|
| `0x42c44` | struct | `__C.NSKeyValueChangeKey` | `_$sSo19NSKeyValueChangeKeyaMn` | `__C.NSKeyValueChangeKey` |
| `0x42c70` | struct | `ISyWebKit.ContentView` | `_$s9ISyWebKit11ContentViewVMn` | `ISyWebKit.ContentView` |
| `0x42ce0` | struct | `ISyWebKit.<anonymous>.ErrorBanner` | `_$s9ISyWebKit11ErrorBanner33_C57D…LLVMn` | `ISyWebKit.(ErrorBanner in _C57D…)` |
| `0x42cbc` | struct | `ISyWebKit.<anonymous>.ToolbarView` | `_$s9ISyWebKit11ToolbarView33_C57D…LLVMn` | idem |

El contexto anónimo del discriminador privado se normaliza como
`<anonymous>.Name` en ambos lados; no se sustituye texto a ciegas.

## Métricas del artefacto

| métrica | valor |
|---|---|
| referencias directas procesadas | 98 |
| descriptores únicos | 41 (hay repeticiones legítimas) |
| identidad recuperada (`ok`) | **98 / 98** |
| ciclos | 0 |
| profundidad excesiva | 0 |
| padres fuera de rango | 0 |
| cadenas sin módulo raíz | 0 |
| kinds | enum 50, struct 35, class 13 |
| raíces | `ISyWebKitCore` 58, `ISyWebKit` 39, `__C` 1 |
| con contexto anónimo | 37 |
| profundidades | 2:42 · 3:32 · 4:21 · 5:3 |

## Controles

1. **Negativo del oráculo**: alterando una sola identidad del fichero, el script
   reporta `discrepancias: 1`. El oráculo no pasa por construcción.
2. **Artefacto sin símbolos**: `llvm-strip --strip-all` sobre una copia
   (`/tmp/opencode/isw_stripped`, fuera del repo). Conserva 555 símbolos
   enlazables y **cero** `$s…Mn`; `ip2pwa typeid` sigue dando
   `total_ok=98 total_fail=0 con_simbolo=0`. La identidad no depende de los
   símbolos.

## Fixtures (9 tests en `src/typeid.zig`)

struct simple · tipo anidado · mismo nombre en módulos distintos · contexto
anónimo · ciclo de padre · padre fuera de rango · profundidad > 32 · raíz sin
módulo · bits `isGeneric`/`isUnique`.

Los fixtures usan un arena de cadenas separada de los descriptores (un fixture
anterior colisionaba y leía basura: corregido).

## Limitaciones (explícitas)

- **Protocolos**: no aparecen entre las 98 referencias directas; el kind 3 está
  cubierto sólo por fixture, no por el artefacto.
- **Instanciaciones genéricas**: se lee `isGeneric` y se conserva el contexto,
  pero la identidad de una *instanciación* (bindings concretos) no se construye.
  Identidad nominal ≠ identidad de instanciación, y sólo la primera está
  demostrada.
- **Extensiones**: el campo +8 no es un nombre; se marca `<extension>` sin
  resolver el contexto extendido.
- **`__swift5_typeref` indirectas**: las 1112 no se usan aquí (su clasificación
  es G07).

## Veredicto

Gate G04: **DEMONSTRATED** para identidad nominal de tipos no genéricos en este
artefacto (98/98 contra oráculo independiente), con las limitaciones anteriores
declaradas.
