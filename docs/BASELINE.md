# Baseline — 2026-11-29

Everything here was produced by running commands on this host. Nothing is
copied from WINS history as a claim about ip2pwa.

## Environment

| Item | Measured |
|---|---|
| Host | `x86_64`, Linux 7.0.0-43, 12 cores, 14 GiB RAM |
| Zig | `0.16.0` (`~/.local/opt/zig-x86_64-linux-0.16.0`) |
| clang | 21.0.0 (swiftly) |
| Linker for `arm64-apple-ios` | `~/.swiftpm/swift-sdks/darwin.artifactbundle/toolset/bin/ld64.lld` (xtool patch) |
| Generic `ld64.lld` | `ld64.lld: error: This version of lld does not support linking for platform iOS` — unusable |
| Darwin SDK | installed, slim, `iPhoneOS27.3.sdk` + `iPhoneSimulator27.3.sdk` present |
| WASM host | `node v24.22.2` |
| `wat2wasm` / `wasm-tools` / `wasm-opt` | absent — the emitter writes the binary format directly |

## Phase 0 — inspector

`ip2pwa inspect` on real artifacts. All are our own builds (`cryptid = 0`).

| Artifact | Platform / MinOS | Imports | ObjC classes | Verdict |
|---|---|---|---|---|
| `DmProbe.ipa` | IOS 26.0 | 56 | 13 | `MISSING_DEPENDENCIES` |
| `ISyWebKit-unsigned.ipa` | IOS | 621 | — | `MISSING_DEPENDENCIES` |
| `ISyMCP.ipa` | IOS | 587 | — | `MISSING_DEPENDENCIES` |
| `IysCodeMovil.ipa` | IOS | 2298 | — | `MISSING_DEPENDENCIES` |
| `Ip2pwaCorpus.app` | IOS 17.0 | **0** | 0 | **`CANDIDATE`** |

These IPAs live in `.build/` directories of other repositories and get rebuilt
by whoever runs those builds, so the counts are dated snapshots. Measured again
on 2026-11-29 02:11 CST, `ISyWebKit-unsigned.ipa` already had a different
executable sha256 and 638 imports instead of 621. The stable identity of a row
is the artifact's sha256 in `artifact.json`, never the row.

`MISSING_DEPENDENCIES` is the honest verdict: analysis succeeded, but the binary
imports symbols no shim implements yet. `CANDIDATE` means "zero undefined
symbols", nothing more.

Guards exercised: EOCD scan, central-directory walk, name traversal rejection
(`..`, absolute, backslash), per-entry 256 MiB cap, 1 GiB total cap, method
whitelist (store/deflate), local-vs-central name match.

## Phase 3 — ARM64 → WASM

Corpus compiled with `-target arm64-apple-ios17.0`, linked with
`-platform_version ios 17.0 17.0`.

| Artifact | Instructions | Blocks | Fixups | wasm size |
|---|---|---|---|---|
| `001` (`-O2`) | 40 | 1 | 0 | 33 887 B |
| `001` (`-O0`) | 75 | 13 | 0 | 34 236 B |
| `002` (`-O2`) | 17 | 1 | **2 (chained, PTR_64)** | 49 763 B |
| `002` (`-O0`) | 30 | 1 | 2 | 49 958 B |

Module size grows because the relocated image is embedded as wasm data
segments. `001`'s 882 B module was the pre-relocation build; the difference is
the image, not overhead in the translated code.

Gate result (`./tools/gate.sh`, 7 s): **14 input vectors × 5 execution paths**
(native reference, interpreter O2, interpreter O0, wasm O2, wasm O0) — all
equal, exit 0.

```
GATE PASSED: native == interpreter(O2,O0) == wasm(O2,O0) on both corpora;
negative control diverges
```

### Negative control (required to pass)

`IP2PWA-002` dereferences a pointer that the linker stored as an absolute
address. Built with `--no-relocate`:

```
no-relocate = 33        native = 28810        DIVERGENT as required
```

The gate **fails** if that control ever matches. Otherwise "relocation works"
could be an illusion caused by a pointer that happened to be reachable anyway.

### Image relocation, measured

`ip2pwa image corpus/002_memory_state/build/f.macho`:

```
orig_base=0x100000000 new_base=0x1000 fixups=2 fmt=2 pages=3 stack_top=0x21140
      __TEXT 0x000100000000 -> 0x00001000  vmsize=0x8000 filesize=0x8000
__DATA_CONST 0x000100008000 -> 0x00009000  vmsize=0x4000 filesize=0x4000
      __DATA 0x00010000c000 -> 0x0000d000  vmsize=0x4000 filesize=0x0
  __LINKEDIT 0x000100010000 -> 0x00011000  vmsize=0x140 filesize=0x140
```

