# IPWA (Phase V): index

| document | contents |
|---|---|
| [SPEC-v0.1.md](SPEC-v0.1.md) | container, integrity, manifest, wasm ABI, status ladder, capabilities, bridge, runtime, hosts |
| [manifest.schema.json](manifest.schema.json), [provenance.schema.json](provenance.schema.json) | generated JSON Schemas (`tools/ipwa/gen-schema.mjs`) |
| [CAPABILITY-MATRIX.md](CAPABILITY-MATRIX.md) | IPA inventory by status, ISyMusic subsystems, resolution table, DSP audit (Track D), visualizer |
| [GATES.md](GATES.md) | gates IPWA-01..17, Track H negatives, bugs found, limitations |
| [SECURITY.md](SECURITY.md) | threat model, controls with evidence, residual risks |
| [SIGNING.md](SIGNING.md) | signing/installation feasibility, under user control |
| [STUDIO.md](STUDIO.md) | Studio design: BYOK, local-first, agentic security |
| [REPRODUCE.md](REPRODUCE.md) | every command, pinned inputs, expected hashes |
| [evidence/](evidence/) | recorded outputs: unit tests (TAP), Chromium E2E (txt/json), inspect, verify --kat, package hashes |

Code:

| path | role |
|---|---|
| `ipwa/runtime/` | web runtime, shared by the packer (Node) and the browser |
| `ipwa/contracts/bridge.v1.json` | bridge contract |
| `ipwa/isymusic/` | ISyMusic builder, patch, evidence README |
| `tools/ipwa/` | CLI (`ipwa.mjs`), zip/package libs, `serve.mjs`, E2E, tests, Python reference |
| `native/ios/` | Swift host + audio adapter (compiled; run in the iOS Simulator by CI, not on a device; see its README) |
| `fixtures/dsp/` | EQ and spectrum reference model, deterministic WAV fixtures |
