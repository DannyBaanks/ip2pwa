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
| 4-8 | not started |

`NOT_DEMONSTRATED`: any app that imports a single Darwin symbol, UIKit,
Objective-C dispatch, Metal, multi-function translation, heap, `bind` fixups.

## Quick start

```bash
zig build
./zig-out/bin/ip2pwa inspect <app.ipa|App.app> --out evidence/x   # phase 0
./tools/gate.sh                                                   # phase 3 gate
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
