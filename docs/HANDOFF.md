# Handoff

State: phases 0, 1, 2, 3, 3b (image relocation) and 3c (real app artifact,
published inside ISyMusic) done and reproducible. Nothing beyond them is
claimed.

Done since the previous handoff: `leaves` (find translatable functions in a real
Mach-O), thunk following (`b` at entry, for `@_cdecl`/`__stubs`), bind fixups
zeroed instead of aborting, and `ISyMusic/web/ipa/` hosting the translated
module.

## Run this first

```bash
cd "$HOME/Development/ISyCo Git/ip2pwa"
zig build && ./tools/gate.sh        # must print GATE PASSED
./tools/make_pwa.sh                 # dist/ regenerated
```

If the gate fails, the last translator change is wrong — not the corpus, not the
reference. The reference is compiled from the same `f.c` on the host.

## Next milestone, in order

### 1. Image relocation — DONE (2026-11-29)

- `src/image.zig` slides the image to `new_base = 0x1000`, skips
  `VM_PROT_NONE` (`__PAGEZERO`) and keeps BSS-only segments in the map.
- `LC_DYLD_CHAINED_FIXUPS` (`PTR_64`, `PTR_64_OFFSET`) and the classic
  `LC_DYLD_INFO` rebase opcode machine are both implemented.
- Exit criterion met: `IP2PWA-002` reads a global and dereferences a relocated
  pointer, and returns the native value in the interpreter and in wasm.
- Negative control (`--no-relocate` → 33 instead of 28810) is part of the gate.
- **Not done**: `bind` fixups (imported symbols). Any artifact with imports
  still stops at `BoundPointerUnsupported`.

### 1b. Reduce the module size (quick win)

The app module is 936 KB because every file-backed segment is embedded as wasm
data. Emit only the segments reachable from the function's `adrp`/`adr`
constants (plus `__DATA*`), and the probe should drop to a few KB. Do not skip
`__TEXT` blindly: literal pools live there.

### 2. Multi-function modules — DONE (2026-11-29)

- `bl` targets resolve inside the image; out-of-image targets abort with
  `CallTargetOutsideImage` (no stubs).
- One wasm function per guest function, direct `call` (no indirect table yet
  because `blr` is still unsupported).
- Recursion and tail calls (`b` to another function entry) work; verified by
  `corpus/004_multi_function` and by 484 closures found in ISyWebKit.

Indirect calls (`blr`/`br`) are done too: `call_indirect` against a resolver,
with function pointers sourced from relocation data behind `--roots`.

Measured effect: 484 → 498 closures. Small on purpose — the new failures are
`needs_external`, not decoding.

Atomics are done too (LL/SC, `ldar`/`stlr`, single-threaded semantics):
`undecodable` fell 2400 → 2315 and `needs_external` rose 552 → 637. Another 85
functions decode and immediately ask for a symbol.

Symbol resolution is in: 498 → 994 closures, 709 of them needing only the
retain/release identity shims.

**The wall moved again, and it is now the Swift runtime itself.** The top symbols
are `swift_getTypeByMangledNameInContext`, `Hasher`, `swift_getSingletonMetadata`,
`swift_initStaticObject`. Those are not no-ops: they implement type metadata,
hashing and lazy initialisation. Making them work means implementing a slice of
libswiftCore against the relocated image — not another instruction.

Next, in order: (1) a **runtime** resolver for `swift_getTypeByMangledNameInContext`,
(2) `Hasher`, (3) static initialisers (`__mod_init_func`).

The registry half is done (`swiftmeta.zig`: 50 types with accessor addresses,
matcher unit-tested). The runtime half is also written: a dispatching stub plus
the interpreter mirror.

It fires zero times because **the image contains no plain mangled literals** to
key on: `mangled_sites=0`. The name argument is dereferenced by an in-image
helper and lives in `__swift5_typeref` as a relative (sometimes compressed)
reference — `\x9e\x81\x01` then the name.

The `__swift5_typeref` decoding was attempted (three keying rules, all measured
at zero sites). The decisive trace shows why: the first unresolved symbol in a
real closure is `_$s10Foundation3URLVMa`, a **foreign** type accessor, so the
lookup never runs.

`__swift5_typeref` is a **stream with a kind byte**, not a flat pointer array
(falsified: 300/3192 resolvable). The exact format lives in IRGen `TypeRef.h`,
which is not in the public headers; get it from a Swift source checkout before
touching the resolver. See `docs/PROPOSAL-FOREIGN-METADATA.md` §11.

**Do not spend more time on the mangled-name format.**

The foreign-module strategy is in: `swiftdep.zig` classifies symbols by mangled
shape and `ip2pwa needs` prints exactly what a closure lacks (`Foundation.URL`,
`_memcpy`, ...). `translate.json` carries `foreign_modules` / `foreign_types`.

Measured across ISyWebKit: 33 closures need Combine, 28 SwiftUI, 14 Foundation.

Execution catalog is live (2026-11-30): `ip2pwa catalog` emits one entry per
closure and the PWA at `/ipa/catalog/` explores, inspects and runs the two
entries with a declared ABI. Evidence: `docs/EVIDENCE-CATALOG.md`.

Foreign-metadata experiment 1 (singleton identity) **falsified by execution** —
see `docs/PROPOSAL-FOREIGN-METADATA.md` §10. The cheap path does not exist; those
33 need real metadata production.

Next: decide the policy per module — ship its metadata with the artifact, or
refuse the translation with that list. The list already exists, so this is a
product decision, not a research one.

### 3. `IP2PWA-003` Objective-C dispatch

Requires 1 and 2. Target: a class with two methods, called through
`objc_msgSend`. Selector → index table; class model in linear memory.

### 4. `IP2PWA-005` UIKit Counter

Only after 1–3. See `docs/BASELINE.md` §"Dependency report" for the ordered
blockers and why Objective-C is the right target (`IysCodeMovil.ipa` needs 1996
`libswiftCore` symbols; a DmProbe-scale app needs 9 UIKit ones).

## Deliberate non-goals

- `cryptid != 0`: stops at `ENCRYPTED_UNSUPPORTED`. No decryption path exists in
  this repository and none should be added.
- Reconstructing a UI in JavaScript from screenshots/assets. That is phase-6
  product work with a different evidence standard, and it is not translation.

## Known sharp edges

- The block-dispatch emitter compares `pc` linearly. Fine at 13 blocks, wrong
  shape at 10k. Replace with `br_table` before measuring performance, not before.
- `emitModule` hardcodes 3 `i64` parameters. Any other arity needs a signature
  change plus a param→local map.
- The decoder's bitfield path only accepts the aliases the corpus uses
  (`LSL/LSR/ASR` immediate, `SXTW/UXTW`). Generic `UBFM`/`SBFM` with arbitrary
  `immr/imms` is rejected on purpose.
- `CoreGraphics`/`Metal` never enter this pipeline as code; only as symbol names
  in `dependencies.json`.
