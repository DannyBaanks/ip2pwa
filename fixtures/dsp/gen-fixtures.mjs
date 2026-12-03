#!/usr/bin/env node
// Deterministic synthetic audio fixtures for DSP validation on a device (Track D) and for
// the malformed-audio negative control (Track H). Output is NOT committed: run
//   node fixtures/dsp/gen-fixtures.mjs --out .local/dsp
// and compare the printed SHA-256 list with fixtures/dsp/fixtures.sha256.
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { BANDS, sine, expectedTable } from './eq-reference.mjs';

const FS = 48000;
function wav16(samples, fs = FS) {
  const data = Buffer.alloc(samples.length * 2);
  samples.forEach((v, i) => data.writeInt16LE(Math.max(-32768, Math.min(32767, Math.round(v * 32767))), i * 2));
  const h = Buffer.alloc(44);
  h.write('RIFF', 0); h.writeUInt32LE(36 + data.length, 4); h.write('WAVE', 8); h.write('fmt ', 12);
  h.writeUInt32LE(16, 16); h.writeUInt16LE(1, 20); h.writeUInt16LE(1, 22); h.writeUInt32LE(fs, 24); h.writeUInt32LE(fs * 2, 28);
  h.writeUInt16LE(2, 32); h.writeUInt16LE(16, 34); h.write('data', 36); h.writeUInt32LE(data.length, 40);
  return Buffer.concat([h, data]);
}

export function fixtures() {
  const out = new Map();
  // 1) stepped tones at every ISyMusic band centre, −12 dBFS, 1 s each, 50 ms fades
  const amp = 10 ** (-12 / 20);
  const steps = [];
  for (const f of BANDS) {
    const s = sine(f, FS, 1, amp);
    const fade = Math.round(0.05 * FS);
    for (let i = 0; i < fade; i++) { s[i] *= i / fade; s[s.length - 1 - i] *= i / fade; }
    steps.push(...s);
  }
  out.set('eq-steps-48k.wav', wav16(steps));
  // 2) single tones for spectrum bin placement
  for (const f of [100, 1000, 10000]) out.set(`tone-${f}hz-48k.wav`, wav16(sine(f, FS, 2, amp)));
  // 3) digital silence (spectrum must read 0 in every bin)
  out.set('silence-48k.wav', wav16(new Float64Array(FS)));
  // 4) negative controls: malformed audio (must be rejected with a typed error, never "played")
  out.set('neg-truncated-header.wav', wav16(sine(440, FS, 0.1)).subarray(0, 20));
  out.set('neg-not-audio.wav', Buffer.from('<html>this is not audio</html>\n'));
  const lying = wav16(sine(440, FS, 0.1)); lying.writeUInt32LE(0x7fffffff, 40); // data chunk size lies
  out.set('neg-lying-size.wav', lying);
  out.set('expected-eq-48k.json', Buffer.from(JSON.stringify({ sampleRate: FS, bands: BANDS, dbAtBandCentres: expectedTable(FS), toleranceDb: 1.0, note: 'Web Audio reference (W3C biquads). AVAudioUnitEQ target; validate on hardware.' }, null, 2) + '\n'));
  return out;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const i = process.argv.indexOf('--out');
  const dir = i > 0 ? process.argv[i + 1] : null;
  const lines = [];
  for (const [name, buf] of [...fixtures()].sort(([a], [b]) => (a < b ? -1 : 1))) {
    lines.push(`${createHash('sha256').update(buf).digest('hex')}  ${name}`);
    if (dir) { fs.mkdirSync(dir, { recursive: true }); fs.writeFileSync(path.join(dir, name), buf); }
  }
  process.stdout.write(lines.join('\n') + '\n');
}
