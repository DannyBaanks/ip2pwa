// DSP reference model for the ISyMusic equalizer and spectrum (Track D).
//
// What this file IS: an executable, dependency-free model of
//   (1) ISyMusic's Web Audio EQ graph (app.js: 10 BiquadFilterNodes, lowshelf / 8×peaking /
//       highshelf, Q = 1.1, preamp GainNode), using the exact W3C Web Audio biquad formulas;
//   (2) the Q ↔ bandwidth(octaves) mapping used by native/ios EQMapping.swift;
//   (3) the SpectrumAnalyzer.swift pipeline (Hann window, 2×DFT like vDSP_fft_zrip,
//       coherent-gain scaling, log-spaced peak bins over 20 Hz…20 kHz, −90…0 dBFS → [0,1]).
// What it is NOT: a model of AVAudioUnitEQ. Apple does not document AVAudioUnitEQ's filter
// equations (in particular whether `bandwidth` is analog or pre-warped, and what it means for
// shelf bands). Matching this curve on a device is a HARDWARE validation target, not a result.

export const BANDS = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
export const Q = 1.1;
export const PRESETS = {
  Plano: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], Bajos: [6, 5, 4, 2, 0, 0, 0, 0, 0, 0], Vocal: [-2, -1, 0, 2, 4, 4, 3, 1, 0, -1],
  Rock: [4, 3, 1, -1, -2, 0, 2, 3, 4, 4], Electrónica: [5, 4, 2, 0, -1, 1, 0, 2, 4, 3], Psytrance: [5, 6, 3, -1, -2, 0, 1, 3, 4, 2], Acústica: [2, 2, 1, 0, 1, 1, 2, 3, 2, 1],
};

// --- mapping (must equal EQMapping.swift) -------------------------------------------------
export const bandwidthOctaves = (q) => (2 / Math.LN2) * Math.asinh(1 / (2 * q));
export const qFromBandwidth = (bw) => 1 / (2 * Math.sinh((Math.LN2 / 2) * bw));
/** RBJ digital (pre-warped) relation: what Q a filter defined by digital BW would need. */
export const qFromBandwidthDigital = (bw, f0, fs) => { const w0 = (2 * Math.PI * f0) / fs; return 1 / (2 * Math.sinh((Math.LN2 / 2) * bw * (w0 / Math.sin(w0)))); };

export function isymusicToBands(gains) {
  if (gains.length !== BANDS.length) throw new Error(`expected ${BANDS.length} gains`);
  const bw = bandwidthOctaves(Q);
  return BANDS.map((f, i) => ({ type: i === 0 ? 'lowShelf' : i === BANDS.length - 1 ? 'highShelf' : 'parametric', frequency: f, gainDb: Math.max(-12, Math.min(12, gains[i])), bandwidthOct: bw }));
}

// --- W3C Web Audio biquad coefficients (spec §BiquadFilterNode) --------------------------
// Note: the spec ignores Q for lowshelf/highshelf (fixed slope S = 1).
export function biquad(type, f0, gainDb, q, fs) {
  const A = 10 ** (gainDb / 40);
  const w0 = (2 * Math.PI * f0) / fs;
  const cw = Math.cos(w0), sw = Math.sin(w0);
  let b0, b1, b2, a0, a1, a2;
  if (type === 'peaking') {
    const alpha = sw / (2 * q);
    b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A; a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A;
  } else if (type === 'lowshelf' || type === 'highshelf') {
    const alphaS = (sw / 2) * Math.sqrt(2); // S = 1
    const k = 2 * Math.sqrt(A) * alphaS;
    if (type === 'lowshelf') {
      b0 = A * ((A + 1) - (A - 1) * cw + k); b1 = 2 * A * ((A - 1) - (A + 1) * cw); b2 = A * ((A + 1) - (A - 1) * cw - k);
      a0 = (A + 1) + (A - 1) * cw + k; a1 = -2 * ((A - 1) + (A + 1) * cw); a2 = (A + 1) + (A - 1) * cw - k;
    } else {
      b0 = A * ((A + 1) + (A - 1) * cw + k); b1 = -2 * A * ((A - 1) + (A + 1) * cw); b2 = A * ((A + 1) + (A - 1) * cw - k);
      a0 = (A + 1) - (A - 1) * cw + k; a1 = 2 * ((A - 1) - (A + 1) * cw); a2 = (A + 1) - (A - 1) * cw - k;
    }
  } else throw new Error(`unsupported biquad type ${type}`);
  return { b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0 };
}

