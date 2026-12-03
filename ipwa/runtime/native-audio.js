// Native DSP controller for the IPWA host: the AVAudioEngine/AVAudioUnitEQ path.
//
// Contract with the page (installed by boot.js as window.IPWA_NATIVE_AUDIO):
//   available()        → the host declared audio.equalizer/audio.spectrum as swift-*;
//   eqAvailable(), spectrumAvailable();
//   owning()           → the native engine owns playback right now (single-owner invariant
//                        is enforced by the facade in audio.js, not here);
//   enableEq(bool), setEq(gains10, preampDb)  → audio.equalizer.*;
//   pickAndLoad()      → files.import.pick → audio.playback.load (the only way the native
//                        engine can get bytes: Swift cannot read the page's OPFS);
//   play(), pause(), stop(), seek(s), status();
//   startSpectrum(), stopSpectrum(), read() → audio.spectrum.getSpectrum, cached.
//
// Two rules this module exists to keep:
//   1. No Web Audio. Nothing here creates or touches an AudioContext: the page's <audio>
//      element is the web owner and the engine is the native owner, never both.
//   2. No invented capability. If the host did not declare it, every call throws
//      CAPABILITY_UNAVAILABLE and the UI stays hidden.
import { IpwaError, IPWA_ERRORS as E } from './errors.js';

const NATIVE = new Set(['swift-adapted', 'swift-original', 'linked-native']);

// ISyMusic's 10 bands and Q, mirrored from IPWACore/EQMapping.swift. The bandwidth for a
// peaking band is the RBJ cookbook relation; the Swift side computes the same number.
export const BANDS_HZ = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
export const ISYMUSIC_Q = 1.1;
export function bandwidthOctaves(q = ISYMUSIC_Q) { return (2 / Math.LN2) * Math.asinh(1 / (2 * q)); }

/** gains (10, dB) + preamp → the contract's EQBandSpec list (same mapping as EQMapping.swift). */
export function toBands(gains, q = ISYMUSIC_Q) {
  if (!Array.isArray(gains) || gains.length !== BANDS_HZ.length) throw new IpwaError(E.INVALID_ARGS, `expected ${BANDS_HZ.length} gains`);
  const bw = bandwidthOctaves(q);
  return BANDS_HZ.map((f, i) => ({
    type: i === 0 ? 'lowShelf' : (i === BANDS_HZ.length - 1 ? 'highShelf' : 'parametric'),
    frequency: f,
    gainDb: Math.max(-12, Math.min(12, Number(gains[i]) || 0)),
    bandwidthOct: bw,
  }));
}

/**
 * Log-spaced bins → the orb's three bands.
 * SpectrumAnalyzer.snapshot() maps bin b to [20·r^b, 20·r^(b+1)) Hz with r = (min(20k, nyq)/20)^(1/n)
 * and normalises each bin to 0…1 over -90…0 dBFS, so this is a plain RMS over the bins that
 * fall inside each band. No assumptions about linear FFT bins.
 */
export function bandsFromSpectrum(snapshot, ranges = { bass: [30, 160], mid: [160, 2000], high: [2000, 8000] }) {
  const bins = snapshot && snapshot.bins;
  if (!Array.isArray(bins) || !bins.length) return { bass: 0, mid: 0, high: 0 };
  const sr = Number(snapshot.sampleRate) || 44100;
  const fMin = 20, fMax = Math.min(20000, sr / 2);
  const span = Math.log(fMax / fMin);
  const idx = (f) => (span > 0 ? Math.max(0, Math.min(bins.length - 1, Math.floor(bins.length * Math.log(f / fMin) / span))) : 0);
  const rms = (a, z) => { let s = 0, n = 0; for (let i = a; i <= z; i++) { const v = bins[i] || 0; s += v * v; n++; } return n ? Math.sqrt(s / n) : 0; };
  const out = {};
  for (const [k, [lo, hi]] of Object.entries(ranges)) out[k] = rms(idx(lo), idx(hi));
  return out;
}

