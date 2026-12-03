# IPWA Studio: design (Track G)

Status: **design only (NOT_DEMONSTRATED).** No Studio code exists.

## Purpose

Studio is a local tool that helps a user turn one IPA plus one web app into an `.ipwa` file.
It does this by:

- inventorying the IPA (`ip2pwa inspect/closures`);
- proposing functions worth translating;
- generating reference transcriptions and KATs;
- building, verifying and serving the package.

An LLM agent can assist with the proposal and transcription steps. **Every claim the agent
makes must be checked by the same executable gates used here**, which are:

- KAT against an independent reference;
- `verify --kat`;
- the browser E2E.

## Principles

1. **Local-first or self-hosted.** Studio runs on the user's machine, or on a server the user
   controls. ip2pwa operates no backend.
2. **BYOK.** Model API keys are supplied by the user and stored only in the OS keychain or a
   local file with 0600 permissions. They go directly from the user's machine to the model
   provider the user chose, never through ip2pwa infrastructure. Local models (Ollama,
   llama.cpp, NIM on the user's own GPU) are first-class.
3. **Telemetry off by default.** Nothing is sent anywhere unless the user enables it, with a
   visible description of what is sent.
4. **IPA content is untrusted data.** Strings, symbol names, plists and resources from an IPA
   are attacker-controlled. They are never placed in an agent's instruction channel. They are
   passed as quoted data with provenance, and an agent instruction found inside an IPA is
   treated as a finding, not followed.
5. **No credential collection.** Studio never asks for Apple IDs, passwords or signing keys.
   Signing happens in the user's own Xcode or `xtool` (see SIGNING.md).

## Agentic security model

| risk | control |
|---|---|
| prompt injection via IPA strings or web assets | data/instruction separation; tool calls gated by an allowlist; IPA-derived text is tagged and never executed |
| agent "verifies" its own wrong translation | the reference must be independent (a different language or author than the translation), and the KAT must include adversarial vectors (sign paths, overflow, `acc<0`). The legacy ISyMusic wasm case is the standing regression |
| agent inflates status | effective status is computed by the runtime from KATs on load; declared status is advisory and a mismatch is shown |
| agent widens permissions | capabilities come from a closed list and the bridge contract is compiled into the host; the agent can only propose diffs, which a human reviews |
| exfiltration of the IPA or keys | the network is limited to the model endpoint the user configured; there is no other egress by default |
| destructive actions on upstream repos | Studio works on copies plus patches; it never pushes to the upstream app repos |

## Workflow sketch

1. **Import.**
   - Hash the IPA.
   - Refuse encrypted binaries (`cryptid != 0`).
   - Show `inspect`.
2. **Inventory.** Show `closures`, with counts per status (see CAPABILITY-MATRIX.md §1).
3. **Select.** The user picks candidate functions (LINKABLE, small, with known semantics).
4. **Translate.** Run `ip2pwa translate --sym`, then measure RUNNABLE in the interpreter.
5. **Reference.** The user, or an assisted agent, writes a transcription from source or
   documentation. Studio cross-checks it against a second transcription on random vectors.
6. **KAT.** Generate the KAT, including edge vectors, and run it on the wasm bytes.
7. **Package.** Wire the web app with a reviewed patch, build, `verify --kat`, run the E2E,
   and pin the digest.
8. **Host.** Optionally, generate host project files and leave signing to the user.
