# Capability matrix, IPA inventory and ISyMusic audio audit (Tracks B and D)

Every row uses the evidence labels from AGENTS.md:

- **DEMONSTRATED**: executed here, reproducible.
- **INFERRED**: follows from demonstrated facts.
- **NOT_DEMONSTRATED**: code or design only.
- **FAILED**: executed and wrong.

"Chromium" below means headless Chromium 158 on Linux (`tools/ipwa/e2e/browser.mjs`). It is
**not** WebKit on iOS.

## 1. IPA inventory: `ISyWebKit-0.1.0-unsigned.ipa`

Facts about the IPA:

- sha256 `21d1d8a9…6b31`, 241 054 B;
- built from ISyWebKit `9c3bfa8` by `scripts/build-ipa.sh`;
- arm64, iOS 16.0+, unsigned, `cryptid 0`.

Counts from `ip2pwa closures` and `ip2pwa inspect`, translator = this branch merged with the rewritten master `8c4c5b5`. Before that merge (translator `778dfc2`) the counts were 1 011 / 728 / 75 / 36 / 2 428:

| status | count | meaning, here | label |
|---|---:|---|---|
| DISCOVERED | 3 475 function symbols (6 361 Swift symbols incl. metadata; 679 imports; 21 ObjC classes) | present in the Mach-O | DEMONSTRATED |
| TRANSLATABLE | 1 376 closures | every instruction of the call-closure decodes and lowers | DEMONSTRATED |
| (undecodable) | 2 052 | closure hits an instruction the translator rejects. **Unsupported instructions are errors, never skipped** | DEMONSTRATED |
| LINKABLE | 736 | closure needs no symbol outside the binary | DEMONSTRATED |
| BLOCKED (link) | 47 need external symbols (closures touching SwiftUI 130, Foundation 40, Combine 39) + 200 need `swift_getTypeByMangledNameInContext` | would need the Swift runtime or Apple frameworks in wasm | DEMONSTRATED |
| RUNNABLE | 736 *candidates*. Only the 4 functions below were actually run | "runs without trapping" was checked only for those 4 | DEMONSTRATED for 4, INFERRED for the rest |
| INVOCABLE | 3 (in the package) | callable from JS with runtime inputs | DEMONSTRATED (Node, Chromium) |
| SEMANTICALLY_VERIFIED | 3 | KAT vs independent references (JS and Python transcriptions of the Swift source), at load time | DEMONSTRATED |
| BLOCKED (semantic) | `BackgroundAudioPolicy.init(rawValue:)` | needs `swift_getTypeByMangledNameInContext` | DEMONSTRATED |

Translated functions in `ISyMusic.ipwa`:

| module | IPA symbol | why it matters | KAT | status |
|---|---|---|---|---|
| `isywebkit.should_relaunch_on_foreground` | `ISyWebKitCore.shouldRelaunchOnForeground(policy:wasPlayingWhenLeaving:)` @ `0x1000288b4`, 4 insns, plain Swift ABI | **real product logic**: ISyWebKit's background-audio relaunch policy, used by the IPWA lifecycle hook inside ISyMusic | 4/4 (exhaustive domain) | SEMANTICALLY_VERIFIED |
| `isywebkit.ip2pwa_probe` | `ip2pwa_probe` @ `0x100037d60`, 40 insns incl. `csneg` | probe, includes the 6 `acc<0` vectors that exposed bug N6 | 15/15 | SEMANTICALLY_VERIFIED |
| `isywebkit.ip2pwa_fold` | `ip2pwa_fold` @ `0x100037e04` | FNV-1a loop, xor, wrapping multiply | 8/8 | SEMANTICALLY_VERIFIED |
| `isymusic.legacy_ip2pwa_probe` | ISyMusic's shipped `web/ipa/program.wasm` (built by translator `1ba3dc5`) | **negative control**: wrong on every cneg vector (`(0,1,-3)` → 78625, should be 860740) | 9/15 | **FAILED** (kept, refused by `call()`) |

The "genuinely useful function" asked for is `shouldRelaunchOnForeground`. It is small, but it
is real product behaviour of ISyWebKit, and it decides something ISyMusic does:

- whether to resume playback when the app returns to the foreground.

Larger useful logic is **blocked**, for these reasons:

- `AudioSessionPlan`'s other paths, metadata parsing and `TrackMetadata` value witnesses need
  Swift runtime metadata, retain/release, `Hasher` or `String` internals (see the BLOCKED
  rows above);
- the UI is SwiftUI/WebKit and is not translatable by design.

## 2. ISyMusic subsystems (`f374256`, v2.0.0, MIT)

