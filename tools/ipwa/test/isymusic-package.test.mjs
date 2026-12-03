import { fileURLToPath } from 'node:url';
// Differential test of the REAL package: the wasm bytes inside ISyMusic.ipwa (translated
// from the IPA) vs the independent JS reference, on many random inputs, plus the legacy wasm
// as a negative control. Needs a built package; skipped otherwise:
//   IPWA_PKG=.local/out/ISyMusic.ipwa node --test tools/ipwa/test/isymusic-package.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { openPackage, sha256 } from '../lib/package.mjs';
import { compileModule, instantiate } from '../../../ipwa/runtime/wasm-core.js';
import { REFERENCES } from '../../../ipwa/runtime/ref-isywebkit.js';

const PKG = process.env.IPWA_PKG || fileURLToPath(new URL('../../../.local/out/ISyMusic.ipwa', import.meta.url));
const skip = !fs.existsSync(PKG) && `no package at ${PKG} (build it first)`;
const N = Number(process.env.IPWA_RANDOM_VECTORS || 20000);

function* rng(seed) { let x = BigInt(seed); for (;;) { x ^= x << 13n; x &= (1n << 64n) - 1n; x ^= x >> 7n; x ^= x << 17n; x &= (1n << 64n) - 1n; yield BigInt.asIntN(64, x); } }
// mixes full-range values, small values and sign/edge cases (the csneg path needs acc < 0)
function vector(g, i) {
  const pick = (k) => { const v = g.next().value; switch ((i + k) % 5) { case 0: return v; case 1: return v >> 40n; case 2: return v % 8n; case 3: return [0n, -1n, 1n, -(2n ** 63n), 2n ** 63n - 1n][Number((v & 0xffn) % 5n)]; default: return -(v >> 20n < 0n ? -(v >> 20n) : v >> 20n); } };
  return [pick(0), pick(1), pick(2)];
}

async function load(pkg, id) {
  const spec = pkg.manifest.wasm.find((w) => w.id === id);
  const bytes = pkg.files.get(spec.path);
  return { spec, run: await instantiate(spec, await compileModule(spec, bytes, async (b) => sha256(Buffer.from(b)))) };
}

test('package opens and verifies', { skip }, () => {
  const pkg = openPackage(fs.readFileSync(PKG));
  assert.equal(pkg.manifest.package.id, 'io.github.dannybaanks.isymusic.ipwa');
});

for (const id of ['isywebkit.ip2pwa_probe', 'isywebkit.ip2pwa_fold']) {
  test(`${id}: IPA wasm == reference on ${N} random vectors`, { skip }, async () => {
    const pkg = openPackage(fs.readFileSync(PKG));
    const { spec, run } = await load(pkg, id);
    const ref = REFERENCES[id];
    const g = rng(0x1505 + id.length);
    let negPath = 0;
    for (let i = 0; i < N; i++) {
      const v = vector(g, i).slice(0, spec.args.length);
      const want = ref(...v);
      const got = run(v[0] ?? 0n, v[1] ?? 0n, v[2] ?? 0n);
      if (got !== want) assert.fail(`${id}(${v.join(', ')}) = ${got}, reference ${want}`);
      if (id.endsWith('probe') && v.some((x) => x < 0n)) negPath++;
    }
    if (id.endsWith('probe')) assert.ok(negPath > N / 4, 'vectors must exercise negative inputs');
  });
}

test('isywebkit.should_relaunch_on_foreground: exhaustive domain', { skip }, async () => {
  const pkg = openPackage(fs.readFileSync(PKG));
  const { run } = await load(pkg, 'isywebkit.should_relaunch_on_foreground');
  for (const p of [0n, 1n]) for (const w of [0n, 1n]) assert.equal(run(p, w, 0n), REFERENCES['isywebkit.should_relaunch_on_foreground'](p, w));
});

test('negative control: the legacy ISyMusic wasm diverges on random vectors too', { skip }, async () => {
  const pkg = openPackage(fs.readFileSync(PKG));
  const { run } = await load(pkg, 'isymusic.legacy_ip2pwa_probe');
  const g = rng(7);
  let diverge = 0;
  for (let i = 0; i < 2000; i++) { const v = vector(g, i); if (run(...v) !== REFERENCES['isymusic.legacy_ip2pwa_probe'](...v)) diverge++; }
  assert.ok(diverge > 0, 'the legacy module must be caught');
});
