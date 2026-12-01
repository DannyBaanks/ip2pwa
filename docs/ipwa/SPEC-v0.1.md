# IPWA — Specification v0.1 (EXPERIMENTAL)

Status: **experimental, feasibility research**. This document describes what the code in
`ipwa/runtime/` and `tools/ipwa/` actually enforces. If they disagree, the code wins and the
disagreement is a bug in the document. The normative manifest schema is
`ipwa/runtime/manifest-schema.js`. `docs/ipwa/manifest.schema.json` and
`provenance.schema.json` are generated from it (`node tools/ipwa/gen-schema.mjs`). A test
fails if they drift (`gen-schema --check`).

IPWA is **not** a universal IPA→PWA converter. It is a container that keeps four things
together and verifiable:

- a web application;
- WebAssembly translated from specific functions of an iOS binary;
- the evidence of what those functions do;
- a contract for native capabilities that a host *may* provide.

## 1. Container

A `.ipwa` file is a ZIP archive with a restricted profile.

| rule | value |
|---|---|
| methods | STORE (0) or DEFLATE (8) only |
| flags | only bit 11 (UTF-8). Encryption, data descriptors and patched data are rejected |
| extra fields, comments, ZIP64, multi-disk | rejected |
| bytes before the first local header or after the EOCD | rejected (no polyglots, no SFX stubs) |
| local vs central header | name, method, flags, CRC and sizes must match. Overlapping entries are rejected |
| entry type | regular files only. Unix mode must be `0100xxx`; symlinks (`0120xxx`) and directories are rejected |
| names | UTF-8, NFC, `/` separators, no `.`/`..`/empty segments, no `\`, `:`, NUL, leading `/`, trailing space or dot. Max 240 bytes, depth 16 |
| top level | exactly: `manifest.json`, `integrity.sha256`, `web/`, `wasm/`, `native/`, `contracts/`, `resources/`, `provenance/`, `evidence/` |
| duplicates | exact, case-insensitive and NFKC-folded collisions are all rejected |
| limits | archive 256 MiB, 4096 entries, 64 MiB per entry, 512 MiB total uncompressed |
| bombs | inflation is bounded by the declared size. Output beyond it → `IPWA_E_BOMB`. Entries over 1 MiB with ratio > 500 → `IPWA_E_BOMB` |
| CRC-32 | verified for every entry |

The **writer** is deterministic:

- entries are byte-sorted;
- DOS timestamp is 1980-01-01 00:00;
- mode is 0644;
- DEFLATE uses level 9, with STORE when that is not smaller;
- there are no extra fields.

Two builds from the same inputs are byte-identical. This was DEMONSTRATED for ISyMusic and
is checked in CI.

## 2. Integrity

`integrity.sha256` lists every other entry exactly once.

- **Line format:** `<64 lowercase hex>␠␠<path>\n`.
- **Ordering:** byte-sorted, LF only, no CR, trailing newline, no self-entry.

**Package digest** = SHA-256 of the bytes of `integrity.sha256`.

A package fails verification when:

- an archive entry is not listed (`IPWA_E_UNLISTED_ENTRY`);
- a listed entry is missing (`IPWA_E_MISSING_ENTRY`);
- a hash differs (`IPWA_E_HASH_MISMATCH`).

> **Integrity is not authenticity.** Anyone can rebuild `integrity.sha256` after editing a
> package; `tools/ipwa/test/package.test.mjs` does exactly that and the package still
> verifies. Authenticity in v0.1 comes only from **pinning** the digest out of band:
> `verify --expect <digest>`, `serve.mjs --expect`, or `IPWAExpectedDigest` in the iOS host's
> Info.plist. Signatures are future work (see SIGNING.md).

## 3. Manifest (`manifest.json`)

Strict JSON:

- UTF-8, no BOM, no lone surrogates;
- **duplicate keys are rejected** at any depth, including escaped forms such as
  `"a"` vs `"\u0061"`. This prevents parser-differential attacks.

The schema has `additionalProperties: false` everywhere. Top-level fields:

| field | meaning |
|---|---|
| `format` | `"ipwa"` |
| `formatVersion` | semver. The reader accepts `0.1.x` only (`IPWA_E_VERSION`) |
| `package` | `id` (reverse-DNS), `name`, `version`, `licenses[]` (component, SPDX) |
| `runtime` | `min` runtime version (`IPWA_E_VERSION` if newer than the reader); `bridge: "ipwa.bridge.v1"` |
| `web` | `root: "web/"`, `entry` (an `.html` under `web/`), `remoteContent: "deny"` (the only allowed value), `network.connect[]` / `network.img[]` origins used to build the CSP |
| `wasm[]` | id, path, sha256, size, `abi: "ip2pwa.run3.i64.v0"`, export, typed args (`i64`, `bool`, `enum` with values), returns, declared `status`, provenance path |
| `capabilities[]` | id from a closed list, version, `required`, `resolution[]` in preference order from `web, wasm, swift-adapted, swift-original, linked-native, fallback, unavailable` |
| `native` | `null` or `{kind, path, status, evidence}`. It describes source shipped for a host, never executable code |
| `provenance` | sources (IPA sha256/size/signed/role, upstream repos at commits), builder and translator identity, patches with hashes |
| `evidence` | path plus the labels used |
| `integrity` | `{algorithm: sha256, file: integrity.sha256, scope: "integrity-only-not-authenticity"}` |

**Semantic checks** go beyond the schema, all with `IPWA_E_MANIFEST_SEMANTIC` unless noted:

- every referenced path exists and lives under its directory;
- wasm sha256 (`IPWA_E_HASH_MISMATCH`) and size match;
- wasm ids are unique;
- enum args have values and no other arg type does;
- each provenance file matches its schema and module id;
- KAT arity matches the arguments;
- the IPA referenced by provenance is declared in `provenance.sources`;
- **`SEMANTICALLY_VERIFIED` requires known-answer tests and a reference**;
- capability ids are unique;
- a **required** capability cannot resolve only to `unavailable`;
- patch hashes match.

## 4. WebAssembly ABI `ip2pwa.run3.i64.v0`

The module must satisfy these rules:

- It has **no imports**. Instantiation uses an empty import object, so any import fails with
  `IPWA_E_WASM_INSTANTIATE`.
- It has exactly one export, `run`, of type `(i64, i64, i64) -> i64`. Unused arguments are
  0.
- Arguments are validated before the call:
  - `i64` must be an integer in [−2⁶³, 2⁶³−1], given as a decimal string, safe integer or
    BigInt;
  - `bool` must be true or false;
  - `enum` must be a declared name or its value.
  Anything else → `IPWA_E_INVALID_ARGS`.
- Results are decoded by the declared return type. A `bool` result other than 0/1 →
  `IPWA_E_PROTOCOL`.
- In the browser, calls run in a **dedicated Worker** with a deadline. On timeout the
  worker is terminated and respawned (`IPWA_E_TIMEOUT`), which was DEMONSTRATED with an
  infinite-loop module.

## 5. Status of a translated function

`DISCOVERED → TRANSLATABLE → LINKABLE → RUNNABLE → INVOCABLE → SEMANTICALLY_VERIFIED`, plus
`BLOCKED` and `FAILED`.

| status | meaning |
|---|---|
| DISCOVERED | the symbol exists in the Mach-O |
| TRANSLATABLE | every instruction of its call-closure decodes and has a lowering |
| LINKABLE | the closure needs no symbol outside the binary (no Swift runtime, no frameworks) |
| RUNNABLE | the translated module runs in the interpreter/wasm without trapping on the ABI |
| INVOCABLE | callable from JS with runtime inputs through the ABI above |
| SEMANTICALLY_VERIFIED | equal to an independent reference on its KAT set, **at load time, on the exact bytes** |
| BLOCKED | a known reason prevents the next step (recorded) |
| FAILED | executed and wrong (kept visible, never hidden) |

The **declared** status in the manifest is advisory. The runtime computes the **effective**
status by running the KATs on the bytes it loaded:

- if a KAT fails → `FAILED`;
- if no KAT exists → at most `INVOCABLE`.

By default, calls into a module whose effective status is not `SEMANTICALLY_VERIFIED` are
refused (`IPWA_E_NOT_VERIFIED`).

## 6. Capabilities and resolution

For each capability, in manifest order, the runtime tries the strategies in the listed
order:

- `swift-adapted`, `swift-original`, `linked-native`: the native host declared this
  capability, with this version and this `impl` kind, in its `hello` reply;
- `wasm`: a module providing it has effective status `SEMANTICALLY_VERIFIED`;
- `web`: a web probe succeeded (for example ISyMusic's `<audio>` element exists);
- `fallback`: a named degraded implementation exists (for example Media Session without
  real background audio);
- `unavailable`: explicitly accepted.

Each attempt records a reason, and the result is visible in the panel and in `IPWA.capabilities.list()`.

- An **unresolved required** capability stays unresolved (`null`). It is never faked.
- A **mocked bridge is not native access**. The browser host has no bridge at all.

## 7. Bridge `ipwa.bridge.v1`

Contract: `ipwa/contracts/bridge.v1.json`. The Swift host has a compiled-in copy of the method
allowlist (`BridgeContractV1`). A package **cannot extend** the host's allowlist, because the
JSON in the package is only used by the JS side. Drift between the two is caught by
`tools/ipwa/test/contract-drift.test.mjs`.

- **Deny by default.** Only listed `capability.method` pairs exist. There is no `eval`, no
  reflection, no generic native call, and no URL loading.
- **Origin.**
  - Main frame only.
  - Origin `ipwa://app` only.
  - Remote content gets no bridge, and navigation away from `ipwa://app` is cancelled.
