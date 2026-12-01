# evidence/

Evidence produced while building this package. Labels:

| label | meaning |
|---|---|
| DEMONSTRATED | executed here, result recorded, reproducible with the commands in docs/ipwa |
| INFERRED | follows from demonstrated facts but was not executed end-to-end |
| NOT_DEMONSTRATED | code exists or a design exists, but nothing was executed |
| FAILED | executed and wrong (kept, never hidden) |

`build.json` records the inputs (IPA sha256, pinned commits), the toolchain, the
translation of each IPA function and the result of its known-answer tests (KAT),
run in Node on the exact bytes that went into `wasm/`.

What this package does NOT prove:

- that the native iOS host or the AVAudioEngine adapter work on a physical device: they
  were compiled and run in the iOS Simulator only (CI job `ios-host`); background audio,
  lock screen, interruptions, routes and signing were not exercised;
- that the translated functions equal the Swift originals on every input
  (KATs sample the input space; they include the edge cases that broke earlier
  translators, e.g. the `acc < 0` / csneg path);
- anything about signing or installation on a device.