`__DATA` is BSS-only (`filesize=0`) and still occupies address space — skipping
it was a real bug found here. `__PAGEZERO` (`vmsize=0x100000000`,
`initprot=VM_PROT_NONE`) must be skipped or the "image" becomes 4 GiB.

`adrp`/`adr` need no patching: they are PC-relative, so decoding at the new
address makes them correct by construction.

### Instruction subset actually implemented (46 ops)

`add/sub/adds/subs` (imm, shifted reg, extended reg), `and/orr/eor/ands`
(shifted reg + bitmask immediate), `lsl/lsr/asr/ror` immediate,
`adr/adrp`, `movz/movn/movk`, `sxtw/uxtw`, `mul/madd/msub`, `umulh`,
`udiv/sdiv`, `csel/csinc/csinv/csneg`, `ldr/str` (1/2/4/8 B, unsigned offset,
register offset and unscaled), `b/b.cond/cbz/cbnz/tbz/tbnz`, `ret`, `nop`.

Anything else: `error.Unsupported` + address + raw word on stderr, exit
non-zero. No silent NOPs.

## Phase 3c — a real app binary (2026-11-29)

`ISyWebKit` 0.1.0, built with xtool on this host, IPA sha256
`2c2cba2460c1ba84f40130721324c123f94ff29d19d504662d5eb6e91c0619b8`.

| Medida | Valor |
|---|---|
| símbolos en `__TEXT,__text` | 1 797 |
| funciones hoja (sin `bl`, ramas internas) | 345 |
| chained fixups aplicados | 1 383 |
| punteros importados (bind) anulados a 0 | 933 |
| función traducida | `ip2pwa_probe` @ `0x100037714`, 40 instrucciones |
| wasm | 936 082 B (imagen completa embebida) |
| páginas de memoria | 16 |

`ip2pwa_probe` es un sondeo `@_cdecl` añadido a `ISyWebKitCore`; no es lógica de
producto. Se compila con la app para que la afirmación sea sobre el binario real.

Gate (`./tools/isywebkit_gate.sh`), 6 vectores:

```
input                     native-swift        interp          wasm
7 11 13                         868205        868205        868205  ok
0 0 0                             4096          4096          4096  ok
123456789 987654321 -42         562331        562331        562331  ok
GATE PASSED: native(Swift) == interp(app binary) == wasm(app binary)
```

Prueba en navegador (Chromium vía Playwright, `127.0.0.1:8765/ipa/`):
`run(7,11,13)` renderiza **868205**, con `ISyWebKit 0.1.0 · arm64/IOS` y el
sha256 del wasm en pantalla.

**Honestidad sobre relocalización:** este sondeo es aritmética pura; no toca
globales ni punteros, así que la relocalización se ejerce al cargar la imagen
(1 383 fixups) pero no la demuestra. La prueba de que la relocalización importa
sigue siendo el control negativo de `IP2PWA-002` (`--no-relocate` → 33 en vez
de 28810).

**Trampa encontrada:** `@_cdecl` no sobrevive a dead-strip. `llvm-nm` sobre el
IPA mostraba el símbolo ausente hasta añadir `-Xlinker -u -Xlinker _ip2pwa_probe`
al target `App`.

## Phase 3d — inspector en el navegador (2026-11-29)

El inspector se compila a `wasm32-freestanding` (61 416 B) y corre en la página
de ISyMusic. `verdict.zig` es la única fuente de veredictos: CLI y wasm no pueden
divergir.

```
artefacto                     verdict(cli)            verdict(wasm)           imports  match
DmProbe.ipa                   MISSING_DEPENDENCIES    MISSING_DEPENDENCIES         56  ok
ISyWebKit-unsigned.ipa        MISSING_DEPENDENCIES    MISSING_DEPENDENCIES        677  ok
IysCodeMovil.ipa              MISSING_DEPENDENCIES    MISSING_DEPENDENCIES       2298  ok
BROWSER GATE PASSED
```

En Chrome headless (`--dump-dom`, `?artifact=../test.ipa` sobre `DmProbe.ipa`):

```
verdict  MISSING_DEPENDENCIES      app   Payload/DmProbe.app/DmProbe
plat     IOS 26.0.0 · arm64        enc   no (cryptid 0)
imp      56 importadas · 66 def.   sym   13 ObjC · 0 Swift
out      868205                    estado analizado
```

