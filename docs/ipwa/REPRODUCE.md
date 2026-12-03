# Reproducing the IPWA results

All commands run from the repository root. Pinned versions:

- Zig 0.16.0;
- Node ≥ 22 for tests; **Node 24.22.2** to reproduce the documented package byte for byte
  (`evidence/build.json` records the Node version, so it is part of the digest);
- Python 3 (reference cross-check only);
- git.

## 1. Unit tests (no inputs needed)

```sh
node --test tools/ipwa/test/*.test.mjs
```

This runs 95 tests; the 5 tests of `isymusic-package.test.mjs` skip without a package:

- `zip.test.mjs`: hostile containers;
- `package.test.mjs`: build/verify/extract, tampering, version, schema, CLI exit codes;
- `bridge.test.mjs`: bridge policy against a test double, capability resolution, audio
  facade;
- `runtime-core.test.mjs`: strict JSON, args, KAT gate, SHA-256 fallback, JS vs Python
  references;
- `dsp.test.mjs`: EQ and spectrum reference model, fixtures;
- `contract-drift.test.mjs`: Swift vs contract vs JS.

## 2. Inputs (pinned; the builder verifies them)

```sh
mkdir -p .local/ipa .local/src
# IPA produced by ISyWebKit's scripts/build-ipa.sh (sha256 21d1d8a9…6b31, 241 054 B)
curl -fsSL -o .local/ipa/ISyWebKit-0.1.0-unsigned.ipa \
  https://raw.githubusercontent.com/DannyBaanks/ISyWebKit/main/IPA/ISyWebKit-0.1.0-unsigned.ipa
# or: gh api -H "Accept: application/vnd.github.raw" \
#   repos/DannyBaanks/ISyWebKit/contents/IPA/ISyWebKit-0.1.0-unsigned.ipa > .local/ipa/ISyWebKit-0.1.0-unsigned.ipa
git clone https://github.com/DannyBaanks/ISyMusic .local/src/ISyMusic   # builder uses commit f374256
```

The IPA is never committed to this repository. `.local/` is ignored.

## 3. Build the package (twice) and compare

```sh
zig build
node ipwa/isymusic/build.mjs                                   # → .local/out/ISyMusic.ipwa
node ipwa/isymusic/build.mjs --out /tmp/b.ipwa --work /tmp/w2
cmp .local/out/ISyMusic.ipwa /tmp/b.ipwa && echo byte-identical
```

The package digest depends on these inputs and nothing else:

- the pinned ISyMusic commit and the patch;
- the runtime files;
- the IPA;
- the translator sources (last commit touching `src/` or `build.zig`, plus a dirty flag);
- the git-tracked `native/ios` files, minus `native/ios/ci/` (untracked files are never packaged);
- the builder.

At the time of writing the results were:

| | value |
|---|---|
| package digest (sha256 of `integrity.sha256`) | `8ebdc031bfec788b46dabb94defd0c4b56f4177489eb2b5dd2733009482a65ee` |
| file sha256 | `2b4fd92b60c467cf68538bdb6b595f79f1410bd9a8a8b5c5869ec83eca4a003e` |
| entries / bytes | 103 entries, 2 048 394 B (7.3 MB uncompressed) |
| translator commit recorded | `17ccce9` (merge of this branch with the rewritten master `8c4c5b5`; zig 0.16.0; node 24.22.2) |
| host source | `native/ios` at `465d008` (the package changes whenever tracked host files change) |

If you change any input, the digest changes. That is expected; compare two builds of *your*
tree with `cmp`. With the same tree and toolchain, the file is byte-identical across machines:
CI (ubuntu-latest, x86_64) asserts that its build equals the file sha256 above, which was
built in a different sandbox.

## 4. Inspect, verify, differential test

```sh
node tools/ipwa/ipwa.mjs inspect .local/out/ISyMusic.ipwa
node tools/ipwa/ipwa.mjs verify  .local/out/ISyMusic.ipwa --kat --expect <digest>
IPWA_PKG=.local/out/ISyMusic.ipwa node --test tools/ipwa/test/isymusic-package.test.mjs
```