- **Envelope.** `{v:1, id, cap, method, args}`. Limits:
  - at most 64 KiB per message;
  - at most 32 calls in flight;
  - default timeout 5 s, maximum 120 s.
- **Validation on both sides.**
  - JS validates arguments before sending.
  - Swift validates again with `Args.only(...)` plus typed accessors.
  - JS validates results against the contract schema. A "fake success" (`{}` or extra
    fields) → `IPWA_E_PROTOCOL`.
- **Typed errors.**
  - The allowed codes are `IPWA_E_INVALID_ARGS`, `CAPABILITY_UNAVAILABLE`,
    `PERMISSION_DENIED`, `METHOD_DENIED`, `TIMEOUT`, `CANCELLED`, `PROTOCOL`,
    `NATIVE_FAILURE`, `ORIGIN_DENIED` and `VERSION`.
  - Any other code from the host → `IPWA_E_PROTOCOL`.
- **Cancellation and timeouts.**
  - `AbortSignal` cancellation produces `IPWA_E_CANCELLED`. A timeout produces
    `IPWA_E_TIMEOUT` plus a `$bridge.cancel` message.
  - Swift runs each call in a `Task` with a deadline and cancels it on `$bridge.cancel`.
- **Permissions.** Declared per capability in `hello` (`granted` / `denied` / `prompt`).
  `denied` is enforced client-side and host-side.
