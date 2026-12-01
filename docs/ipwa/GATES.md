# IPWA gates, evidence and limitations (Phase V)

## Evidence levels

Each gate states the highest level reached:

| level | meaning |
|---|---|
| **code** | the code is written |
| **compiled** | it was compiled |
| **executed** | it ran |
| **equivalence** | the output equals an independent reference |
| **integrated** | it works inside the real app |
| **hardware** | it was validated on a physical device |

Labels:

- **DEMONSTRATED**: executed here, reproducible (REPRODUCE.md);
- **INFERRED**: follows from demonstrated facts;
- **NOT_DEMONSTRATED**: not executed;
- **FAILED**: executed and wrong.

Package under test:

- `ISyMusic.ipwa`, digest `aac71e58…dcc8`;
- file `17db66ef…2b5c`.

The iOS host results come from the `ios-host` CI job, which bundles the package built by
the `ipwa` job of the same run. That package is byte-identical to this one (asserted in CI).

The gate numbering below is this project's mapping of the Phase V brief, by content.

| gate | criterion | level reached | label | evidence |
|---|---|---|---|---|
| IPWA-01 | spec v0.1 + JSON Schemas, generated from the normative schema, drift-checked | executed | DEMONSTRATED | `SPEC-v0.1.md`, `gen-schema --check` |
| IPWA-02 | strict manifest validation (strict JSON, closed schema, semantics, versions) | executed | DEMONSTRATED | `package.test.mjs`, `runtime-core.test.mjs` |
| IPWA-03 | reproducible build: two builds byte-identical | executed | DEMONSTRATED (same machine and **across machines**) | local `cmp`; CI job `IPWA` builds twice + `cmp`, then asserts the CI file sha256 equals `evidence/ISyMusic.ipwa.sha256` built in the sandbox (byte-identical, Linux runner vs sandbox). Requires the recorded toolchain (Node 22.22.3, Zig 0.16.0): `evidence/build.json` records it |
| IPWA-04 | build / inspect / verify / extract CLI with meaningful exit codes | executed | DEMONSTRATED | `package.test.mjs` (CLI test), `evidence/inspect.txt`, `verify-kat.txt` |
| IPWA-05 | hostile packages rejected (traversal, duplicates, symlinks, malformed, bombs, limits, polyglots) | executed | DEMONSTRATED | `zip.test.mjs` (33) |
| IPWA-06 | tampering detected; integrity ≠ authenticity; pinning works | executed | DEMONSTRATED | `package.test.mjs` |
| IPWA-07 | real ISyMusic frontend inside the package, boots, works offline | integrated (Chromium, iOS Simulator WebKit) | DEMONSTRATED (Chromium; WKWebView in the iOS Simulator) · NOT_DEMONSTRATED (device) | E2E: boot, `ISyMusicDebug`, offline with network cut; `ios-host` self-test: boot from `ipwa://app` in WKWebView |
| IPWA-08 | ≥1 IPA function → wasm, invocable from JS with runtime inputs, traceable provenance | equivalence | DEMONSTRATED | 3 modules; provenance (IPA sha, vaddr, symbol, translator commit, translate.json); panel form input; E2E |
| IPWA-09 | the cneg (`acc<0`) cases are detected; the legacy ISyMusic wasm is reported FAILED | equivalence | DEMONSTRATED | KAT 15/15 vs legacy 9/15; random-vector differential |
| IPWA-10 | a genuinely useful IPA function integrated into the app | integrated (Chromium; KATs + calls in iOS Simulator WebKit) | DEMONSTRATED (Chromium; module verified and callable in WKWebView) · NOT_DEMONSTRATED (device) | `shouldRelaunchOnForeground` drives the lifecycle hook (advisory + act) inside ISyMusic |
| IPWA-11 | dynamic capability resolution with fallbacks and reasons; unresolved required capabilities never faked | executed (browser host, iOS host in simulator) | DEMONSTRATED (browser; native strategies in the iOS Simulator) | `bridge.test.mjs`, E2E caps checks; `ios-host`: five capabilities resolve to the native host, `lifecycle.foreground` stays `wasm` |
| IPWA-12 | bridge v1: deny-by-default, typed errors, timeouts, cancellation, permissions, events, remote content denied | JS: executed vs test double · Swift: executed in the iOS Simulator | DEMONSTRATED (JS policy; Swift native side in the simulator: version, unknown capability/method, envelope, args, tokens, remote navigation, CSP) · NOT_DEMONSTRATED (Swift timeouts/cancellation, picker permission UI) | `bridge.test.mjs`, `contract-drift.test.mjs`, `ios-host` self-test |
| IPWA-13 | native audio adapter (AVAudioEngine, EQ, session, lock screen, interruptions, routes) works | executed (iOS Simulator) | DEMONSTRATED (simulator: load/play/pause/seek/stop, EQ enable, spectrum peak, malformed file → error) · NOT_DEMONSTRATED (background, lock screen, interruptions, routes: device only) | `ios-host` self-test; bug found and fixed: EQ format mismatch (-10868) |
| IPWA-14 | DSP validated with synthetic frequency fixtures | equivalence (reference model; AVAudioUnitEQ in the simulator) | DEMONSTRATED (model, two methods agree; AVAudioUnitEQ offline render matches ISyMusic's Web Audio chain for 7/7 presets within ±0.32 dB, tolerance ±1 dB) · NOT_DEMONSTRATED (device hardware) | `dsp.test.mjs`, `fixtures/dsp/*`, `native/ios/ci/compare-eq.mjs` |
| IPWA-15 | negative controls (Track H) | executed | DEMONSTRATED (see table below) | unit tests + E2E |
| IPWA-16 | iOS host builds, signs and installs under user control | compiled (device SDK, unsigned) | builds: DEMONSTRATED (simulator + `generic/platform=iOS`, unsigned) · signs/installs: NOT_DEMONSTRATED | `ios-host` job; signing stays with the user's own identity (SIGNING.md) |
| IPWA-17 | honesty: corpus 005 and coverage reported as measured | executed | **FAILED (005)**, reported | CI `known-failures` job; H5 open |

## Track H negative controls

| control | expected | result | where |
|---|---|---|---|
| wrong wasm, valid hash (`a-b` for `a+b`; legacy ISyMusic) | FAILED by KAT, refused by `call()` | ✓ | `package.test.mjs`; E2E `neg-legacy` → `IPWA_E_NOT_VERIFIED` |
| cneg path | 6 vectors diverge on the legacy build, match on the fixed one | ✓ | KAT, differential test |
| missing capability | `IPWA_E_CAPABILITY_UNAVAILABLE` | ✓ | `bridge.test.mjs`; E2E `neg-native` |
| fake-success adapter (`{}` / extra fields / wrong owner) | `IPWA_E_PROTOCOL`, rollback to web | ✓ | `bridge.test.mjs` |
| tampered manifest | `IPWA_E_HASH_MISMATCH` | ✓ | `package.test.mjs` |
| bad hash (wasm in browser) | `IPWA_E_HASH_MISMATCH` | ✓ | E2E `neg-tamper` |
| permission denied (client-side and host-side) | `IPWA_E_PERMISSION_DENIED` | ✓ | `bridge.test.mjs` |
| invalid args (range, type, extra keys, enum domain, traversal token) | `IPWA_E_INVALID_ARGS`, never sent | ✓ | `bridge.test.mjs`, `runtime-core.test.mjs`; E2E `neg-args` |
| bridge timeout | `IPWA_E_TIMEOUT` plus a cancel message | ✓ | `bridge.test.mjs` |
| wasm timeout (infinite loop) | `IPWA_E_TIMEOUT`, worker killed and respawned | ✓ (≈314 ms) | E2E |
| unauthorized web code (remote script, inline injection, eval, remote iframe) | blocked by CSP | ✓ | E2E |
| method outside contract | `IPWA_E_METHOD_DENIED`, never sent | ✓ | `bridge.test.mjs`; E2E `neg-method` |
| malformed audio (not audio, truncated header) | facade reports `error`, never `playing` | ✓ (web owner; native owner in the simulator) | E2E; `ios-host` self-test (`IPWA_E_INVALID_ARGS`, state `error`) |
| tampered package on iOS (byte flip, unlisted file, symlink, missing file, wrong pin, consistent re-hash) | refused with a typed error; only the pin catches a consistent re-hash | ✓ (simulator) | `ios-host` self-test |
| raw bridge messages (v:2, unknown cap/method, extra envelope key, non-JSON) | `IPWA_E_VERSION` / `METHOD_DENIED` / `PROTOCOL` from Swift | ✓ (simulator) | `ios-host` self-test |
| corpus 005 | still failing, still reported | FAILED (kept) | CI `known-failures` |

## Bugs found by this phase's own checks (fixed)

1. `git apply` inside the enclosing repository silently skipped the ISyMusic patch and exited
   0. The first "reproducibility" comparison caught it. Fix: `GIT_CEILING_DIRECTORIES` plus
   `--check` / `--reverse --check`.
2. Swift XCTest constant for Q 1.1 was 1.2690 octaves; the correct value is 1.27012.
3. Swift spectrum power scaling ignored the window's coherent gain.
4. Swift `getSpectrum` accepted `bins: 16.5`.
5. JS `call()` accepted `INVOCABLE` (no KAT) modules; it now requires
   `SEMANTICALLY_VERIFIED`.
6. An E2E check accepted `null` for a required capability; it was split into honest checks.
7. The package digest depended on `HEAD`; it now depends on the translator sources' commit.
8. CI never reproduced the documented digest: `actions/checkout` is shallow (and PR runs use
   a synthetic merge commit), so "last commit touching `src/`" was a different commit. CI now
   builds the real head with full history and asserts byte equality with the documented build.
9. The Node patch version recorded in `evidence/build.json` also changed the digest (CI had
   v22.23.5, the sandbox v22.22.3; every wasm/web/provenance entry was identical). Node is now
   pinned in CI.
10. `build.mjs` copied `native/ios` recursively, so untracked build output or an extracted
    package would enter the package. It now copies git-tracked host files only (minus `ci/`).
11. Swift, found by compiling and running in the simulator: vDSP exclusivity violation;
    EQ format mismatch making `engine.start()` fail (-10868); mixer tap installed without an
    output format; untyped missing-file error.
8. Integrating the rewritten master (`8c4c5b5`): it merged with only a trivial textual
   conflict, but `zig build isa` caught a semantic one. `wasm.emitModule` had gained a
   `meta_pairs` parameter. The merged translator was then re-checked:
   - tests 33/33 and ISA 88/88;
   - differential gate PASSED;
   - master's layout/metadata/extrefs gates produce output identical to master alone;
   - package KATs and the 20 000-vector differential pass;
   - Chromium E2E 36/36.
   Master alone still mistranslates the csneg path.

## Limitations

- **iOS evidence is simulator-only.** The Swift host is compiled and run on GitHub's macOS
  runners (job `ios-host`): WKWebView in the iOS Simulator, the real bridge, AVAudioEngine.
  Nothing ran on a physical device. Background audio, lock screen, interruptions, routes,
  signing and installation remain NOT_DEMONSTRATED.
- **`ipwa://` in WKWebView (simulator) is a secure context.** `crypto.subtle` and OPFS work
  there, and service workers are not exposed. The host does not need them, because offline
  comes from the bundle. This is not verified on a device.
- **Translated surface is small.** Of 3 475 functions, 3 are verified and shipped. The useful
  one is 4 instructions. Anything touching Swift runtime metadata, retain/release, String,
  Hasher, Combine, SwiftUI or Foundation is blocked.
- **KAT plus random differential is evidence, not proof.**
- **`connect-src https:`** is required by ISyMusic's user-configured Discovery relay (see
  SECURITY.md).
- **Integrity only.** There are no signatures; authenticity comes only from pinning.
- **Corpus 005 still fails** (H5), and the audit's other open findings (H1–H4, H7, M1–M10)
  are unchanged by this phase.