Las dos cosas en la misma carga: analizar un `.ipa` arbitrario y ejecutar el
módulo traducido.

## Phase 3e — multi-function (2026-11-29)

`IP2PWA-004` exercises three things a leaf cannot: a call to another function
(`ip2pwa_chain → fold`), real recursion (`fold → fold`, non-tail), and a tail
call (`fold` ends with `b _mix`).

| Artifact | Instructions | Blocks | wasm |
|---|---|---|---|
| `004` `-O2` | 33 | 8 | 34 373 B |
| `004` `-O0` | 59 | 11 | 34 898 B |

Gate: 6 vectors × 5 paths (native, interp O2/O0, wasm O2/O0), all equal. The
rest of the gate (001/002 + negative control) still passes.

Instructions added for this phase: `stp/ldp` (offset, pre- and post-indexed),
`ldur/stur` and pre/post-indexed single load/store, plus tail-call semantics in
decoder, interpreter and emitter.

### What it unlocks in a real binary

```
ip2pwa closures ISyWebKit-unsigned.ipa
symbols=3450 closures_ok=484 needs_external=473 undecodable=2493
largest closures:
  fns=  2 insns=   87  _...PageMetadataV10CodingKeysOSYAASY8rawValue...
```

344 more functions than the leaf-only pipeline could reach (+40%). The 473 that
"need external" call into a dylib — that is bind resolution, the next wall, not
a decoding bug. The 2493 undecodable do indirect calls (`blr`/`br`) or atomics.

## Phase 3f — indirect calls (2026-11-29)

`IP2PWA-005` calls three operations **only** through a function-pointer table;
nothing names them. Their addresses live in `__DATA_CONST` as chained fixups,
so they enter the closure from the relocation data, not from a `bl`.

| Artifact | Instructions | Blocks | wasm |
|---|---|---|---|
| `005` `-O2` | 34 | 6 | 51 074 B |
| `005` `-O0` | 63 | 9 | 51 537 B |

Gate: 6 vectors × 5 paths, all equal (`7 1 0 → 56`, `7 0 0 → 22`, `7 2 0 → 6`,
`9 2 0 → 22`, `-4 5 0 → -8`, `123456789 7 0 → 987654312`), both optimisation
levels. Whole gate (001/002/004/005 + negative control) green.

Added: `blr`/`br` (`call_indirect` + resolver), `smulh` (signed high multiply via
`mulhu` with sign correction), `str`/`ldr` unscaled and pre/post-indexed.

### What it unlocks, honestly

```
symbols=3450 closures_ok=498 needs_external=552 undecodable=2400
```

Only +14 closures over phase 3e (484 → 498). The reason is visible in the
numbers: `needs_external` grew from 473 to 552 — once `blr` decodes, those
functions are no longer "undecodable", they are functions whose indirect targets
live in the Swift runtime. **Indirect dispatch is not the wall; symbols are.**

## Phase 3g — atomics (2026-11-29)

`IP2PWA-006` lowers `__atomic_fetch_add` / `exchange` / `compare_exchange` /
acquire load. Clang emits LL/SC loops (`ldaxr`/`stlxr` + `cbnz` retry), which is
what most real code uses.

| Artifact | Instructions | Blocks | wasm |
|---|---|---|---|
| `006` `-O2` | 27 | 6 | 33 944 B |
| `006` `-O0` | 91 | 16 | 35 918 B |

Gate: 5 vectors × 5 paths, all equal (`5 → 11`, `0 → 1`, `1 → 3`, `-7 → -13`,
`1000003 → 2000007`), both optimisation levels. Whole gate (001/002/004/005/006
+ negative control) green.

**Semantics chosen:** single-threaded. The reservation is implicit and `stxr`
always reports success, which is exactly what the guest's retry loop expects on
its first pass. `ldar`/`stlr` are plain accesses; `dmb`/`dsb`/`isb`/`clrex` are
no-ops. This is stated as a limitation, not hidden: a future multi-instance or
shared-memory mode would need real `memory.atomic.*`.

### Effect, measured

```
3f: closures_ok=498 needs_external=552 undecodable=2400
3g: closures_ok=498 needs_external=637 undecodable=2315
```

85 more functions now *decode* — and every one of them lands on
`needs_external`. Atomics are no longer the wall either; symbol resolution is.

## Phase 3h — symbol resolution (2026-11-29)