| subsystem | where | resolution in the IPWA package | label |
|---|---|---|---|
| UI, library, queue, search | `web/app.js`, `queue-ops.js` | web (unchanged) | DEMONSTRATED (boots in Chromium inside the package) |
| playback | single `<audio id=audio>` in `app.js`/`playback.js` | `audio.playback`: swift-adapted > web → **web** in browser | DEMONSTRATED (web) / NOT_DEMONSTRATED (native) |
| import & storage | `importer.js`, IndexedDB + OPFS, SHA-256 track ids | `files.import`: swift-adapted > web → **web** | DEMONSTRATED (web) / NOT_DEMONSTRATED (native) |
| equalizer (10 bands) | `app.js` 1005-1040, `dsp-route.js`, gated by `FEATURES.dsp=false` | `audio.equalizer`: swift-adapted > web > unavailable → **unavailable** in browser (upstream disabled it) | DEMONSTRATED (resolution) / NOT_DEMONSTRATED (native EQ) |
| visualizer | `orb.js`, AnalyserNode fft 2048 | `audio.spectrum`: swift-adapted > web > unavailable → **unavailable** | DEMONSTRATED (resolution) |
| background audio | Media Session in `playback.js` | `audio.session.background`: swift-original > fallback > unavailable → **fallback** | DEMONSTRATED (resolution only) |
| foreground relaunch | none upstream | `lifecycle.foreground`: wasm > web → **wasm** (IPA function) | DEMONSTRATED (advisory and act modes in Chromium) |
| offline | `sw.js` with BUILD/INTEGRITY blocks | patched to precache `ipwa-runtime/*` | DEMONSTRATED (Chromium, network cut) |
| metadata (MusicBrainz, Cover Art Archive) | `meta.js`, `enrich.js` | web; CSP allows those origins | INFERRED (not exercised: no network in E2E) |
| Discovery (BYOK LLM relay) | `discovery.js`, user-entered `https://…/nim` relay + key | web; needs `connect-src https:` because the relay host is user-chosen | INFERRED; see SECURITY.md (residual risk) |

**ISyMusic changes.** A 26-line patch (`ipwa/isymusic/patches/0001-ipwa-boot.patch`) adds:

- one `<script type=module>` line to load `boot.js`;
- the `ipwa-runtime/*` entries to the service-worker precache list.

The upstream repo is untouched.

## 3. Resolution table

"iOS Simulator" below means CI job `ios-host` (Xcode 26.6, iPhone 17 simulator, iOS 26.5),
running the real host app with `App/SelfTest.swift`. It is not a physical device.

| capability | browser host (`serve.mjs`) | iOS host, simulator | iOS host, device | fallback if missing |
|---|---|---|---|---|
| audio.playback (required) | web `<audio>` · DEMONSTRATED | swift-adapted `AudioEngineCapability`: resolves; load/play/pause/seek/stop, malformed → error · DEMONSTRATED | NOT_DEMONSTRATED | none needed |
| audio.equalizer | unavailable · DEMONSTRATED | swift-adapted `AVAudioUnitEQ` (10 bands, Q 1.1 → 1.2701 oct): resolves; offline response = ISyMusic Web Audio chain ±0.32 dB, 7/7 presets · DEMONSTRATED | NOT_DEMONSTRATED | flat |
| audio.spectrum | unavailable · DEMONSTRATED | swift-adapted vDSP tap: 1 kHz tone peaks in its bin while playing · DEMONSTRATED | NOT_DEMONSTRATED | orb idles |
| audio.session.background | fallback (Media Session) · DEMONSTRATED | swift-original (ISyWebKit policy, `UIBackgroundModes=audio`): resolves, `getSession` answers · DEMONSTRATED (call only) | background playback NOT_DEMONSTRATED | music stops in background, as on Safari |
| files.import (required) | web (ISyMusic importer) · DEMONSTRATED | swift-adapted: resolves; host import → `imp_` token + SHA-256, `release` · DEMONSTRATED; picker UI NOT_DEMONSTRATED (needs a human) | NOT_DEMONSTRATED | none needed |
| lifecycle.foreground | wasm (IPA function) · DEMONSTRATED | wasm (preferred, verified IPA function); native `getPhase` answers · DEMONSTRATED | NOT_DEMONSTRATED | web visibility |

## 4. Track D: why ISyMusic's DSP was disabled, and the native adapter

### Audit, from the sources

- `web/features.js`:

  > "Retirado el 2026-11-30: en iPhone, al salir y volver a la app el audio se trababa/repetía."

  This came in commit `1d8c8ae` ("Retire equalizer and visualizer from the PWA for now").
- `web/dsp-route.js` explains the root cause:
  - WebKit **suspends the AudioContext** when the app leaves the foreground or the screen
    locks;
  - a media element captured by `createMediaElementSource` cannot return to direct output.
