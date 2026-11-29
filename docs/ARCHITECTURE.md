# Architecture

## Pipeline

```
.ipa / .app
   │  zip guards (paths, sizes, methods) or directory walk
   ▼
artifact.json  macho.json  symbols.json  dependencies.json  compatibility.json
   │                                     └─ verdict: analyzability only
   ▼
Mach-O thin slice ──► vendored WINS-MachO parser (segments, dylibs, symtab)
   │
   │  symbol table → vaddr → containing section → __TEXT.__text bytes
   ▼
ARM64 decoder ──► IR (40 ops) ──┬──► reference interpreter  (oracle)
   │                            └──► wasm32 emitter        (product)
   ▼
program.wasm  (exports run(a,b,c) -> i64 and memory)
   ▼
PWA: runtime.js loads it, calls run, prints the result
```

## Decisions that matter

### Block dispatch instead of CFG relooping

Every basic block becomes a guarded region inside a `loop`, selected by a `pc`
local:

```
block $exit
  loop $dispatch
    if (pc == 0) { ...insns...; pc = 1; br $dispatch }
    if (pc == 1) { ...insns...; pc = 3; br $dispatch }
    ...
  end
end
```

Why: a translated module can then accept **any** control flow the interpreter
accepts. Restructuring arbitrary ARM64 CFGs into structured wasm `block`/`loop`
trees is where translators usually lose correctness, and correctness is the only
thing this phase is proving. The cost is a linear scan per block
(O(blocks) compares) — measured only as "not the bottleneck yet", not optimised.

Upgrade path (not implemented): `br_table` on `pc` gives O(1) dispatch without
changing the block layout.

### Register file

`x0..x30` are wasm locals. `sp` is a local (ARM `r31` means SP in add/sub
immediate and load/store base, ZR everywhere else — the emitter distinguishes).
`pc` and the four flag bits are locals too.

Function parameters land in locals 0..2, which are exactly `x0..x2` by AAPCS64
coincidence of layout, so no parameter shuffling is emitted.

### Flags

NZCV are four `i32` locals holding 0/1. Conditions are computed from them
directly (`hi` = C ∧ ¬Z, `ge` = N==V, ...). Subtraction sets
`C = (u)a >= (u)b`, `V = ((a^b) & (a^res)) < 0`; addition uses `C = res < a`
and the `~ (a^b)` form. 32-bit variants operate through `i32.wrap_i64` and
re-extend with `i64.extend_i32_u`, which is what makes `subs w8,w8,#4` and
`cmp x8,#0` behave differently in the same function.

### umulh

WebAssembly has no 64×64→128 `mulhi`. It is synthesised from four 32-bit partial
products:

```
p0 = (a&m)*(b&m); p1 = (a>>32)*(b&m); p2 = (a&m)*(b>>32); p3 = (a>>32)*(b>>32)
mid = (p0>>32) + (p1&m) + (p2&m)
hi  = p3 + (p1>>32) + (p2>>32) + (mid>>32)
```

Exact by construction, and the differential gate exercises it (the `%` in
IP2PWA-001 compiles to `umulh` + `msub` at `-O2`).

### Division

ARM returns 0 for divide-by-zero; wasm **traps**. The emitter materialises the
ARM semantic with an `if (divisor == 0)` producing 0, so the guard runs before
the division that would trap. `INT64_MIN / -1` wraps instead of trapping, which
the interpreter handles explicitly.

### Image relocation (phase 3b)

`__TEXT` lives at `0x100000000`; wasm32 tops out at 4 GiB. `src/image.zig`
copies every non-`VM_PROT_NONE` segment to `0x1000 + (vmaddr - orig_base)`,
keeps BSS-only segments in the address map, and rewrites absolute pointers from
`LC_DYLD_CHAINED_FIXUPS` (`PTR_64` / `PTR_64_OFFSET`) or the classic
`LC_DYLD_INFO` rebase opcode machine.

`adr`/`adrp`/`add` are deliberately **not** patched: they are PC-relative, so
translating the code at its new address makes them resolve correctly with no
rewriting. That is the property that makes this cheap; it dies the moment
anything computes an address from a stored absolute value, which is exactly
what the chained fixups repair.

### Memory

Enough 64 KiB pages for the relocated image plus a 64 KiB stack. Guest `sp` starts at 65536 and grows down. Addresses are
`base64 + imm` wrapped to `i32`. The corpus binary's `__PAGEZERO` at
`0x100000000` means absolute guest pointers do not fit wasm32 — irrelevant here
because IP2PWA-001 has no pointers, and it is the first blocker for anything
heap-allocated (see `docs/BASELINE.md`).

### Evidence, not prose

`translate.json` records the symbol, its vaddr, section, instruction count, block
count, wasm size, wasm SHA-256 and an opcode histogram. `inspect` writes
`SHA256SUMS` over its own outputs. A claim without a hash is a story.
