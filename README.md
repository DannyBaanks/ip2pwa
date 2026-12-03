# ip2pwa

Binary-to-web runtime compatibility. Experimental extension of
[WINS-MachO](https://github.com/DannyBaanks/WINS) toward iOS artifacts and
WebAssembly.

The compiled artifact is the source of execution, not a reference for rebuilding
a lookalike. If a number on screen does not come from translated machine code,
it is not evidence.

## State (2026-11-29)

| Phase | Status |
|---|---|
| 0 — artifact inspector | `DEMONSTRATED` on 4 real IPAs + 1 `.app` |
| 1 — own corpus | `DEMONSTRATED` for IP2PWA-001 (arm64 / iOS 17 / cryptid 0) |
| 2 — WINS-MachO reuse matrix | `DEMONSTRATED` as analysis (`docs/WINS_MACHO_MATRIX.md`) |
| 3 — ARM64 → WASM | `DEMONSTRATED` for two functions, 14 input vectors, O0 and O2 |
| 3b — image relocation | `DEMONSTRATED` (chained fixups + classic rebase), with a negative control that must diverge |
| 3c — real app artifact | `DEMONSTRATED` on the ISyWebKit IPA: a function compiled inside the shipped app, translated and executed inside the ISyMusic PWA |
| 3d — inspector in the browser | `DEMONSTRATED`: the same Zig inspector, compiled to wasm32, opens any `.ipa` inside ISyMusic and its verdict matches the CLI |
| 3e — multi-function | `DEMONSTRATED`: call closure over `bl`, recursion, tail calls and `stp`/`ldp` prologues; on ISyWebKit 345 leaves become 484 translatable closures |
| 3f — indirect calls | `DEMONSTRATED`: `blr`/`br` via `call_indirect` with an address→table resolver; function pointers taken from relocated data with `--roots` |
| 3g — atomics | `DEMONSTRATED` (single-threaded): `ldxr/stxr` (store always reports success), `ldar/stlr`, `clrex`, sign-extending loads |
| 3h — symbol resolution | `DEMONSTRATED`: imports table + `__stubs` → names; unshimmed symbols become explicit trap stubs instead of an abort |
| 3i — type registry | `DEMONSTRATED` as data: 50 Swift types with names, kinds and metadata accessor addresses extracted from `__swift5_types` |
| 3j — runtime type resolver | `NOT_DEMONSTRATED`: the stub and the interpreter dispatch are built, but the image stores **no** plain mangled literals to match (0 sites) |
| 3k — mangled-name decoding | `NOT_DEMONSTRATED`: three keying rules tried against `__swift5_typeref`/`__const`/`__cstring`, all zero; the blocker is foreign type accessors, not the name format |
| 3l — foreign-module report | `DEMONSTRATED`: `ip2pwa needs` turns "unresolved symbol" into "needs Foundation.URL" |
| 4-8 | not started |

`NOT_DEMONSTRATED`: any app that imports a single Darwin symbol, UIKit,
Objective-C dispatch, Metal, multi-function translation, heap, `bind` fixups.

### After the 2026-12-01 audit

`docs/AUDIT-2026-12-01.md` found ARM64 semantics that the interpreter and the
emitter got wrong *in the same way*, so the gate could not see them (C1–C8), a
use-after-free that disabled address-taken discovery in Debug builds (C9), and
four emitter-only bugs (`csneg`, 32-bit `udiv`/`sdiv` producing an invalid
module, `sdiv INT_MIN/-1` trapping, `smulh`). All of them are fixed.

- `DEMONSTRATED`: `zig build test` checks the interpreter, and `zig build isa`
  checks the wasm emitter in node, against 88 per-encoding cases whose expected
  values are written by hand from the ARMv8 semantics (a third oracle,
  `tools/gen_isa_cases.py` → `src/isa_cases.zig`), plus 12 encodings that must
  be rejected. The unfixed code fails 49 of the 88 cases in wasm.
- `DEMONSTRATED`: `IP2PWA_TOOLCHAIN=zig tools/gate.sh` passes on 001, 002, 004
  and 006, and the negative control diverges, with no Apple SDK (CI runs this:
  `.github/workflows/ci.yml`). 005 still fails with zig's linker (classic
  rebase, audit H5).
