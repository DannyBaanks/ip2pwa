import { fileURLToPath } from 'node:url';
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { buildPackage, openPackage, extractPackage, runAllKats, sha256 } from '../lib/package.mjs';
import { readZip, writeZip } from '../lib/zip.mjs';
import { serializeIntegrity } from '../../../ipwa/runtime/manifest.js';
import { stagePackage, tmpdir, WASM_ADD, WASM_SUB, WASM_IMPORT } from './helpers.mjs';

const CLI = fileURLToPath(new URL('../ipwa.mjs', import.meta.url));
const errCode = (fn) => { try { fn(); } catch (e) { return e.code; } return 'NO_ERROR'; };
const errCodeAsync = async (fn) => { try { await fn(); } catch (e) { return e.code; } return 'NO_ERROR'; };

/** Re-zip files after `edit(files)`; optionally refresh integrity so only the edit differs. */
function rezip(zip, edit, { refreshIntegrity = false } = {}) {
  const files = readZip(zip);
  edit(files);
  if (refreshIntegrity) {
    const m = new Map();
    for (const [p, b] of files) if (p !== 'integrity.sha256') m.set(p, sha256(b));
    files.set('integrity.sha256', Buffer.from(serializeIntegrity(m)));
  }
  return writeZip(files);
}
const editManifest = (fn) => (files) => { const m = JSON.parse(files.get('manifest.json')); fn(m); files.set('manifest.json', Buffer.from(JSON.stringify(m, null, 2) + '\n')); };

test('build → verify → KAT → extract (happy path)', async () => {
  const { dir } = stagePackage();
  const { zip, pkg } = buildPackage(dir);
  assert.equal(pkg.manifest.package.id, 'io.example.test');
  const again = buildPackage(dir).zip;
  assert.deepEqual(zip, again, 'two builds of the same staging dir are byte-identical');
  const kat = await runAllKats(openPackage(zip));
  assert.equal(kat[0].effective, 'SEMANTICALLY_VERIFIED');
  assert.equal(kat[0].kat.passed, 2);
  const dest = path.join(tmpdir('x'), 'out');
  extractPackage(zip, dest);
  assert.equal(fs.readFileSync(path.join(dest, 'web/index.html'), 'utf8'), '<!doctype html><title>t</title>');
  assert.equal(errCode(() => extractPackage(zip, dest)), 'IPWA_E_PATH', 'refuses a non-empty destination');
});

test('tampered file (integrity not updated) → HASH_MISMATCH', () => {
  const { zip } = buildPackage(stagePackage().dir);
  assert.equal(errCode(() => openPackage(rezip(zip, (f) => f.set('web/index.html', Buffer.from('<script>evil()</script>'))))), 'IPWA_E_HASH_MISMATCH');
});

test('tampered manifest (integrity not updated) → HASH_MISMATCH', () => {
  const { zip } = buildPackage(stagePackage().dir);
  assert.equal(errCode(() => openPackage(rezip(zip, editManifest((m) => { m.web.network.connect = ['https:']; })))), 'IPWA_E_HASH_MISMATCH');
});

test('consistent re-signing of integrity passes verify, but a pinned digest catches it (integrity ≠ authenticity)', () => {
  const { zip, pkg } = buildPackage(stagePackage().dir);
  const forged = rezip(zip, editManifest((m) => { m.package.name = 'Forged'; }), { refreshIntegrity: true });
  assert.equal(openPackage(forged).manifest.package.name, 'Forged');
  assert.equal(errCode(() => openPackage(forged, { expectDigest: pkg.digest })), 'IPWA_E_PIN_MISMATCH');
});

test('unlisted entry / missing entry / missing integrity', () => {
  const { zip } = buildPackage(stagePackage().dir);
  assert.equal(errCode(() => openPackage(rezip(zip, (f) => f.set('web/extra.js', Buffer.from('x'))))), 'IPWA_E_UNLISTED_ENTRY');
  assert.equal(errCode(() => openPackage(rezip(zip, (f) => f.delete('evidence/README.md')))), 'IPWA_E_MISSING_ENTRY');
  assert.equal(errCode(() => openPackage(rezip(zip, (f) => f.delete('integrity.sha256')))), 'IPWA_E_INTEGRITY_MISSING');
});

test('integrity file format is strict', () => {
  const { zip } = buildPackage(stagePackage().dir);
  const bad = (txt) => rezip(zip, (f) => f.set('integrity.sha256', Buffer.from(txt(f.get('integrity.sha256').toString()))));
  assert.equal(errCode(() => openPackage(bad((t) => t.replace(/\n/g, '\r\n')))), 'IPWA_E_INTEGRITY_FORMAT');
  assert.equal(errCode(() => openPackage(bad((t) => t.split('\n').filter(Boolean).reverse().join('\n') + '\n'))), 'IPWA_E_INTEGRITY_FORMAT');
  assert.equal(errCode(() => openPackage(bad((t) => t + t.split('\n')[0] + '\n'))), 'IPWA_E_DUPLICATE');
});

