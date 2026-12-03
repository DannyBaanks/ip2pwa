# IPWA security report (v0.1 experimental)

Scope:

- the container reader/writer (`tools/ipwa/lib`);
- the web runtime (`ipwa/runtime`);
- the browser host (`tools/ipwa/serve.mjs`);
- the iOS host (`native/ios`): compiled, and run in the iOS Simulator by CI job `ios-host`.
  It has not run on a device.

## Threat model

| asset | attacker | goal |
|---|---|---|
| user's device / files | malicious or tampered `.ipwa`, hostile IPA input, web content inside the package | escape the container, run native code, read files, exfiltrate |
| integrity of results | buggy translator, wrong wasm | report a function as correct when it is not |
| user credentials (Apple ID, BYOK keys) | any remote party | collect them |

## Controls and their evidence

| # | control | evidence | label |
|---|---|---|---|
| S1 | ZIP profile: traversal, absolute paths, backslash, drive letters, NUL, non-NFC, duplicates (exact, case, NFKC), symlinks, directories, encryption, data descriptors, extra fields, ZIP64, prefix/suffix bytes, comments, overlapping entries, CRC, size lies, bombs (declared-size bound + ratio), limits | `tools/ipwa/test/zip.test.mjs`, 33 tests | DEMONSTRATED |
| S2 | integrity: unlisted, missing, mismatched, CRLF, unsorted, duplicate lines | `package.test.mjs` | DEMONSTRATED |
| S3 | manifest: strict JSON (duplicate keys at any depth), closed schema, closed capability list, `remoteContent: deny` only, version gates, semantic checks | `package.test.mjs`, `runtime-core.test.mjs` | DEMONSTRATED |
| S4 | integrity ≠ authenticity: a consistently re-hashed forgery verifies; a pinned digest rejects it | `package.test.mjs` | DEMONSTRATED |
| S5 | wasm: hash checked before compile, no imports, one export, typed args, KAT gate on the exact bytes, Worker isolation with timeout | `package.test.mjs`, `runtime-core.test.mjs`, Chromium E2E (infinite loop killed in ~300 ms) | DEMONSTRATED |
| S6 | wrong wasm with a valid hash is detected by semantics, not hashes (legacy ISyMusic wasm → FAILED 9/15; synthetic `a-b` instead of `a+b` → FAILED) | `verify --kat`, E2E, `package.test.mjs` | DEMONSTRATED |
| S7 | bridge policy (JS side): method allowlist, arg validation before send, permission enforcement, result schema (fake-success → PROTOCOL), unknown error codes → PROTOCOL, id mismatch, timeouts with cancel, AbortSignal, event allowlist | `bridge.test.mjs` against a **test double** | DEMONSTRATED (JS policy only) |
| S8 | bridge policy (Swift side): main frame + `ipwa://app` origin, compiled-in allowlist identical to the contract, `Args.only` + typed accessors, deadlines, cancellation | `contract-drift.test.mjs`; `ios-host` self-test sends raw messages to the Swift handler: `v:2` → VERSION, unknown cap/method → METHOD_DENIED, extra envelope key / non-JSON → PROTOCOL, extra arg / path token / unknown token → INVALID_ARGS | DEMONSTRATED (iOS Simulator) for allowlist, envelope and args · deadlines/cancellation and the non-main-frame refusal NOT_DEMONSTRATED (no test reaches them) |
| S9 | CSP in the browser host: `script-src 'self' 'wasm-unsafe-eval'`, `frame-src 'none'`, `object-src 'none'`, `form-action 'none'`, `base-uri 'self'` | Chromium E2E: remote script blocked, injected inline script not executed, `eval`/`new Function` from page code blocked, remote iframe blocked | DEMONSTRATED (Chromium) |
| S10 | iOS host: navigation lockdown (only `ipwa://app`), no popups, no ATS exceptions, refuses to start on a bad package, content-process termination → reload from the verified bundle | `ios-host` self-test: https main-frame navigation cancelled; CSP blocks remote iframe/script; scheme handler 404s unlisted and encoded-traversal paths; tampered copies refused (hash, unlisted, symlink, missing, pin) | DEMONSTRATED (simulator) for navigation, CSP, scheme handler, package refusal · content-process termination NOT_DEMONSTRATED |
| S11 | no Apple credentials, keys or BYOK secrets handled by ip2pwa infrastructure | design (there is no server component) | INFERRED |

## Residual risks and open issues

1. **`connect-src https:`.** ISyMusic's Discovery feature posts to a relay URL **typed by the
   user** (BYOK, `discovery.js`), so the CSP cannot list the host in advance. As a result,
   script running inside the package can reach any HTTPS origin. Since only package code can
   run (S9), the risk is limited to the shipped ISyMusic code itself.
   Mitigation options for v0.2:
   - a per-user allowlist stored outside the package;
   - routing Discovery through a bridge capability that shows the destination.
2. **Secure context of `ipwa://` in WKWebView: verified in the simulator only.**
   `ipwa://app` is a secure context there: `crypto.subtle` and OPFS work, and service
   workers are not exposed. On a device this is unverified. If it ever is not a secure
   context, `crypto.subtle` goes missing; a pure-JS SHA-256 fallback exists and is tested
   against node:crypto.
3. **Main-thread fallback.** If Workers are unavailable, wasm runs on the main thread
   **without** a timeout. This is reported as `isolation` in the panel.
4. **KATs sample the input space.** `SEMANTICALLY_VERIFIED` is evidence, not a proof of
   equivalence. It means:
   - equal on the KAT set at load time;
   - in CI and `isymusic-package.test.mjs`, the packaged wasm also equals the JS reference
     on 20 000 random vectors per function, with edge and negative values mixed in;
   - the JS and Python references agree with each other on 3 000 random vectors.
   For `shouldRelaunchOnForeground` the KAT set is the full domain (4 inputs).
5. **Swift host: simulator only.** Before it was compiled, executable checks found two bugs
   (a wrong EQ test constant, a spectrum scaling error). Compiling and running it in the iOS
   Simulator found four more:
   - a vDSP exclusivity violation;
   - an EQ format mismatch that stopped the engine from starting;
   - a mixer tap installed without an output format;
   - an untyped missing-file error.
   Security claims about the host hold for the simulator. A physical device has not been
   tested.
6. **Supply chain.**
   - ISyMusic is pinned by commit and the IPA by SHA-256.
   - npm dev tools (`playwright-core`, `@sparticuz/chromium`) are used only for the E2E
     harness and are not shipped in the package.

## Reporting

Use private GitHub security advisories on `DannyBaanks/ip2pwa`.
