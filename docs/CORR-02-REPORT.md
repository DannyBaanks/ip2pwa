# CORR-02 — Corrección documental de `descriptor.Name`

Fecha 2026-11-30. Base: `ip2pwa@1569a67`, rama `exp/abi-recovery`.
Artefacto: `ISyWebKit-unsigned.ipa`, sha256 `21d1d8a9…`.

## Qué se corrige

El informe `TYPEREF-01-REPORT.md` §7 concluyó, con razón, que la hipótesis
"`descriptor.Name` es un nombre manglado" quedaba **falsificada** (0/98
nombres manglados). Pero añadió una interpretación causal **incorrecta**:
"solo puede ser emisión anómala del productor o reescritura del enlazador".

Es falso. El nombre sin mangling es el **contrato ABI vigente**.

## Fuente primaria

`https://github.com/swiftlang/swift/issues/46511` — *"[SR-3926] Decide the
mangling of names stored in named value type metadata"*, estado **closed**.

Comentario de `bob-wilson`, **2018-03-08T04:59:46Z**, citando a Joe Groff:

> "We changed the layout of nominal type descriptors into **hierarchical context
> descriptors**, so that each descriptor stores an **unmangled name**, and points
> at the **context descriptor for its parent scope**, each of which contains an
> unmangled name going all the way up to the **module context**."

Comentario del mismo autor, **2018-03-08T05:05:14Z**:

> "On second thought, that change came in right after the final branch for 4.1
> so this change will land in **4.2**."

## Contraste con el ABI vendored

- `docs/sources/MetadataValues.h:1931` — `enum class ContextDescriptorKind`:
  `Module=0, Extension=1, Anonymous=2, Protocol=3, OpaqueType=4, Class=16,
  Struct=17, Enum=18`.
- `docs/sources/ABI_Metadata.h:4120` — `TargetTypeContextDescriptor :
  TargetContextDescriptor` con `Name` en el segundo campo relativo (offset +8),
  seguido de `AccessFunctionPtr` y `Fields`.
- `docs/sources/TypeMetadata.rst:371` — "The mangled name is referenced as a
  null-terminated C string at offset 1". **Esta frase describe el esquema
  anterior** (pre-4.2) y es la que indujo el error; el esquema jerárquico
  conserva el offset pero cambia el contenido a nombre local sin mangling.

## Verificación sobre el artefacto (cadena de padres real)

Recorriendo `Parent` (i32 relativo al propio campo, offset +4) hasta `Module`:

```
0x100041c70: ContentView(Struct) / ISyWebKit(Module)
0x100041c8c: DiagnosticsView(Struct) / ISyWebKit(Module)
0x100041ce0: ErrorBanner(Struct) / <Anonymous> / ISyWebKit(Module)
0x100041cbc: ToolbarView(Struct) / <Anonymous> / ISyWebKit(Module)
0x100041c44: NSKeyValueChangeKey(Struct) / __C(Module)
```

Raíces de los 98 descriptores: `ISyWebKitCore` (58), `ISyWebKit` (39), `__C` (1).
Cero ciclos, cero padres fuera de rango, cero cadenas truncadas.

Coincide exactamente con el contrato: nombre local sin mangling + puntero al
padre + módulo en la raíz. El `flags` observado (`0x51` → kind 17 = Struct)
también coincide.

## Símbolos: coincidencia, no fundamento

En la dirección de cada descriptor la tabla de símbolos tiene `$s…Mn`
(p. ej. `0x100041c70` → `_$s9ISyWebKit11ContentViewVMn`). El símbolo **no** se
usa como fuente del nombre: se usa como comprobación independiente. El nombre
manglado completo existe sólo ahí; el descriptor guarda el nombre local, como
manda el ABI.

## Veredicto

Gate CORR-02: **DEMONSTRATED**.

- Los 98 nombres planos se explican por el contrato ABI jerárquico (Swift ≥4.2).
- No se atribuye a compilador ni enlazador: no hay desviación que explicar.
- Se preserva la falsificación original (la hipótesis "Name es manglado" sigue
  refutada) y se corrige únicamente su lectura causal.

## Consecuencia para el diseño

1. La identidad **no** se toma de `Name`: se reconstruye por la cadena de
   contextos hasta el módulo (TYPE-ID-01).
2. Los símbolos `$s…Mn` sirven de oráculo, no de fundamento.
3. Un mismo nombre local en módulos distintos son tipos distintos: la identidad
   incluye la raíz de la cadena.
4. Los contextos anónimos (p. ej. el discriminador privado de `ErrorBanner`) se
   representan como contexto anónimo **sin inventarles un nombre**.