- `DEMONSTRATED` on the real app, re-measured after the fixes. The IPA is
  `ISyWebKit-0.1.0-unsigned.ipa`, sha256
  `21d1d8a9d9960855f2ac47d580fb503612eceeda470c882e412dba7e289d6b31`, from
  DannyBaanks/ISyWebKit `IPA/` at tag v0.1.0. Both columns below were run on
  the same IPA with `ip2pwa closures <ipa>`; "before" is commit `1ba3dc5`:

  | | before (1ba3dc5) | after | rewritten master 8c4c5b5 alone | merged (this branch) |
  |---|---:|---:|---:|---:|
  | symbols | 3475 | 3475 | 3475 | 3475 |
  | closures translatable (`closures_ok`) | 1013 | **1011** | 1378 | **1376** |
  | of those, identity shims only (`runnable`) | 728 | **728** | 736 | **736** |
  | need a Swift type lookup | 76 | **75** | 201 | **200** |
  | hit an unknown external name | 36 | **36** | 47 | **47** |
  | hit an instruction we do not decode | 2426 | **2428** | 2050 | **2052** |
  | foreign modules (Combine / SwiftUI / Foundation) | 33 / 28 / 14 | **33 / 28 / 13** | 39 / 130 / 41 | **39 / 130 / 40** |

  The last two columns were measured after master was rewritten (2026-12-01). The new
  master decodes far more. Merging this branch on top of it again removes the 2 closures
  that were wrong (C6), and fixes the csneg path that master alone still gets wrong:
  `ip2pwa_probe(0, 1, -3)` gives 78625 on master alone and 860740 here, as it should.

  The two closures that are no longer counted were wrong before (C6). The old
  decoder read the FP load `ldr d0, [x20, x8]` as `ldr x0, …`. In
  `ContainerState.estimatedProgress.getter` (which returns a `Double`) that put
  the result in `x0` instead of `d0`. The other one is the `assignWithCopy`
  value witness of `ContainerState`. C9 does not change these counts: the CLI
  allocates from an arena, where `free` does not reuse memory, so the
  use-after-free never showed up in the CLI.
- `DEMONSTRATED`: `ip2pwa_probe` and `ip2pwa_fold` from the same IPA. The
  interpreter and the wasm agree with a reference transcribed from
  `Core/ip2pwa_probe.swift` into Python on 14 vectors. This is `INFERRED`
  against native Swift, because swiftc was not available. The probe values also
  equal native `cc` on the C twin, corpus 001. The binary computes `abs` with
  `cneg x8, x8, mi`, and none of the original gate vectors reach it. With inputs
  that do, the wasm built **before** the fixes was wrong on 6 of 6. For example,
  `(0, 1, -3)` gave 78625 instead of 860740 (bug N6, `csneg`). Now all six are
  right, and two of them are in `tools/isywebkit_gate.sh`.
- The figures in the sections below (484, 994/709/36/2420, 76, 33/28/14) are
  history. They come from older tool versions and an earlier build of the app
  (sha256 `757cea15…`, 3450 symbols). Use the table above for the current state.

### Phase V: IPWA hybrid format (experimental, 2026-12-01)

`.ipwa` is a verifiable container that holds:

- a real web app (ISyMusic);
- wasm translated from specific functions of an IPA (ISyWebKit), with provenance and
  known-answer tests;
- a deny-by-default contract for native capabilities;
- the source of a native iOS host.

It is **not** a universal IPA→PWA converter.

What was demonstrated, and only in Node and Chromium on Linux:

- a reproducible package;
- hostile-input rejection;
- 3 IPA functions verified at load time, including the real `shouldRelaunchOnForeground`
  policy that now drives ISyMusic's foreground hook;
