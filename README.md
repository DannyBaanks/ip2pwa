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
| 3 — ARM64 → WASM | `DEMONSTRATED` for one function, 8 input vectors, O0 and O2 |
| 4-8 | not started |

`NOT_DEMONSTRATED`: any app that imports a single Darwin symbol, UIKit,
Objective-C dispatch, Metal, multi-function translation, heap.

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

One C function compiled to ARM64 for iOS is recovered from `__TEXT.__text`,
decoded, translated to a WebAssembly module, and executed in a browser-capable
runtime — with identical results to a native build of the same source.

```
input (a,b,c)                      native    interp-O2    interp-O0   wasm-O2/O0
7 11 13                            868205       868205       868205  868205/868205
0 0 0                                4096         4096         4096    4096/4096
-5 3 7                             834181       834181       834181  834181/834181
```

Reproduce with `./tools/gate.sh`; the numbers are produced by running things,
never hardcoded.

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
