import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { sha256HexSync } from '../../../ipwa/runtime/sha256.js';
import { parseStrictJSON } from '../../../ipwa/runtime/strict-json.js';
import { validateSchema } from '../../../ipwa/runtime/schema-lite.js';
import { coerceArgs, decodeResult, compileModule, instantiate, runKat, effectiveStatus } from '../../../ipwa/runtime/wasm-core.js';
import { probe, fold, shouldRelaunchOnForeground } from '../../../ipwa/runtime/ref-isywebkit.js';
import { WASM_ADD, WASM_LOOP } from './helpers.mjs';

const codeOf = (fn) => { try { fn(); } catch (e) { return e.code || e.name; } return 'NO_ERROR'; };
const sha = (b) => createHash('sha256').update(b).digest('hex');

test('pure-JS SHA-256 fallback matches node:crypto', () => {
  for (const n of [0, 1, 55, 56, 63, 64, 65, 1000, 100000]) {
    const b = randomBytes(n);
    assert.equal(sha256HexSync(b), sha(b), `len ${n}`);
  }
  assert.equal(sha256HexSync(new TextEncoder().encode('abc')), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
});

test('strict JSON: duplicates (incl. nested and escaped), BOM, lone surrogates', () => {
  assert.equal(codeOf(() => parseStrictJSON('{"a":1,"a":2}')), 'IPWA_E_JSON');
  assert.equal(codeOf(() => parseStrictJSON('{"x":{"a":1,"b":{"c":[{"d":1,"d":2}]}}}')), 'IPWA_E_JSON');
  assert.equal(codeOf(() => parseStrictJSON('{"a":1,"\\u0061":2}')), 'IPWA_E_JSON');
  assert.equal(codeOf(() => parseStrictJSON('\ufeff{}')), 'IPWA_E_JSON');
  assert.equal(codeOf(() => parseStrictJSON('{"a":"\ud800"}')), 'IPWA_E_JSON');
  assert.deepEqual(parseStrictJSON('{"a":[{"k":1},{"k":2}],"b":"x,\\"k\\":"}'), { a: [{ k: 1 }, { k: 2 }], b: 'x,"k":' });
});

test('schema-lite refuses unknown keywords (no silently unenforced constraints)', () => {
  assert.throws(() => validateSchema({ type: 'string', format: 'email' }, 'x'), /unsupported keyword/);
  assert.deepEqual(validateSchema({ type: 'object', additionalProperties: false, properties: { a: { type: 'integer' } } }, { a: 1 }), []);
  assert.equal(validateSchema({ type: 'object', additionalProperties: false, properties: {} }, { a: 1 }).length, 1);
});

const SPEC3 = { id: 'x.p', args: [{ name: 'a', type: 'i64' }, { name: 'b', type: 'i64' }, { name: 'c', type: 'i64' }], returns: { type: 'i64' } };
const SPECR = { id: 'x.r', args: [{ name: 'policy', type: 'enum', values: { relaunchIfPlaying: 0, off: 1 } }, { name: 'w', type: 'bool' }], returns: { type: 'bool' } };

test('argument validation: Int64 range, bool and enum domains', () => {
  assert.deepEqual(coerceArgs(SPEC3, ['9223372036854775807', -1, 0n]), [9223372036854775807n, -1n, 0n]);
  assert.equal(codeOf(() => coerceArgs(SPEC3, ['9223372036854775808', 0, 0])), 'IPWA_E_INVALID_ARGS');
  assert.equal(codeOf(() => coerceArgs(SPEC3, ['1e3', 0, 0])), 'IPWA_E_INVALID_ARGS');
  assert.equal(codeOf(() => coerceArgs(SPEC3, [1.5, 0, 0])), 'IPWA_E_INVALID_ARGS');
  assert.equal(codeOf(() => coerceArgs(SPEC3, [1, 2])), 'IPWA_E_INVALID_ARGS');
  assert.deepEqual(coerceArgs(SPECR, ['off', true]), [1n, 1n, 0n]);
  assert.equal(codeOf(() => coerceArgs(SPECR, ['sometimes', true])), 'IPWA_E_INVALID_ARGS');
  assert.equal(codeOf(() => coerceArgs(SPECR, [2, true])), 'IPWA_E_INVALID_ARGS');
  assert.equal(codeOf(() => coerceArgs(SPECR, ['off', 'yes'])), 'IPWA_E_INVALID_ARGS');
  assert.equal(codeOf(() => decodeResult(SPECR, 2n)), 'IPWA_E_PROTOCOL');
  assert.equal(decodeResult(SPECR, 1n), true);
});

test('KAT gate: passing, failing and empty', async () => {
  const spec = { id: 't.add', sha256: sha(WASM_ADD), export: 'run', args: SPEC3.args.slice(0, 2), returns: { type: 'i64' } };
  const run = await instantiate(spec, await compileModule(spec, WASM_ADD, async (b) => sha(Buffer.from(b))));
  const good = await runKat(spec, { kat: [{ args: ['2', '3'], expect: '5' }] }, run);
  const bad = await runKat(spec, { kat: [{ args: ['2', '3'], expect: '6' }] }, run);
  assert.equal(effectiveStatus('SEMANTICALLY_VERIFIED', good), 'SEMANTICALLY_VERIFIED');
  assert.equal(effectiveStatus('SEMANTICALLY_VERIFIED', bad), 'FAILED');
  assert.equal(effectiveStatus('SEMANTICALLY_VERIFIED', await runKat(spec, { kat: [] }, run)), 'INVOCABLE', 'no KAT → never reported as verified');
  assert.equal(effectiveStatus('FAILED', good), 'SEMANTICALLY_VERIFIED', 'runtime result, not the declaration');
});

test('wasm hash mismatch is refused before compilation', async () => {
  const spec = { id: 't.add', sha256: '0'.repeat(64), export: 'run' };
  await assert.rejects(compileModule(spec, WASM_ADD, async (b) => sha(Buffer.from(b))), (e) => e.code === 'IPWA_E_HASH_MISMATCH');
  const spec2 = { id: 't.loop', sha256: sha(WASM_LOOP), export: 'run' };
  await compileModule(spec2, WASM_LOOP, async (b) => sha(Buffer.from(b))); // valid module; timeouts are tested in the browser E2E
});

// deterministic PRNG for reproducible random vectors
function* lcg(seed) { let x = BigInt(seed); for (;;) { x = (x * 6364136223846793005n + 1442695040888963407n) & ((1n << 64n) - 1n); yield BigInt.asIntN(64, x); } }

test('two independent reference transcriptions (JS, Python) agree on 3000 random vectors', { skip: spawnSync('python3', ['--version']).status !== 0 && 'python3 missing' }, () => {
  const g = lcg(20261201);
  const lines = []; const want = [];
  for (let i = 0; i < 1500; i++) { const a = g.next().value, b = g.next().value, c = g.next().value >> BigInt(i % 50); lines.push(`probe ${a} ${b} ${c}`); want.push(String(probe(a, b, c))); }
  for (let i = 0; i < 1496; i++) { const a = g.next().value, b = g.next().value; lines.push(`fold ${a} ${b}`); want.push(String(fold(a, b))); }
  for (const [p, w] of [[0n, 0n], [0n, 1n], [1n, 0n], [1n, 1n]]) { lines.push(`relaunch ${p} ${w}`); want.push(String(shouldRelaunchOnForeground(p, w))); }
  const r = spawnSync('python3', [fileURLToPath(new URL('../ref/isywebkit_core_ref.py', import.meta.url)), '--batch'], { input: lines.join('\n') + '\n', encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  const got = r.stdout.trim().split('\n');
  const diff = want.findIndex((w, i) => w !== got[i]);
  assert.equal(diff, -1, diff >= 0 ? `${lines[diff]}: js=${want[diff]} py=${got[diff]}` : '');
});