Expected output:

- three modules `SEMANTICALLY_VERIFIED` (4/4, 15/15, 8/8);
- the legacy ISyMusic wasm `FAILED` 9/15, declared FAILED, so `verify` exits 0;
- packaged wasm equal to the reference on 20 000 random vectors per function.

## 5. Serve (browser host) and run the E2E

```sh
node tools/ipwa/serve.mjs .local/out/ISyMusic.ipwa --host 0.0.0.0 --port 8080 --expect <digest>
#   app:   http://localhost:8080/            (ISyMusic, with the IPWA runtime)
#   panel: http://localhost:8080/web/ipwa-runtime/panel.html
```

For the E2E, use real Chromium, either way:

```sh
# (a) Playwright's own Chromium (what CI does)
mkdir -p /tmp/pw && (cd /tmp/pw && npm init -y && npm i playwright-core@1.57.0 && npx playwright-core install --with-deps chromium)
node tools/ipwa/e2e/browser.mjs --url http://127.0.0.1:8080 --modules /tmp/pw/node_modules --chromium playwright

# (b) what this sandbox used: @sparticuz/chromium (no system packages needed)
mkdir -p .local/chr && (cd .local/chr && npm i @sparticuz/chromium@158.0.0 playwright-core@1.57.0)
node -e "const z=require('zlib'),f=require('fs');f.writeFileSync('.local/chr/al.tar',z.brotliDecompressSync(f.readFileSync('.local/chr/node_modules/@sparticuz/chromium/bin/al2023.tar.br')))"
mkdir -p .local/chr/al && tar -xf .local/chr/al.tar -C .local/chr/al   # libnss3, libnspr4, …
LD_LIBRARY_PATH=$PWD/.local/chr/al/lib node tools/ipwa/e2e/browser.mjs --url http://127.0.0.1:8080
```

Expected result: `36/36 browser checks passed`. Recorded output is in
`docs/ipwa/evidence/e2e-chromium.{txt,json}`.

## 6. DSP fixtures

```sh
node fixtures/dsp/gen-fixtures.mjs --out .local/dsp | diff - fixtures/dsp/fixtures.sha256
```

## 7. CI

The `ipwa` job in `.github/workflows/ci.yml` runs steps 1–5 on ubuntu-latest:

- unit tests;
- build twice plus `cmp`;
- inspect and verify;
- the differential test;
- the Chromium E2E.

It uploads the package and `e2e.json` as an artifact, and writes the E2E summary as a
check-run annotation. It checks out the real head commit with full history, because the package
records the last commit that touched the translator. It also asserts that the CI package
equals `docs/ipwa/evidence/ISyMusic.ipwa.sha256`. On a mismatch it reports the content digest
and the differing entries (against `docs/ipwa/evidence/integrity.sha256`).

On the current `ubuntu-latest` image (Ubuntu 26.04), Playwright 1.57 refuses to install its
Chromium ("does not support chromium on ubuntu26.04-x64"). The job then falls back to the
runner's preinstalled Google Chrome and says so in an annotation. 
The `ios-host` job (macos-latest, Xcode) uses the package from the `ipwa` job and runs these
steps:

- `swift test` on macOS, and `xcodebuild test` of the Swift package in the iOS Simulator;
- `IPWAHostKit` and the app built for `generic/platform=iOS` (unsigned);
- the app generated with XcodeGen (`native/ios/App/project.yml`) with the verified package
  bundled and pinned (`IPWA_EXPECTED_DIGEST`);
- the Debug app run in the simulator with `-IPWASelfTest`
  (`native/ios/ci/simulator-selftest.sh`);
- the EQ measurement compared with `fixtures/dsp` (`native/ios/ci/compare-eq.mjs`).

Every result is a check-run annotation. Read them with
`gh api repos/<owner>/ip2pwa/check-runs/<job id>/annotations`. See `native/ios/README.md`
for what this does and does not demonstrate.
