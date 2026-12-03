// Independent JS transcriptions of the ISyWebKit Swift sources (BigInt, Int64 wrapping).
// They are the *reference* the translated wasm is checked against; they are NOT a
// replacement for it (the runtime never substitutes a reference result for a wasm one).
//
// Sources (ISyWebKit @ 9c3bfa8fbd1dae5eef0e92b4dfb52fdfb273d4d5):
//   Core/ip2pwa_probe.swift            ip2pwa_probe, ip2pwa_fold
//   Browser/AudioSessionPlan.swift     shouldRelaunchOnForeground, BackgroundAudioPolicy
// A second, separately written transcription lives in tools/ipwa/ref/isywebkit_core_ref.py,
// and corpus/001_pure_arithmetic/ref_main.c is the native C twin of the probe.
const M = (1n << 64n) - 1n;
const s64 = (x) => BigInt.asIntN(64, x);
const u64 = (x) => BigInt.asUintN(64, x);

export function probe(a, b, c) {
  let acc = s64(a * 3n + b);
  for (let i = 0n; i < 4n; i++) {
    acc = s64((acc << 2n) ^ (acc >> 3n)); // >> on BigInt is arithmetic, like Int64
    acc = s64(acc + c * (i + 1n));
  }
  if (acc < 0n) acc = s64(0n - acc);
  let u = u64(acc);
  u = u64((u >> 7n) | (u << 57n));
  u = u > 0x123456789n ? u ^ 0xdeadbeefn : u64(u + 0x1000n);
  return s64(u % 1000003n);
}

export function fold(a, b) {
  let h = 0xcbf29ce484222325n;
  let x = u64(a + b);
  for (let i = 0; i < 8; i++) {
    h = u64((h ^ (x & 0xffn)) * 0x100000001b3n);
    x >>= 8n;
  }
  return s64(h & 0x7fffffffffffffffn);
}

/** BackgroundAudioPolicy raw tags as laid out by Swift for a payload-less enum: declaration order. */
export const BACKGROUND_AUDIO_POLICY = Object.freeze({ relaunchIfPlaying: 0, off: 1 });

/** shouldRelaunchOnForeground(policy:wasPlayingWhenLeaving:) -> Bool, returned as 0n/1n. */
export function shouldRelaunchOnForeground(policyTag, wasPlaying) {
  if (policyTag !== 0n && policyTag !== 1n) throw new RangeError('policy tag outside the enum');
  if (wasPlaying !== 0n && wasPlaying !== 1n) throw new RangeError('Bool outside {0,1}');
  return policyTag === 0n ? wasPlaying : 0n;
}

export const REFERENCES = Object.freeze({
  'isywebkit.ip2pwa_probe': probe,
  'isywebkit.ip2pwa_fold': fold,
  'isywebkit.should_relaunch_on_foreground': shouldRelaunchOnForeground,
  'isymusic.legacy_ip2pwa_probe': probe,
});

void M;
