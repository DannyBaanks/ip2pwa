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

`MISSING_DEPENDENCIES` is the honest verdict: analysis succeeded, but the binary
imports symbols no shim implements yet. `CANDIDATE` means "zero undefined
symbols", nothing more.

Guards exercised: EOCD scan, central-directory walk, name traversal rejection
(`..`, absolute, backslash), per-entry 256 MiB cap, 1 GiB total cap, method
whitelist (store/deflate), local-vs-central name match.

## Phase 3 — ARM64 → WASM

Corpus: `corpus/001_pure_arithmetic/f.c`, compiled with
`-target arm64-apple-ios17.0`, linked with `-platform_version ios 17.0 17.0`.

| Artifact | Instructions | Blocks | wasm size |
|---|---|---|---|
| `f.macho` (`-O2`) | 40 | 1 | 882 B |
| `f0.macho` (`-O0`) | 75 | 13 | 1231 B |

The `-O0` artifact is the interesting one: 13 basic blocks, stack load/store,
`subs w8,w8,#4`, `b.ge`, `tbz x8,#63`, `sxtw`, `udiv`.

Gate result (`./tools/gate.sh`): **8 input vectors, 5 execution paths each**
(native reference, interpreter O2, interpreter O0, wasm O2, wasm O0) — all equal,
exit 0.

```
GATE PASSED: native == interpreter(O2,O0) == wasm(O2,O0) on 8 vectors
```

Vectors were chosen to cross both source branches (`acc < 0` → `cneg`,
`u > 0x123456789` → `eor`, else → `add`) so a compensating error cannot survive
as "the one number matches".

### Instruction subset actually implemented (40 ops)

`add/sub/adds/subs` (imm + shifted reg), `and/orr/eor/ands` (shifted reg),
`lsl/lsr/asr/ror` immediate, `movz/movn/movk`, `sxtw/uxtw`, `mul/madd/msub`,
`umulh`, `udiv/sdiv`, `csel/csinc/csinv/csneg`, `ldr/str` (1/2/4/8 B),
`b/b.cond/cbz/cbnz/tbz/tbnz`, `ret`, `nop`.

Anything else: `error.Unsupported` + address + raw word, printed to stderr. No
silent NOPs.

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