- the legacy ISyMusic wasm caught as FAILED;
- offline boot;
- CSP and bridge negatives.

The Swift host and the AVAudioEngine adapter are **compiled and run in the iOS Simulator** by CI
(job `ios-host`, self-test against the real package). They have **not** run on a physical device.
See [`native/ios/README.md`](native/ios/README.md). Start at
[`docs/ipwa/README.md`](docs/ipwa/README.md).

## Quick start

```bash
zig build
./zig-out/bin/ip2pwa inspect <app.ipa|App.app> --out evidence/x   # phase 0
./tools/gate.sh                                                   # phase 3 gate
zig build test && zig build isa                                   # per-encoding ARM64 tests
./tools/make_pwa.sh                                               # dist/ + PWA
```

`tools/gate.sh` exits non-zero on any divergence. It builds the corpus from
source, links it for `arm64-apple-ios`, runs the native reference, the ARM64
interpreter and the translated WebAssembly, and compares all of them.

## What the gate proves

C functions compiled to ARM64 for iOS are recovered from `__TEXT.__text`,
decoded, translated to a WebAssembly module, and executed in a browser-capable
runtime — with identical results to a native build of the same source — after
the image has been rebased from `0x100000000` into wasm32 address space with
every absolute pointer rewritten.

```
input (a,b,c)                      native    interp-O2    interp-O0   wasm-O2/O0
7 11 13                            868205       868205       868205  868205/868205
0 0 0                                4096         4096         4096    4096/4096
-5 3 7                             834181       834181       834181  834181/834181

2 0 0 (reads globals + a  28810        28810        28810   28810/28810
       relocated pointer)

negative control: the same module built with --no-relocate returns 33,
not 28810. Relocation is not assumed to work: it is made to matter.
```

Reproduce with `./tools/gate.sh`; the numbers are produced by running things,
never hardcoded.

## Real app, not just the corpus

`ISyWebKit/Core/ip2pwa_probe.swift` is a `@_cdecl` integer function compiled
**into the app that ships**. It exists so the claim is about a real binary:
Swift toolchain, real linker, 1 383 chained fixups, 933 imported pointers.

```bash
./tools/isywebkit_gate.sh    # native Swift == interpreter == wasm, 6 vectors
./tools/publish_to_isymusic.sh   # regenerates ISyMusic/web/ipa/
```

Measured: 40 ARM64 instructions, module 936 082 B (the whole app image is
embedded as wasm data), executed in Chromium inside ISyMusic at `/ipa/`:
`run(7,11,13) = 868205`, identical to `swiftc -O` of the same source on Linux.

Limits stated on the page itself: one function, no UIKit/Objective-C/Foundation,
and the 933 imported symbols are zeroed on purpose so any use faults instead of
lying.

## The inspector runs in the browser too

`src/wasm_api.zig` exposes `ip2pwa_alloc` / `ip2pwa_inspect` over wasm linear
memory. `src/analyze.zig` is the filesystem-free core; `src/verdict.zig` is the
single source of truth shared with the CLI, so the page cannot disagree with
`ip2pwa inspect`.

```bash
./tools/build_browser_inspector.sh        # 61 KB wasm32-freestanding
./tools/browser_gate.sh <a.ipa> <b.ipa>   # CLI verdict == wasm verdict
```

Measured: `DmProbe.ipa`, `ISyWebKit-unsigned.ipa`, `IysCodeMovil.ipa` — same
verdict, imports, ObjC/Swift counts and cryptid in both. In headless Chrome the
page renders the report and, in the same load, `run(7,11,13) = 868205`.

## Multi-function

`ip2pwa translate` now follows `bl` from the entry symbol and translates the
whole closure. `ip2pwa closures <ipa>` measures how much of a real binary is
reachable that way.

