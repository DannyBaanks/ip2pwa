# WINS-MachO reuse matrix

Source inspected read-only at
`~/Development/ISyCo Git/WINS`, branches:

```
feat/wins-macho                       ca92acf
feat/wins-macho-foundation            7bdc14e
feat/wins-macho-abi-hardening-fuzzer  f5b904d
```

Scope of the claim: this matrix describes **what ip2pwa can use today**, not
what WINS-MachO achieves on macOS. A macOS `READY` result is not an iOS result.

| Component | Lines | Classification | Why |
|---|---|---|---|
| `macho/types.zig` | 280 | **REUSED** | Extern structs and constants. `CPU_TYPE_ARM64` and `MH_MAGIC_64` are exactly what iOS needs. Vendored byte-identical. |
| `macho/parser.zig` | 320 | **REUSED** | Parses segments, sections, dylibs, symtab, chained fixups. Verified on 5 artifacts: 4 arm64 iOS IPAs + 1 corpus `.app`. |
| `macho/exports.zig` | 114 | REUSED (later) | Export trie. Not needed until symbol resolution crosses modules. |
| `loader/image.zig` | 48 | **UNSUPPORTED for wasm** | `mmap` + page protection + slide. No executable mapping exists in wasm. |
| `loader/mapper.zig` | 154 | **UNSUPPORTED for wasm** | Same: maps segments at requested vmaddrs with `mprotect`. |
| `loader/entry.zig` | ~ | **UNSUPPORTED for wasm** | Jumps to the entry point. In wasm there is no indirect jump to arbitrary code. |
| `dyld/resolver.zig` | 633 | ADAPTED (phase 4) | Symbol resolution logic is reusable as *policy*; the host calls behind it are native. IP2PWA-001 needs none (0 imports). |
| `dyld/rpath.zig` | ~ | ADAPTED (phase 4) | Path resolution is pure string logic — portable once there is a virtual FS. |
| `darwin/objc.zig` | 502 | **REIMPLEMENTATION_REQUIRED for wasm** | Native object model over host memory + locks. Semantics are the spec; the code cannot ship to wasm. |
| `darwin/foundation.zig` | 1335 | **REIMPLEMENTATION_REQUIRED for wasm** | Same. Also depends on host filesystem/threads. |
| `darwin/swift.zig` | ~ | REIMPLEMENTATION_REQUIRED | Swift runtime ABI surface. Note: `swiftwasm` already targets wasm32 upstream and is the thing to study, not port. |
| `darwin/dispatch.zig` | ~ | ADAPTED (phase 4) | GCD maps onto an event loop + workers; must not be silently aliased to `setTimeout`. |
| `darwin/libcxx.zig` | ~ | REIMPLEMENTATION_REQUIRED | Native C++ ABI over host libc. |
| `darwin/unwind.zig` | ~ | ADAPTED (phase 4) | Compact-unwind record *decoding* is portable data logic; the actual unwinding is not. |
| `runtime/{runner,trace,signals,evidence}` | ~ | **UNSUPPORTED for wasm** | Signals, `ptrace`, process control. |

## Evidence for "REUSED"

`src/macho/{types,parser}.zig` in this repo are byte-identical copies:

```bash
git -C "$HOME/Development/ISyCo Git/WINS" show \
  feat/wins-macho-abi-hardening-fuzzer:wins-macho/src/macho/parser.zig | sha256sum
sha256sum src/macho/parser.zig
```

They were exercised, not just copied: the inspector parsed
`IysCodeMovil.ipa` (2298 undefined symbols), `ISyWebKit-unsigned.ipa` (621),
`ISyMCP.ipa` (587), `DmProbe.ipa` (56) and the corpus `.app` (0).

## The line the matrix draws

A native Mach-O loader that `mmap`s executable pages is **not** a browser
runtime. WINS-MachO answers "can Linux execute this Darwin binary natively?".
ip2pwa answers "can this binary's behaviour be reproduced inside wasm?" — a
different question with a different execution mechanism. The structural part
(parsing, symbol tables, section layout) transfers; the execution part does not.

## What is NOT_DEMONSTRATED

- WINS-MachO running an `arm64-ios` binary on Linux. The host here is
  `x86_64`; the native loader path would need an ARM64 host or an emulator.
- Any reuse of `objc.zig`/`foundation.zig` inside wasm.
- iOS ABI details beyond the integer-subset executed by IP2PWA-001 (no varargs,
  no `x18` reservation handling, no PAC).