- **Events.** Only events declared for a capability the host declared, and only payloads
  that match the event schema, reach listeners. Everything else is counted and dropped.

## 8. Web runtime

`web/ipwa-runtime/` is copied into the app by the builder, and `boot.js` is loaded by a
one-line patch.

- **Before exposing any module, the runtime:**
  1. fetches `manifest.json` and `integrity.sha256` from the package root;
  2. re-verifies the wasm hashes;
  3. compiles the modules;
  4. runs the KATs in the Worker.
- **Lifecycle hook.** Mode is stored in `localStorage` key `ipwa.lifecycle.mode`; the default
  is `advisory`.
  - In `advisory` mode, the translated ISyWebKit `shouldRelaunchOnForeground` decides and the
    decision is only logged.
  - In `act` mode, the runtime resumes the app's own `<audio>` element.
  - The app's playback logic is never replaced.
- **Audio facade.**
  - There is a **single owner** (`web` or `native`). Transferring to native pauses the web
    element, passes the position, and rolls back on failure.
  - A host reporting the wrong owner is rejected.

## 9. Hosts

| host | status |
|---|---|
| `tools/ipwa/serve.mjs` (browser) | DEMONSTRATED. Verifies the package (optionally pinned), serves it from memory with a CSP built from the manifest, and has no bridge |
| `native/ios` (WKWebView) | COMPILED; EXECUTED in the iOS Simulator (CI `ios-host`); not run on a device. Re-verifies the extracted package at launch, serves `ipwa://app/` from it, installs the bridge, and refuses to start on any error |

## 10. Error codes

All codes are defined in `ipwa/runtime/errors.js`. The Swift `IPWAErrorCode` raw values are a
subset, which is checked by a test.

## 11. Non-goals of v0.1

- Signatures and authenticity.
- Code loading from the network.
- Running arbitrary iOS binaries.
- Linking the Swift runtime into wasm.
- Translating UI frameworks (SwiftUI/UIKit).
- DRM-protected (FairPlay-encrypted, `cryptid != 0`) binaries. `ip2pwa inspect` classifies
  them as `ENCRYPTED_UNSUPPORTED` ("out of scope by design"), and this work does not attempt
  to decrypt them. The only IPA used here is unsigned and `cryptid 0`.