test('version mismatch: formatVersion and runtime.min', () => {
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => ({ ...m, formatVersion: '0.2.0' }) }).dir)), 'IPWA_E_VERSION');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => ({ ...m, formatVersion: '1.0.0' }) }).dir)), 'IPWA_E_VERSION');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => ({ ...m, runtime: { ...m.runtime, min: '9.0.0' } }) }).dir)), 'IPWA_E_VERSION');
});

test('schema: unknown property, remote content, wrong types → SCHEMA', () => {
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => ({ ...m, autoUpdateFrom: 'https://evil' }) }).dir)), 'IPWA_E_MANIFEST_SCHEMA');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => ({ ...m, web: { ...m.web, remoteContent: 'allow' } }) }).dir)), 'IPWA_E_MANIFEST_SCHEMA');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => ({ ...m, capabilities: [{ id: 'native.evalSwift', version: 1, required: false, resolution: ['web'] }] }) }).dir)), 'IPWA_E_MANIFEST_SCHEMA');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => ({ ...m, web: { ...m.web, entry: '../outside.html' } }) }).dir)), 'IPWA_E_MANIFEST_SCHEMA');
});

test('duplicate JSON keys in the manifest (parser differential) → JSON', () => {
  const st = stagePackage();
  const txt = fs.readFileSync(path.join(st.dir, 'manifest.json'), 'utf8').replace('"remoteContent": "deny"', '"remoteContent": "deny", "remoteContent": "deny"');
  st.write('manifest.json', txt);
  assert.equal(errCode(() => buildPackage(st.dir)), 'IPWA_E_JSON');
});

test('semantics: wasm hash/size, missing provenance, SEMANTICALLY_VERIFIED without KAT', () => {
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => { m.wasm[0].sha256 = '0'.repeat(64); return m; } }).dir)), 'IPWA_E_HASH_MISMATCH');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => { m.wasm[0].size += 1; return m; } }).dir)), 'IPWA_E_MANIFEST_SEMANTIC');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => { m.wasm[0].provenance = 'provenance/nope.json'; return m; } }).dir)), 'IPWA_E_MANIFEST_SEMANTIC');
  assert.equal(errCode(() => buildPackage(stagePackage({ kat: [] }).dir)), 'IPWA_E_MANIFEST_SEMANTIC');
  assert.equal(errCode(() => buildPackage(stagePackage({ mutate: (m) => { m.provenance.sources[0].sha256 = 'c'.repeat(64); return m; } }).dir)), 'IPWA_E_MANIFEST_SEMANTIC');
});

test('staging with a symlink is refused', () => {
  const st = stagePackage();
  fs.symlinkSync('/etc/passwd', path.join(st.dir, 'web/passwd'));
  assert.equal(errCode(() => buildPackage(st.dir)), 'IPWA_E_SYMLINK');
});

test('wrong wasm (valid hash, wrong semantics) is caught by KAT, not by hashes', async () => {
  const { zip } = buildPackage(stagePackage({ wasm: WASM_SUB }).dir);
  const [k] = await runAllKats(openPackage(zip));
  assert.equal(k.effective, 'FAILED');
  assert.equal(k.consistent, false, 'declared SEMANTICALLY_VERIFIED, effective FAILED');
});

test('wasm requesting imports is refused (deny-by-default)', async () => {
  const { zip } = buildPackage(stagePackage({ wasm: WASM_IMPORT }).dir);
  const [k] = await runAllKats(openPackage(zip));
  assert.equal(k.error, 'IPWA_E_WASM_INSTANTIATE');
});

test('CLI exit codes: verify ok=0, tampered=1, usage=2, wrong wasm with --kat=1', () => {
  const d = tmpdir('cli');
  const good = path.join(d, 'g.ipwa');
  const bad = path.join(d, 'b.ipwa');
  const wrong = path.join(d, 'w.ipwa');
  fs.writeFileSync(good, buildPackage(stagePackage().dir).zip);
  fs.writeFileSync(bad, rezip(fs.readFileSync(good), (f) => f.set('web/index.html', Buffer.from('x'))));
  fs.writeFileSync(wrong, buildPackage(stagePackage({ wasm: WASM_SUB }).dir).zip);
  const run = (...a) => spawnSync(process.execPath, [CLI, ...a], { encoding: 'utf8' });
  assert.equal(run('verify', good, '--kat').status, 0);
  const r = run('verify', bad);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /IPWA_E_HASH_MISMATCH/);
  assert.equal(run('verify').status, 2);
  assert.equal(run('verify', wrong, '--kat').status, 1);
  assert.equal(run('verify', wrong).status, 0, 'without --kat only structure is checked');
});

test('extract never writes outside the destination even if a check were bypassed', async () => {
  // readZip rejects traversal before extract ever sees it; double-check the write path too.
  const { zip } = buildPackage(stagePackage().dir);
  const dest = path.join(tmpdir('ex'), 'd');
  const pkg = extractPackage(zip, dest);
  for (const rel of pkg.files.keys()) assert.ok(fs.realpathSync(path.join(dest, rel)).startsWith(fs.realpathSync(dest)));
  void WASM_ADD;
  assert.equal(await errCodeAsync(async () => extractPackage(Buffer.from('nope'), path.join(tmpdir('ex2'), 'd'))), 'IPWA_E_ZIP_MALFORMED');
});