*(Historic: earlier build and tool version; current numbers in "After the 2026-12-01 audit".)*
Measured on `ISyWebKit-unsigned.ipa` (3450 symbols): **484 closures fully
translatable**, 473 need symbols from a dylib (out of image), 2493 hit
instructions not implemented yet (`blr`, `br`, atomics). Before this change the
same binary offered 345 leaves.

Design: registers live in a 32-slot file in linear memory between the image and
the stack, so a guest `bl` is a plain wasm `call` and caller/callee-saved
behaviour falls out of the guest code instead of being re-implemented. Blocks
are still dispatched by `pc`; a call ends its block and continues in the next.

## Indirect calls

`blr Xn` becomes `call $resolve` + `call_indirect`. `$resolve` maps a guest
address to a table index by comparison and returns -1 for anything unknown, so
a call to an untranslated target **traps** instead of doing nothing.

Targets that only exist as function pointers (a `static fn table[]`) are taken
from the relocation data, filtered to real symbol starts. That is opt-in with
`--roots`: in a large app the root set is unbounded and pulling it in silently
would turn a translation into half the binary without anyone noticing.

## Symbol resolution

`ip2pwa` reads `LC_DYLD_CHAINED_FIXUPS`' imports table and walks `__TEXT,__stubs`
(`adrp`/`ldr`/`br`) to learn which import each stub jumps to. A `bl` to a stub is
no longer "unknown address": it is a named dependency.

Retain/release family gets an **empty** wasm body (identity under a runtime that
never frees: the argument is already in `x0`). Everything else gets a stub that
traps, so calling an unimplemented symbol fails loudly and the name is recorded
in `translate.json`.

*(Historic: earlier build and tool version; current numbers in "After the 2026-12-01 audit".)*
Measured on ISyWebKit: **994 translatable closures** (was 498), of which **709**
need only identity shims, 36 hit a genuinely unknown name, 2420 still use
instructions we do not decode.

## Type metadata

`ip2pwa types <ipa>` walks `__swift5_types`: each entry is a relative pointer to
a type descriptor, which carries the name and — useful — the address of its
**metadata accessor**, a real function in the image.

ISyWebKit: 50 types (`Controller`, `ContentView`, `NavigationCommand`, ...).

That accessor is what `swift_getTypeByMangledNameInContext` would hand back. The
static rewrite (call site → name → accessor) is implemented and unit-tested, but
fires **0 times** on this binary: optimized Swift routes the lookup through an
in-image helper whose `x0` is a parameter, so the name is not recoverable at the
call site. That needs a runtime resolver, not a peephole — it is the next step,
and it is stated as such rather than papered over.

### Field descriptors: names, never offsets

`ip2pwa fields <ipa> [--sym <tipo>]` reads each type's `FieldDescriptor`.
The record is `{Flags, MangledTypeName, FieldName}` — **there are no offsets in
it**. TrackMetadata, 7 fields, as the binary declares them:

```
id           SSSg        artworkURL    URL?
title        SSSg        canonicalURL  URL?
artist       SSSg        durationMS    SiSg
album        SSSg
```

Size, stride and alignment live in the value-witness table, which for these
types is filled in by the runtime (`MetadataValues.h:167`, bit `Incomplete =
0x00400000`). `docs/META-06-COMPLETITUD-REPORT.md` has the reasoning and the
falsation.

## Runtime type resolver (and why it does not fire yet)

The lookup is no longer a blind trap: the generated stub compares the incoming
name pointer against a table of mangled-name literals resolved at translate
time, calls that type's metadata accessor through the function table, and traps
only if nothing matches. The interpreter mirrors it exactly.

Measured on ISyWebKit: **`mangled_sites=0`**. The type names are not `$s…`
strings in `__cstring`; Swift passes a pointer that the in-image helper
dereferences (`ldr x0, [x0]`) — a relative reference into `__swift5_typeref`,
sometimes compressed (`\x9e\x81\x01` before the name).

So 76 closures need a type lookup and **none are servable yet**.

