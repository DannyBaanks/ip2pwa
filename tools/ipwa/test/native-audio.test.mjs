// Unit tests for the native DSP bridge layer (ipwa/runtime/native-audio.js).
// These run without a host: they check the *mapping*, which is the part that must agree
// with the Swift side (IPWACore/EQMapping.swift) and with the orb's expectations.
import test from 'node:test';
import assert from 'node:assert/strict';
import { BANDS_HZ, ISYMUSIC_Q, bandwidthOctaves, toBands, bandsFromSpectrum } from '../../../ipwa/runtime/native-audio.js';

test('the 10 band centres are ISyMusic\'s, in Hz', () => {
  assert.deepEqual(BANDS_HZ, [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]);
});

test('peaking Q → bandwidth in octaves matches EQMapping.swift (1.27012342…)', () => {
  // fixtures/dsp pins the same number on the Swift side; if this drifts, the on-device
  // response stops being the response the simulator measured.
  assert.equal(bandwidthOctaves(ISYMUSIC_Q).toFixed(8), '1.27012342');
});

test('gains map to lowShelf + 8 parametric + highShelf, clamped to ±12 dB', () => {
  const gains = [99, 1, 2, 3, 4, 5, 6, 7, 8, -99];
  const bands = toBands(gains);
  assert.equal(bands.length, 10);
  assert.equal(bands[0].type, 'lowShelf');
  assert.equal(bands[9].type, 'highShelf');
  assert.deepEqual(bands.slice(1, 9).map((b) => b.type), Array(8).fill('parametric'));
  assert.deepEqual(bands.map((b) => b.frequency), BANDS_HZ);
  assert.equal(bands[0].gainDb, 12);
  assert.equal(bands[9].gainDb, -12);
  assert.equal(bands[5].bandwidthOct, bandwidthOctaves());
});

test('toBands rejects a wrong number of gains instead of guessing', () => {
  assert.throws(() => toBands([0, 0]), (e) => e.code === 'IPWA_E_INVALID_ARGS');
});

test('spectrum bins → orb bands, using the host\'s log-spaced mapping', () => {
  // 64 bins over 20 Hz…20 kHz, each bin normalised 0…1 by the host.
  const bins = new Array(64).fill(0);
  // bass band 30…160 Hz ⇒ bin 3…19 with this mapping; bin 19 is the shared edge with
  // mid (both ranges include it), so the test energises 4…18 to keep mid at zero.
  for (let i = 4; i <= 18; i++) bins[i] = 1;
  const b = bandsFromSpectrum({ bins, sampleRate: 48000, frameTime: 1 });
  assert.ok(b.bass > 0.9, `bass ${b.bass}`);
  assert.equal(b.mid, 0);
  assert.equal(b.high, 0);

  const all = bandsFromSpectrum({ bins: new Array(64).fill(1), sampleRate: 44100, frameTime: 1 });
  for (const k of ['bass', 'mid', 'high']) assert.ok(Math.abs(all[k] - 1) < 1e-9, `${k} ${all[k]}`);
});

test('an empty or missing spectrum is silence, not NaN', () => {
  for (const s of [null, {}, { bins: [] }]) {
    assert.deepEqual(bandsFromSpectrum(s), { bass: 0, mid: 0, high: 0 });
  }
});
