# Signing and installation feasibility (Track F)

Status: **design + analysis. Nothing was signed or installed in this work.** There is no
Apple toolchain, no device and no Apple account in the build sandbox.

## What has to be signed

An `.ipwa` file is **not installable on iOS**. Installing it on a device means:

1. building the native host (`native/ios`) as an iOS app;
2. bundling the *extracted*, verified package as a resource;
3. code-signing that app with a certificate and provisioning profile that the device trusts.

The `.ipwa` itself carries a SHA-256 manifest for **integrity**, not a signature.

## Options, under the user's control

| route | who holds the key | constraints | fit |
|---|---|---|---|
| Xcode + free Apple ID ("Personal Team") on the user's Mac | the user, in their keychain | 7-day profiles, 3 apps per device, re-sign weekly; background audio allowed | good for personal use |
| Xcode + paid Apple Developer account | the user | 1-year profiles; Ad Hoc for registered devices; TestFlight/App Store need review | good for distribution |
| `xtool` on Linux/Windows (as ISyWebKit already does) with the user's own Apple ID | the user, locally | same account limits as above; the user logs in on their own machine | good; matches the existing ISyWebKit flow |
| AltStore / SideStore style re-signing on the user's own machine | the user | same 7-day free-account limits; refresh needed | acceptable if run by the user |
| EU alternative marketplaces (DMA) | marketplace + developer | notarization by Apple is still required | out of scope for v0.1 |

## Hard rules (from the project constraints)

The IPWA tooling will never:

- **store Apple credentials on a server**, or ask for them in a remote form;
- **centralize or extract private keys**. Keys stay in the user's keychain or local `xtool`
  store;
- **bypass, strip or forge signatures**, remove entitlements checks, or touch FairPlay/DRM;
- **promise a browser-only install of native capabilities**. A PWA installed from Safari gets
  web capabilities only; native audio needs a signed host app;
- treat the SHA-256 integrity file as a signature.

## Recommended flow

1. Build the package:

   ```
   node ipwa/isymusic/build.mjs
   ```

2. Pin the digest:

   ```
   node tools/ipwa/ipwa.mjs verify .local/out/ISyMusic.ipwa --kat --expect <digest>
   ```

3. Extract it:

   ```
   node tools/ipwa/ipwa.mjs extract .local/out/ISyMusic.ipwa native/ios/App/Resources/ISyMusic.ipwa.d
   ```

4. Put the digest in the host's Info.plist as `IPWAExpectedDigest`. At launch the host
   re-hashes every file and refuses to start on any mismatch.
5. On **the user's own machine**, build and sign with Xcode or `xtool` using their Apple ID or
   team, then install over USB or Wi-Fi pairing.

## Future work: authenticity

Detached signatures over the package digest are a candidate, for example with Sigstore/cosign
or minisign. The signature would be verified by the host *in addition to* Apple code signing.
This is not implemented in v0.1, and until it exists the only authenticity anchor is the
pinned digest.