export function createNativeAudio({ bridge, audio, resolved, now = () => Date.now() }) {
  const cap = (id) => {
    if (Array.isArray(resolved)) return resolved.find((r) => r.id === id) || null;
    if (resolved && typeof resolved.get === 'function') return resolved.get(id) || null;
    if (resolved && typeof resolved.list === 'function') return resolved.list().find((r) => r.id === id) || null;
    return null;
  };
  const eq = cap('audio.equalizer');
  const spectrum = cap('audio.spectrum');
  const ok = (c) => !!(c && c.available && NATIVE.has(c.strategy));

  let owner = 'web';
  let status = { owner: 'web', state: 'idle', position: 0, duration: null, title: null };
  let lastError = null;
  let bands = { bass: 0, mid: 0, high: 0 };
  let timer = null;
  let samples = 0;
  let lastSampleAt = 0;

  const eqAvailable = () => ok(eq);
  const spectrumAvailable = () => ok(spectrum);
  const owning = () => owner === 'native';

  function unavailable(id, why) { return new IpwaError(E.CAPABILITY_UNAVAILABLE, `${id}: ${why}`); }

  async function settle(promise) {
    try {
      const st = await promise;
      if (st && typeof st === 'object') {
        owner = st.owner === 'native' ? 'native' : (st.owner === 'web' ? 'web' : owner);
        status = { owner, state: st.state || status.state, position: Number(st.position) || 0, duration: st.duration ?? null, title: status.title };
      }
      lastError = null;
      return status;
    } catch (e) {
      lastError = { code: e.code || 'unknown', message: String(e.message || e) };
      throw e;
    }
  }

  return Object.freeze({
    eqAvailable, spectrumAvailable, owning,
    status: () => ({ ...status, name: status.title, eqAvailable: eqAvailable(), spectrumAvailable: spectrumAvailable(), error: lastError }),
    bands: () => ({ ...bands }),
    read: () => bands,
    samples: () => samples,

    async enableEq(enabled) {
      if (!eqAvailable()) throw unavailable('audio.equalizer', eq ? eq.reason : 'not declared by the host');
      await audio.enableEqualizer(!!enabled);
      return { enabled: !!enabled };
    },
    async setEq(gains, preampDb) {
      if (!eqAvailable()) throw unavailable('audio.equalizer', eq ? eq.reason : 'not declared by the host');
      const pre = Math.max(-24, Math.min(6, Number(preampDb) || 0));
      const r = await audio.setEqualizer({ bands: toBands(gains), preampDb: pre });
      return r || {};
    },

    /** Opens the system picker and hands the chosen file to the native engine. */
    async pickAndLoad() {
      if (!bridge || !bridge.connected) throw unavailable('files.import', 'no native host');
      const picked = await bridge.call('files.import', 'pick', { kind: 'audio', multiple: false });
      const first = picked && Array.isArray(picked.imports) ? picked.imports[0] : null;
      if (!first) throw new IpwaError(E.INVALID_ARGS, 'no file selected');
      status.title = first.name;
      await settle(audio.transferToNative(first.token, { title: first.name }));
      return this.status();
    },
    async play() { return settle(audio.play()); },
    async pause() { return settle(audio.pause()); },
    async stop() { return settle(audio.stop()); },
    async seek(position) { return settle(audio.seek(position)); },
    async refresh() { return settle(audio.getState()); },

    /** Samples the *native* analyser. Never creates an AudioContext. */
    async sample() {
      if (!spectrumAvailable() || !owning()) { bands = { bass: 0, mid: 0, high: 0 }; return bands; }
      if (typeof document !== 'undefined' && document.hidden) { bands = { bass: 0, mid: 0, high: 0 }; return bands; }
      const snap = await audio.getSpectrum(64);
      bands = bandsFromSpectrum(snap);
      samples++; lastSampleAt = now();
      return bands;
    },
    startSpectrum() {
      if (!spectrumAvailable() || timer !== null) return false;
      timer = setInterval(() => { this.sample().catch(() => {}); }, 40);
      return true;
    },
    stopSpectrum() {
      if (timer !== null) { clearInterval(timer); timer = null; }
      bands = { bass: 0, mid: 0, high: 0 };
      return true;
    },
    lastSampleAt: () => lastSampleAt,
  });
}