### The decoding attempts, and what they ruled out

Three keying rules, all measured, all zero on this image:

| rule | what it keys on | result |
|---|---|---|
| `$s…` literals | plain mangled strings in `__cstring`/`__const` | 0 (only 7 `$s` strings exist, all symbol names with suffixes) |
| packed-name walker | `<len><ident>` chains in `__swift5_typeref` | 0 |
| raw identifiers | `<name><kind-letter>` anywhere in those sections | 0 |

The only `TrackMetadataV` in the file lives in the **`__LINKEDIT` symbol string
table**, which is not what the runtime reads.

And the runtime trace on a real closure settles it: the first unresolved symbol
is `_$s10Foundation3URLVMa` — a *foreign* type's metadata accessor. The type
lookup is never even reached. **The blocker is not the name format; it is that
the registry only knows the 50 types declared in this image.**

## Asking why a function cannot run

```bash
ip2pwa needs ISyWebKit.ipa --sym '_$s13ISyWebKitCore13TrackMetadataVwcp'
```
```
  functions=2 instructions=118 externals=4
  necesita metadata de tipos extranjeros:
    Foundation.URL
  necesita simbolo: _memcpy
  necesita simbolo: _swift_getTypeByMangledNameInContext
  => NOT_RUNNABLE: faltan dependencias
```

and the one that does run reports `externals=0 => RUNNABLE`.

`swiftdep.zig` classifies a symbol by its mangled shape: `_$s10Foundation3URLVMa`
is module `Foundation`, type `URL`, suffix `Ma` (metadata accessor). That is what
turns a wall into a list.

Across the whole binary: **33 closures need Combine, 28 SwiftUI, 14 Foundation**.

## Execution catalog

```bash
ip2pwa catalog ISyWebKit.ipa --out catalog/
```
```
catalog: 3475 discovered, 1013 translated, 728 linkable, 2 runnable, 2 invocable, 2 verified
```

One entry per closure with: stable id (`sha256(symbol + artifact sha)`), symbol,
module, instruction count, shims, foreign types, external symbols, the five
states, the ABI verdict, the blocker reason and — for invocable entries only —
the wasm path plus its sha256.

States are separate on purpose: **linkable** keeps its old meaning (no
unresolved external symbols); **runnable** adds "ABI declared"; **invocable**
adds "a wasm artifact was emitted".

ABI comes from `contracts.zig`, a declared table — never from a mangled name.

## Foreign metadata

First experiment (singleton-metadata identity) is **falsified by execution** and
documented in `docs/PROPOSAL-FOREIGN-METADATA.md` §10: it changes the
classification by exactly the predicted 33 closures, but the accessor passes
`x0 = 0` and the identity returns it, so the caller dereferences null. The cheap
path does not exist; those closures need real metadata production.

## Layout

```
src/macho/{types,parser}.zig   vendored verbatim from WINS-MachO (REUSED)
src/macho/extras.zig           iOS load commands WINS-MachO does not model
src/zip.zig                    zip reader with explicit extraction guards
src/inspect.zig                phase 0: artifact -> evidence/
src/a64.zig                    decoder + IR + reference interpreter (oracle)
src/wasm.zig                   ARM64 -> wasm32 AOT emitter
src/extract.zig                symbol -> function bytes inside a Mach-O
corpus/001_pure_arithmetic/    IP2PWA-001 source + native reference
tools/gate.sh                  differential gate
tools/layout_gate.sh           model reproduces the binary's own complete types
tools/make_pwa.sh              assemble dist/
dist/                          installable PWA hosting the translated module
docs/                          architecture, reuse matrix, baseline, handoff
```

## What this is not

- Not a jailbreak, not a FairPlay circumvention, not device modification.
  `cryptid != 0` is reported as `ENCRYPTED_UNSUPPORTED` and stops there.
- Not an iOS reimplementation.
- Not a UI rebuild. A hand-written JavaScript lookalike is explicitly **not**
  evidence of translation.
