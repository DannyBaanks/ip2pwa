// DSP reference checks (Track D). These validate the reference MODEL and the mapping math
// by computing the same quantity two independent ways. They do not validate AVAudioUnitEQ or
// any iOS behaviour; that requires a device (see native/ios/README.md, gate IPWA-13).
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { createHash } from 'node:crypto';
import * as R from '../../../fixtures/dsp/eq-reference.mjs';
import { fixtures } from '../../../fixtures/dsp/gen-fixtures.mjs';

const FS = 48000;
const db = (x) => 20 * Math.log10(x);

test('Q ↔ bandwidth mapping round-trips and equals the Swift constant', () => {
  assert.ok(Math.abs(R.bandwidthOctaves(1.1) - 1.2701234) < 1e-6);
  for (const q of [0.3, 0.7071, 1.1, 2, 8]) assert.ok(Math.abs(R.qFromBandwidth(R.bandwidthOctaves(q)) - q) < 1e-12);
  const swift = fs.readFileSync(new URL('../../../native/ios/Tests/IPWACoreTests/IPWACoreTests.swift', import.meta.url), 'utf8');
  const k = Number(swift.match(/fromQ: 1\.1\), ([\d._]+), accuracy/)[1].replace(/_/g, ''));
  assert.ok(Math.abs(k - R.bandwidthOctaves(1.1)) < 1e-6, `Swift test expects ${k}`);
});

test('flat preset is exactly unity; mapping clamps to ±12 dB', () => {
  const ch = R.isymusicChain(R.PRESETS.Plano, FS);
  for (const f of [20, 100, 1000, 10000, 20000]) assert.ok(Math.abs(R.responseDb(ch, f, FS)) < 1e-9);
  const b = R.isymusicToBands([20, -20, 0, 0, 0, 0, 0, 0, 0, 0]);
  assert.equal(b[0].gainDb, 12); assert.equal(b[1].gainDb, -12);
  assert.equal(b[0].type, 'lowShelf'); assert.equal(b[9].type, 'highShelf'); assert.equal(b[5].type, 'parametric');
});

test('single peaking band: +6 dB exactly at f0, symmetric on a log axis (analytic)', () => {
  const c = [R.biquad('peaking', 1000, 6, R.Q, FS)];
  assert.ok(Math.abs(R.responseDb(c, 1000, FS) - 6) < 1e-9);
  const up = R.responseDb(c, 1000 * 2 ** 0.5, FS), dn = R.responseDb(c, 1000 / 2 ** 0.5, FS);
  assert.ok(Math.abs(up - dn) < 0.05, `${up} vs ${dn}`);
});

test('shelves reach the full gain far from the corner', () => {
  assert.ok(Math.abs(R.responseDb([R.biquad('lowshelf', 31, 6, R.Q, FS)], 2, FS) - 6) < 0.05);
  assert.ok(Math.abs(R.responseDb([R.biquad('highshelf', 16000, 6, R.Q, FS)], 23900, FS) - 6) < 0.2);
});

test('time-domain processing of synthetic sines matches the analytic curve (±0.05 dB)', () => {
  for (const preset of ['Bajos', 'Vocal', 'Rock']) {
    const ch = R.isymusicChain(R.PRESETS[preset], FS);
    for (const f of [62, 250, 1000, 4000, 8000]) {
      const x = R.sine(f, FS, 0.6, 0.25);
      const y = R.processChain(ch, x, -3);
      const settle = Math.round(0.3 * FS);
      const measured = db(R.rms(y, settle) / R.rms(x, settle));
      const want = R.responseDb(ch, f, FS, -3);
      assert.ok(Math.abs(measured - want) < 0.05, `${preset} @${f}: measured ${measured.toFixed(3)} want ${want.toFixed(3)}`);
    }
  }
});

test('overlapping bands: the effective gain differs from the slider values (documented)', () => {
  const t = R.expectedTable(FS);
  assert.ok(t.Vocal[5] > R.PRESETS.Vocal[5] + 1, 'neighbouring Q=1.1 bands add up');
  assert.ok(t.Bajos[0] < R.PRESETS.Bajos[0], 'the 31 Hz shelf does not reach its nominal gain at its own corner');
});

test('bandwidth semantics matter at high frequencies (why AVAudioUnitEQ needs device validation)', () => {
  const bw = R.bandwidthOctaves(R.Q);
  assert.ok(Math.abs(R.qFromBandwidthDigital(bw, 100, FS) - R.Q) < 0.01, 'low bands: analog ≈ digital');
  assert.ok(R.qFromBandwidthDigital(bw, 16000, FS) < 0.5, 'at 16 kHz the two definitions differ by >2×');
});

test('spectrum reference: full-scale bin-centred sine reads 0 dBFS; silence reads 0 everywhere', () => {
  const n = 1024;
  const k = 64; // bin-centred
  const f = (k * FS) / n;
  const spec = R.spectrumDb(R.sine(f, FS, n / FS, 1));
  assert.ok(Math.abs(spec[k]) < 1e-6, `peak ${spec[k]}`);
  const half = R.spectrumDb(R.sine(f, FS, n / FS, 0.5));
  assert.ok(Math.abs(half[k] - db(0.5)) < 1e-6);
  // the scaling must not depend on which Hann variant is used (window mean is measured)
  const norm = Float64Array.from(R.hann(n), (v) => v * 1.633);
  assert.ok(Math.abs(R.spectrumDb(R.sine(f, FS, n / FS, 1), norm)[k]) < 1e-6);
  assert.deepEqual(R.spectrumBins(R.spectrumDb(new Float64Array(n)), FS, 16), new Array(16).fill(0));
});

test('spectrum reference: a 1 kHz tone lands in the log-spaced bin that contains 1 kHz', () => {
  const n = 2048;
  const bins = R.spectrumBins(R.spectrumDb(R.sine(1000, FS, n / FS, 0.5)), FS, 32);
  const top = bins.indexOf(Math.max(...bins));
  const lo = 20 * (20000 / 20) ** (top / 32), hi = 20 * (20000 / 20) ** ((top + 1) / 32);
  assert.ok(lo <= 1000 && 1000 <= hi * 1.25, `bin ${top} = ${lo.toFixed(0)}–${hi.toFixed(0)} Hz`);
  assert.ok(bins[top] > 0.85);
  assert.ok(bins[0] < 0.2 && bins[31] < 0.2);
});

test('generated fixtures are deterministic and match fixtures.sha256', () => {
  const want = fs.readFileSync(new URL('../../../fixtures/dsp/fixtures.sha256', import.meta.url), 'utf8').trim().split('\n');
  const got = [...fixtures()].sort(([a], [b]) => (a < b ? -1 : 1)).map(([n, b]) => `${createHash('sha256').update(b).digest('hex')}  ${n}`);
  assert.deepEqual(got, want);
});