- The upstream workaround was a muted main `<audio>` plus a synchronized "shadow" `<audio>`
  routed through the EQ. That gave two decoders, drift and re-sync glitches on return to the
  foreground, which matches the symptom.
- **Conclusion: INFERRED from the source.** A reliable EQ on iOS needs audio processed
  **outside WebKit**. That is the reason for a native owner. It cannot be fixed in JS.

### Adapter design (`native/ios/Sources/IPWAHostKit/AudioEngineCapability.swift`, compiled; executed in the iOS Simulator)

- **Graph:** `AVAudioEngine` with `AVAudioPlayerNode → AVAudioUnitEQ(10) → mainMixer`, all
  in the loaded file's processing format. AVAudioUnitEQ cannot convert formats. The first
  simulator run showed that reconnecting only `player → EQ` made `engine.start()` fail with
  -10868, and the fix was verified in the next run. `installTap` on the mixer feeds the
  spectrum. It is installed only once the mixer has a real output format.
- **Session:**
  - `.playback`;
  - interruptions (began / ended + shouldResume);
  - route changes (pause on `oldDeviceUnavailable`, like Apple Music);
  - `AVAudioEngineConfigurationChange` → restart and reschedule at the saved position;
  - `MPRemoteCommandCenter` + `MPNowPlayingInfoCenter`.
- **Single owner.** Transferring to native:
  1. the web element is paused;
  2. the native side loads `imp_` token at `startAt`;
  3. on failure, rollback to web.
  The JS side of this protocol is DEMONSTRATED against a test double. The native side's
  calls are DEMONSTRATED in the iOS Simulator. The page-driven handover from ISyMusic's
  `<audio>` to the native owner during real use is NOT_DEMONSTRATED.
- **Files:**
  - Swift cannot read ISyMusic's OPFS/IndexedDB;
  - audio reaches the native engine only through an explicit user pick
    (`UIDocumentPicker`, `asCopy`), copied into the app sandbox, with an opaque token and a
    SHA-256 of the file.
- **Contract:**
  - `audio.load/play/pause/seek/stop/getState/setVolume`;
  - `audio.setEqualizer/enableEqualizer`;
  - `audio.getSpectrum`.
  Every argument is range-checked on both sides (`contract-drift.test.mjs`).

### DSP validation

`fixtures/dsp/`, run by `tools/ipwa/test/dsp.test.mjs`:

| check | result | label |
|---|---|---|
| Q ↔ octaves mapping round-trips; Q 1.1 = 1.27012 oct. The **Swift test constant was wrong (1.2690)** and was corrected because of this check | pass | DEMONSTRATED (JS) |
| ISyMusic Web Audio EQ model (W3C biquad formulas): analytic response = time-domain processing of synthetic sines, ±0.05 dB, 3 presets × 5 frequencies | pass | DEMONSTRATED |
| overlapping Q=1.1 bands: effective gain ≠ slider value (e.g. Vocal @1 kHz: slider +4, curve +6.0 dB) | documented | DEMONSTRATED |
| analog vs pre-warped bandwidth: same up to ~1 kHz; at 16 kHz the equivalent Q differs > 2× (1.1 vs 0.39) | documented | DEMONSTRATED (math); AVAudioUnitEQ's exact convention is still undocumented, but see the measured response below |
| **AVAudioUnitEQ measured** (iOS Simulator, AVAudioEngine offline manual rendering, 48 kHz): configured by `EqualizerCapability.apply`, gain at each band centre vs this model, all 7 presets | 7/7 within ±1 dB; worst Δ +0.33 dB (Rock @ 4 kHz); Δ grows with frequency up to 4 kHz; flat = 8·10⁻⁵ dB | DEMONSTRATED (simulator AudioToolbox) · device NOT_DEMONSTRATED |
| spectrum reference: full-scale bin-centred sine = 0 dBFS, independent of the Hann variant; silence = 0 in all bins; 1 kHz lands in its log bin | pass | DEMONSTRATED (JS model). The Swift scaling was **fixed** (the old 1/N² scaling would not read 0 dBFS) |
| expected per-preset curve at 48 kHz, tolerance ±1 dB, plus WAV fixtures (band steps, tones, silence, 3 malformed files) with pinned SHA-256 | generated | DEMONSTRATED (generation); simulator measurement above; device measurement NOT_DEMONSTRATED |

## 5. Track E: visualizer

`orb.js` stays a consumer:

- in the web path it attaches to an `AnalyserNode` only when DSP is on (it is off upstream);
- in the native design it would be fed by `audio.getSpectrum` (bins in [0,1]) and never
  touches playback.

Nothing is wired to `orb.js` in this package. **NOT_DEMONSTRATED.**
