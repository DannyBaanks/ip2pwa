# IPWA iOS host (source only)

**Status: CODE_WRITTEN · NOT COMPILED · NOT RUN · NOT HARDWARE-VALIDATED.**
No Swift/Xcode toolchain was available when this was written (swift.org was unreachable
from the build sandbox, and xtool needs it). Treat every behaviour below as design intent
until it has been compiled and run on a device.

| file | role |
|---|---|
| `Sources/IPWACore/` | Foundation-only: path rules, `integrity.sha256` parser, EQ mapping (Q→octaves), bridge envelope + strict args, compiled-in contract allowlist. Intended to pass `swift test` on Linux. |
| `Sources/IPWAHostKit/IPWAPackage.swift` | re-verifies the extracted package at launch (CryptoKit SHA-256, no unlisted files, no symlinks, optional pinned digest). |
| `Sources/IPWAHostKit/IPWASchemeHandler.swift` | serves `ipwa://app/…` from the package only, with a CSP built from the manifest. |
| `Sources/IPWAHostKit/IPWABridge.swift` | `WKScriptMessageHandlerWithReply`: main-frame + `ipwa://app` origin only, allowlist, deadlines, cancellation, typed errors, events via `callAsyncJavaScript` arguments. |
| `Sources/IPWAHostKit/AudioEngineCapability.swift` | AVAudioEngine → AVAudioPlayerNode → AVAudioUnitEQ(10) → mixer; session `.playback`, interruptions, route changes, engine reconfiguration, lock screen (MPRemoteCommandCenter / MPNowPlayingInfoCenter); `audio.equalizer`, `audio.spectrum`. |
| `Sources/IPWAHostKit/SpectrumAnalyzer.swift` | vDSP real FFT on a mixer tap, log bins in [0,1]. |
| `Sources/IPWAHostKit/FilesImportCapability.swift` | document picker → sandbox copy → opaque `imp_…` token (Swift cannot read OPFS). |
| `Sources/IPWAHostKit/SessionAndLifecycle.swift` | `audio.session.background` (same policy as ISyWebKit's `AudioSessionController`), `lifecycle.foreground`. |
| `App/IPWAHostApp.swift` | SwiftUI entry point; refuses to start on any package error (never falls back to remote content). |

## What was checked without a compiler

- `tools/ipwa/test/contract-drift.test.mjs` checks that the compiled-in method allowlist,
  error codes, event names/payload keys, token pattern, limits and EQ ranges equal
  `ipwa/contracts/bridge.v1.json` and `ipwa/runtime/errors.js`. Mutating any of them makes
  the test fail; this was tried.
- `tools/ipwa/test/dsp.test.mjs` executes the same math as `EQMapping.swift` and
  `SpectrumAnalyzer.swift` in JS. It found two real bugs in this never-compiled code, both
  fixed:
  - the XCTest constant for Q 1.1 was 1.2690 octaves; the correct value is 1.27012;
  - the spectrum used a `1/N²` power scale that ignores the window's coherent gain. It now
    measures the window mean at init, so a full-scale sine reads 0 dBFS.
- `audio.spectrum.getSpectrum` now rejects non-integer `bins` (16.5 used to truncate to 16).

None of this replaces `swift build` / `swift test` / a device run.

## Building it (once a toolchain exists)

1. `node tools/ipwa/ipwa.mjs verify ISyMusic.ipwa --kat` and record the digest.
2. `node tools/ipwa/ipwa.mjs extract ISyMusic.ipwa App/Resources/ISyMusic.ipwa.d`
3. Create an iOS app target (Xcode, or xtool like ISyWebKit) that depends on `IPWAHostKit`,
   bundles `ISyMusic.ipwa.d/` as a folder reference, and declares in Info.plist:
   - `UIBackgroundModes = [audio]`
   - `IPWAExpectedDigest = <digest from step 1>` (optional pin)
   - no `NSAppTransportSecurity` exceptions.
4. Sign with **your own** Apple ID / team on your own machine (see `docs/ipwa/SIGNING.md`).

## Known open questions (must be answered on a device)

- Is `ipwa://` a secure context in WKWebView? If not, `crypto.subtle`, OPFS, Cache API and
  service workers are unavailable there. The JS runtime has a pure-JS SHA-256 fallback;
  ISyMusic falls back from OPFS to IndexedDB blobs; offline comes from the bundle, so the
  service worker is not needed in the host.
- Does AVAudioUnitEQ's `.parametric` match the RBJ peaking response used by Web Audio?
  `fixtures/dsp/` defines the measurement.
- Background queue advance: the queue lives in JS; if WebKit suspends the page in
  background, `nextTrack` from the lock screen cannot be served until a native queue exists.
