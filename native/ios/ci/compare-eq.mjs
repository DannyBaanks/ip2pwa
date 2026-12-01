// compare-eq.mjs <ipwa-selftest.json>
// Compares AVAudioUnitEQ gains measured offline by App/SelfTest.swift (iOS Simulator) with
// ISyMusic's Web Audio EQ chain modelled in fixtures/dsp/eq-reference.mjs (W3C biquads).
// This is a MEASUREMENT: a mismatch is a finding about AVAudioUnitEQ vs Web Audio, reported
// as a warning; only a broken measurement (missing data, gains ≠ PRESETS) fails.
import fs from 'node:fs';
import { BANDS, PRESETS, isymusicChain, responseDb } from '../../../fixtures/dsp/eq-reference.mjs';

const TOL = 1.0; // dB, same tolerance as fixtures/dsp (device validation target)
const r = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const eq = r.info && r.info.eq;
const esc = (s) => String(s).replace(/%/g, '%25').replace(/\r/g, '').replace(/\n/g, '%0A');
if (!eq) { console.log('::error title=EQ comparison::no info.eq in self-test output'); process.exit(1); }
const fsr = eq.fs;
let fail = false;
const rows = [];
const summary = [];
for (const [name, ref] of Object.entries(PRESETS)) {
  const m = eq.presets[name];
  if (!m || JSON.stringify(m.gains) !== JSON.stringify(ref) || !Array.isArray(m.measuredDb) || m.measuredDb.length !== BANDS.length) {
    console.log(`::error title=EQ comparison::${name}: missing, or gains differ from fixtures PRESETS`); fail = true; continue;
  }
  const chain = isymusicChain(ref, fsr);
  const exp = BANDS.map((f) => responseDb(chain, f, fsr));
  const err = m.measuredDb.map((v, i) => v - exp[i]);
  const worst = err.reduce((a, e, i) => (Math.abs(e) > Math.abs(a.e) ? { e, i } : a), { e: 0, i: 0 });
  const within = Math.abs(worst.e) <= TOL;
  summary.push({ name, within, worst: +worst.e.toFixed(2), at: BANDS[worst.i] });
  rows.push(`${within ? 'OK  ' : 'DIFF'} ${name.padEnd(12)} max |Δ| ${Math.abs(worst.e).toFixed(2)} dB @ ${BANDS[worst.i]} Hz`);
  rows.push(`     ref  ${exp.map((v) => v.toFixed(2).padStart(6)).join(' ')}`);
  rows.push(`     meas ${m.measuredDb.map((v) => v.toFixed(2).padStart(6)).join(' ')}`);
}
const ok = summary.filter((s) => s.within).length;
console.log(rows.join('\n'));
console.log(`::notice title=AVAudioUnitEQ vs ISyMusic Web Audio EQ (offline, ${fsr} Hz, ±${TOL} dB)::${esc(`${ok}/${summary.length} presets within tolerance\nbands ${BANDS.join(' ')}\n` + rows.join('\n'))}`);
for (const s of summary.filter((x) => !x.within)) console.log(`::warning title=EQ differs from Web Audio::${s.name}: worst Δ ${s.worst} dB at ${s.at} Hz`);
fs.writeFileSync(process.argv[3] || '/dev/null', JSON.stringify({ fs: fsr, tolDb: TOL, summary }, null, 2));
process.exit(fail ? 1 : 0);