Two pieces: the imports table of `LC_DYLD_CHAINED_FIXUPS` (ordinal → name) and
the `__TEXT,__stubs` trampolines (`adrp`/`ldr`/`br`), which point at a GOT slot
that carries the import ordinal. A `bl` to a stub therefore has a name.

```
3g: symbols=3450 closures_ok=498                       needs_external=637 undecodable=2400
3h: symbols=3450 closures_ok=994 runnable=709          needs_external=36  undecodable=2420
```

`runnable` = every external the closure needs is one of the identity shims.

```
top symbols:
   138 closures  _swift_bridgeObjectRelease
   108 closures  _swift_release
    68 closures  _swift_bridgeObjectRetain
    68 closures  _swift_getTypeByMangledNameInContext
    52 closures  _swift_retain
    48 closures  _$ss6HasherV5_seedABSi_tcfC
```

**The shims are an assumption, not a proof.** `swift_retain`, `swift_release`,
`swift_bridgeObject*`, `swift_deallocObject` are emitted as empty bodies because
this runtime never frees anything: the argument is already in `x0`, and dropping
a reference cannot be observed. That holds for a single-threaded, never-freeing
runtime; it would not hold with real ownership.

Everything not in that list is emitted as a stub containing `unreachable`: the
program translates, the dependency is named in `translate.json`, and calling it
traps instead of returning a plausible zero.

### Real code, executed

```
ip2pwa translate ISyWebKit.ipa --sym _...PageMetadataV10CodingKeys...rawJ0QzvgTW
→ 2 functions, 87 instructions, 0 externals

args=0,0,0     interp=28228240462342518   wasm=28228240462342518
args=7,11,13   interp=28228240462342518   wasm=28228240462342518
```

A Swift witness from the shipping app runs identically in both engines. It is
not a semantic proof — there is no native reference for an app symbol — but it
is real multi-function code with no stubs in the path.

## Phase 3i — type registry (2026-11-29)

`__swift5_types` in ISyWebKit gives **50 type descriptors**. Each carries the
simple name, the kind and the address of its metadata accessor:

```
kind=16 @0x41cfc  AudioSessionController   accessor=0x100004ad0
kind=17 @0x41d44  NSKeyValueChangeKey      accessor=0x100004af0
kind=18 @0x41f34  NavigationCommand        accessor=0x10001ef5c
```

Names are the *simple* ones (Swift 5.9+ layout), so matching a mangled name is
done by finding `<len><name>` followed by the kind letter (`V`/`C`/`O`).
`findAccessor` is unit-tested, including the refusals (no accessor, missing
length prefix, unknown type).

### What it does and does not buy

The rewrite (call → mangled name → accessor) is implemented for three shapes:
`adrp/add`+`blr`, `adr x0`+`bl`, and calls to
`___swift_instantiateConcreteTypeFromMangledName`.

Measured: `type_rewrites=0`, `indirect_rewrites=0` on this binary.

Why: optimized Swift does not put the name at the call site. It jumps to an
in-image helper (`0x100014f70`: `mov x8,x0; ldr x0,[x0]; ...`) that receives the
name as a **parameter**, so one call site serves many types. A static rewrite
cannot pick the type; the lookup has to happen at runtime against a table.

So: the registry and the accessors are real and verified; the resolution that
uses them is the next milestone, and it is honest to say it is not done.

## Phase 3j — runtime type resolver (2026-11-29)

Built:

- the external stub for the three type-lookup symbols now dispatches: it
  compares the incoming name pointer against resolved literals and calls the
  matching accessor with `call_indirect`;
- the interpreter mirrors it (same table, same semantics), so both engines agree;
- accessors referenced by the table join the closure as roots.

Measured: `swift_types=50`, **`mangled_sites=0`**, `type_lookups=76`.

### The negative result, precisely

`__cstring` in this image contains only 7 strings starting with `$s`, and they
are *symbol names with suffixes* (`$s13ISyWebKitCore12PageMetadataV7videoIDSSSgvM.resume.0`),
not the bare type names the runtime looks up. The name argument reaching
`swift_getTypeByMangledNameInContext` is dereferenced by the helper
(`0x100014f70: ldr x0, [x0]`) and comes from `__swift5_typeref`, sometimes with
a compression prefix (`\x9e\x81\x01` + name).

Therefore address-table matching has nothing to match, and the resolver fires
zero times for a structural reason — not because the dispatch is wrong.

Next: decode the `__swift5_typeref` relative/compressed name format, then the
same table can be keyed by *resolved* names.

## Phase 3k — decoding mangled names (2026-11-29)

Goal: find what `swift_getTypeByMangledNameInContext` actually receives, so the
resolver table can be keyed on it.

