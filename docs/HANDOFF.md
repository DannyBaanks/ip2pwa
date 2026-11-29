# Handoff

State: phases 0, 1, 2, 3 done and reproducible. Nothing beyond them is claimed.

## Run this first

```bash
cd "$HOME/Development/ISyCo Git/ip2pwa"
zig build && ./tools/gate.sh        # must print GATE PASSED
./tools/make_pwa.sh                 # dist/ regenerated
```

If the gate fails, the last translator change is wrong — not the corpus, not the
reference. The reference is compiled from the same `f.c` on the host.

## Next milestone, in order

### 1. Image relocation (unblocks everything)

Neither the translator nor any ObjC work can progress without it.

- Rebase the thin slice so `__TEXT` starts at 0 instead of `0x100000000`.
- Decode `LC_DYLD_CHAINED_FIXUPS` (`__TEXT,__chain_starts` / `DYLD_CHAINED_PTR_64*`),
  add `slide`, rewrite each pointer in `__DATA`/`__DATA_CONST`.
- Apply `LC_DYLD_INFO` rebase/bind opcodes for older artifacts.
- Exit criterion: a function that reads a global via `adrp/add` returns the
  same value natively, in the interpreter, and in wasm.

`adrp`/`add` (immediate) are not implemented in the decoder yet; they are the
canonical first evidence that relocation works.

### 2. Multi-function modules

- Resolve `bl` targets inside the image; out-of-image targets must be
  `Unsupported`, never a stub.
- One wasm function per guest function, plus a `call_indirect` table.
- Still no shims: `IP2PWA-002 (memory and state)` is the natural next corpus item.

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
