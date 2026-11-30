# Execution Catalog — evidence report (2026-11-30)

Artifact: `ISyWebKit-unsigned.ipa` sha256 `21d1d8a9…`.
Catalog: `6686c726…` (653 538 bytes). Tool: ip2pwa `ca54e2e`.

## What the catalog says

```
discovered 3475   translated 1013   linkable 728
runnable 2        invocable 2       verified 2
```

States are independent on purpose:

| state | meaning | how it is decided |
|---|---|---|
| DISCOVERED | the symbol exists in `__TEXT` | symbol table, `N_SECT` |
| TRANSLATED | the closure decodes and builds | `program_builder` |
| LINKABLE | no unresolved external symbols | every external is an identity shim |
| RUNNABLE | linkable **and** an ABI is declared | `contracts.zig` |
| INVOCABLE | runnable **and** a wasm artifact was emitted | emitter |
| VERIFIED | executed against a native reference | contract evidence |

`LINKABLE` keeps the old meaning of "RUNNABLE" (no missing symbols). The extra
layers exist because a translated function is not runnable, and a runnable one
is not invocable from JavaScript with arbitrary arguments.

## Evidence by level

| claim | label | evidence |
|---|---|---|
| symbols discovered (3475) | DEMONSTRATED | `ip2pwa catalog` run + JSON counts |
| code translated (1013 closures) | DEMONSTRATED | same run; 2 wasm artifacts emitted |
| closure linkable (728) | DEMONSTRATED | every external is an identity shim |
| ABI declared for 2 functions | DEMONSTRATED | `contracts.zig`, unit-tested |
| invocation from JavaScript | DEMONSTRATED | worker run in Chromium via CDP |
| real WASM execution | DEMONSTRATED | `probe=868205`, `fold=6226779354184904727` |
| equivalence with a reference | DEMONSTRATED | `swiftc -O` of the same source; 6 + 4 vectors agree |
| execution from ISyMusic | DEMONSTRATED | page `/ipa/catalog/` driven by CDP on the real tree |
| player not regressed | DEMONSTRATED | ISyMusic suite 24/24; no player file touched |
| offline after first visit | DEMONSTRATED | own SW (scope `/ipa/catalog/`) precaches 8 URLs; with the HTTP server killed the catalogue loads, integrity verifies and both functions execute |
| WebKit / Safari | NOT_DEMONSTRATED | only Chromium was run |
| WebKit / Safari | NOT_DEMONSTRATED | only Chromium was run |
| physical iPhone | NOT_DEMONSTRATED | no device access |
| complete app translation | NOT_DEMONSTRATED | 728/1013 still blocked |

## Negative paths (all exercised)

| case | result |
|---|---|
| invalid argument (`abc`) | `REJECTED · argumento 1: se esperaba un entero` |
| module that traps | `TRAPPED · unreachable` |
| module that loops | `TIMED_OUT · límite de 3 s` (worker terminated) |
| user cancel | `CANCELLED · cancelado por el usuario` |
| catalog/manifest mismatch | page refuses, renders nothing |
| blocked closure inspection | 285 blocked; the inspector shows `Foundation.URL` + `_swift_getSingletonMetadata` |
| wasm sha mismatch | worker rejects before instantiating |

The trap/loop fixtures (`trap.wasm`, `loop.wasm`) are **not shipped**: they were
generated for the test and moved out of the published directory.

## Benchmark (Chromium headless, local HTTP, same conditions)

| metric | value |
|---|---|
| catalog size | 653 538 B |
| catalog fetch | 3.1 ms |
| offline load (cache) | catalogue + both wasm served by SW, exec 12 ms / 17 ms |
| JSON parse | 1.7 ms |
| search over 1013 entries | 0.5 ms (54 hits) |
| render first 60 rows | 0.5 ms |
| DOM nodes with 60 rows | 281 |
| worker init + wasm instantiate + run | 14 ms |

One worker per execution, terminated afterwards. No worker pool, no persistent
instances: 2 artifacts of ~940 KB each are fetched on demand.

## Limits, stated on the page itself

- 728 closures are linkable but only 2 have a declared ABI. The other 726 are
  explorable, not invocable, and say why.
- 285 closures are blocked by foreign metadata (Combine, SwiftUI, Foundation).
- Identity shims (`swift_retain`/`_release`/…) are an assumption of a
  never-freeing runtime, not a proof of `libswiftCore` semantics.

## Rollback

- ISyMusic: `git revert 3c8e7e4` removes the catalog page and the one link added
  to `web/ipa/index.html`. The music player files were never touched.
- ip2pwa: `git revert ca54e2e` removes the catalog command, contracts and the
  second probe (the probe itself lives in ISyWebKit, `003c547`).