Three rules tried, each implemented and measured:

| rule | keys on | sites found |
|---|---|---|
| `$s…` literal scan | plain mangled strings in `__cstring`/`__const` | **0** |
| packed-name walker | `<len><ident>` chains with substitutions, in `__swift5_typeref` | **0** |
| raw identifier scan | `<name><kind-letter>` without length prefix | **0** |

Facts behind the zeros:

- `__cstring` has only 7 strings starting with `$s`, and they are symbol names
  with suffixes (`$s13ISyWebKitCore12PageMetadataV7videoIDSSSgvM.resume.0`).
- `TrackMetadata` appears in `__TEXT,__const` as the descriptor's simple name
  followed by NUL (0x40b6c) — not as `<len>TrackMetadata`.
- The only `TrackMetadataV` occurrence (0x5df5c) is inside `__LINKEDIT`, the
  symbol string table, which the runtime does not read.

### The decisive measurement

A trace mode (`--lenient`, debug only) lets execution continue past unresolved
symbols so the type path can be reached:

```
ip2pwa: [lenient] unresolved _$s10Foundation3URLVMa
```

That is a **foreign** type's metadata accessor, and it stops the closure before
any type lookup. So the blocker is not the mangled-name format at all: the
registry only knows the 50 types declared in this image, and real Swift code
asks for `Foundation.URL` and `SwiftUI` types first.

**Next step is a foreign-module strategy** (ship metadata for the modules a
closure names, or fail with the exact list), not more demangling.

## Phase 3l — foreign-module report (2026-11-29)

`swiftdep.zig` classifies an external symbol by its mangled shape:

```
_$s10Foundation3URLVMa -> module=Foundation type=URL kind=type_accessor
_memcpy                -> kind=c_symbol
_$s13ISyWebKitCore12PageMetadataV7videoIDSSSgvM -> module=ISyWebKitCore kind=swift_other
```

Unit-tested, including the negative cases.

`ip2pwa needs <ipa> --sym <name>` prints what a closure is missing:

```
_$s13ISyWebKitCore13TrackMetadataVwcp
  functions=2 instructions=118 externals=4
  necesita metadata de tipos extranjeros:
    Foundation.URL
  necesita simbolo: _memcpy
  necesita simbolo: _swift_getTypeByMangledNameInContext
  identidad(shims)=1
  => NOT_RUNNABLE: faltan dependencias
```

and for a clean one: `externals=0 => RUNNABLE con los shims identidad`.

`translate.json` now also carries `foreign_modules` and `foreign_types`.

### Across the whole binary

```
33 closures  Combine
28 closures  SwiftUI
14 closures  Foundation
```

So the answer to "how do I translate more?" is concrete: ship metadata for those
modules (or refuse with this list). No more guessing about name formats.

## First blocker for anything bigger

iOS executables map `__TEXT` at `0x100000000`. wasm32 addresses at most 4 GiB,
and the pointers inside `__DATA`/`__DATA_CONST` are absolute. So the next real
work is **image relocation**: rebase the thin slice, decode `LC_DYLD_CHAINED_FIXUPS`,
rewrite every pointer, and only then run more than a leaf function. This is not
a wasm limitation to work around, it is a translation step that must be built.

## Dependency report — IP2PWA-005 (UIKit Counter)

From `dependencies.json` of the smallest real UIKit artifact we have
(`DmProbe.ipa`, 56 imports):

| Group | Symbols needed |
|---|---|
| libobjc | 24 (`objc_msgSend`, class/sel references) |
| unknown (unclassified prefixes) | 12 |
| UIKit | 9 |
| Foundation | 7 |
| linker-synthesized | 4 |

Ordered blockers, each falsifiable:

1. **Image relocation** (above). Without it, no ObjC metadata is reachable.
2. **`objc_msgSend` in wasm.** Needs a selector→`call_indirect` table and a
   class model in linear memory. Objective-C (not Swift) is the right target:
   `IysCodeMovil.ipa` needs 1996 `libswiftCore` symbols versus DmProbe's 9 UIKit.
3. **Static initialisers.** `__DATA,__mod_init_func` must run before `main`.
4. **UIKit minimal surface**: window, view, label, button, event, persistence —
   9 entry points for a counter, not the framework.
5. **Event loop.** iOS apps block in `UIApplicationMain`; the web host must
   invert that control flow without changing the artifact's logic.

`NOT_DEMONSTRATED`: that a UIKit symbol can be resolved end-to-end, that a
window can be presented, that any event reaches translated code.