export const isymusicChain = (gains, fs) => BANDS.map((f, i) => biquad(i === 0 ? 'lowshelf' : i === BANDS.length - 1 ? 'highshelf' : 'peaking', f, gains[i], Q, fs));

/** Analytic |H(e^jw)| in dB of a cascade (+ preamp). */
export function responseDb(chain, f, fs, preampDb = 0) {
  const w = (2 * Math.PI * f) / fs;
  let db = preampDb;
  for (const c of chain) {
    const cr = Math.cos(w), ci = -Math.sin(w), c2r = Math.cos(2 * w), c2i = -Math.sin(2 * w);
    const nr = c.b0 + c.b1 * cr + c.b2 * c2r, ni = c.b1 * ci + c.b2 * c2i;
    const dr = 1 + c.a1 * cr + c.a2 * c2r, di = c.a1 * ci + c.a2 * c2i;
    db += 10 * Math.log10((nr * nr + ni * ni) / (dr * dr + di * di));
  }
  return db;
}

/** Time-domain Direct Form I processing (independent from responseDb). */
export function processChain(chain, x, preampDb = 0) {
  const g = 10 ** (preampDb / 20);
  let y = Float64Array.from(x, (v) => v * g);
  for (const c of chain) {
    const out = new Float64Array(y.length);
    let x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    for (let n = 0; n < y.length; n++) {
      const x0 = y[n];
      const y0 = c.b0 * x0 + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2;
      x2 = x1; x1 = x0; y2 = y1; y1 = y0; out[n] = y0;
    }
    y = out;
  }
  return y;
}

export const sine = (f, fs, seconds, amp = 1, phase = 0) => Float64Array.from({ length: Math.round(fs * seconds) }, (_, n) => amp * Math.sin((2 * Math.PI * f * n) / fs + phase));
export const rms = (x, from = 0) => { let s = 0; for (let i = from; i < x.length; i++) s += x[i] * x[i]; return Math.sqrt(s / (x.length - from)); };

// --- spectrum reference (mirror of SpectrumAnalyzer.swift) --------------------------------
/** vDSP_HANN_DENORM: 0.5·(1−cos(2πn/N)). The Swift code uses HANN_NORM; scaling is derived
 * from the window mean at runtime there, so the result does not depend on the variant. */
export const hann = (n) => Float64Array.from({ length: n }, (_, i) => 0.5 * (1 - Math.cos((2 * Math.PI * i) / n)));

export function spectrumDb(frame, window = hann(frame.length)) {
  const n = frame.length;
  let mean = 0; for (const v of window) mean += v; mean /= n;
  const scale = 1 / (n * mean * n * mean);
  const out = new Float64Array(n / 2);
  for (let k = 0; k < n / 2; k++) {
    let re = 0, im = 0;
    for (let i = 0; i < n; i++) { const v = frame[i] * window[i]; const a = (-2 * Math.PI * k * i) / n; re += v * Math.cos(a); im += v * Math.sin(a); }
    re *= 2; im *= 2; // vDSP_fft_zrip returns 2×DFT
    out[k] = 10 * Math.log10(Math.max(1e-12, (re * re + im * im) * scale));
  }
  return out;
}

export function spectrumBins(db, sampleRate, bins) {
  const nyquist = sampleRate / 2, fMin = 20, fMax = Math.min(20000, nyquist);
  const out = [];
  for (let b = 0; b < bins; b++) {
    const lo = fMin * (fMax / fMin) ** (b / bins), hi = fMin * (fMax / fMin) ** ((b + 1) / bins);
    const i0 = Math.max(1, Math.floor((lo / nyquist) * db.length));
    const i1 = Math.min(db.length - 1, Math.max(i0, Math.floor((hi / nyquist) * db.length)));
    let peak = -120; for (let i = i0; i <= i1; i++) peak = Math.max(peak, db[i]);
    out.push(Math.max(0, Math.min(1, (peak + 90) / 90)));
  }
  return out;
}

/** Expected-curve table for device validation: per preset, dB at each band centre at 48 kHz. */
export function expectedTable(fs = 48000) {
  const t = {};
  for (const [name, g] of Object.entries(PRESETS)) { const ch = isymusicChain(g, fs); t[name] = BANDS.map((f) => Math.round(responseDb(ch, f, fs) * 100) / 100); }
  return t;
}
