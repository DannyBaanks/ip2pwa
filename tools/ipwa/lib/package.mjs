// Node-side package operations: build, open/verify, extract, KAT execution.
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { readZip, writeZip, checkPath, sortPaths, LIMITS } from './zip.mjs';
import { checkPackage, serializeIntegrity } from '../../../ipwa/runtime/manifest.js';
import { compileModule, instantiate, runKat, effectiveStatus } from '../../../ipwa/runtime/wasm-core.js';
import { IpwaError, IPWA_ERRORS as E } from '../../../ipwa/runtime/errors.js';

export const sha256 = (buf) => createHash('sha256').update(buf).digest('hex');
const sha256Async = async (buf) => sha256(Buffer.from(buf.buffer ? new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength) : buf));

function describe(files) {
  const info = new Map();
  for (const [p, b] of files) info.set(p, { size: b.length, sha256: sha256(b) });
  return info;
}
const utf8Fatal = new TextDecoder('utf-8', { fatal: true });
const textOf = (files) => (p) => {
  const b = files.get(p);
  if (!b) throw new IpwaError(E.MISSING, `${p} missing`);
  try { return utf8Fatal.decode(b); } catch { throw new IpwaError(E.JSON, `${p} is not valid UTF-8`); }
};

/** Open + fully verify a package buffer. Throws IpwaError on any violation. */
export function openPackage(buf, { expectDigest, limits = LIMITS } = {}) {
  const files = readZip(buf, limits);
  const info = describe(files);
  const { manifest, integrity, provenance } = checkPackage(info, { getText: textOf(files) });
  const digest = sha256(files.get('integrity.sha256'));
  if (expectDigest !== undefined && expectDigest !== digest) {
    throw new IpwaError(E.PIN_MISMATCH, `package digest ${digest} != expected ${expectDigest}`);
  }
  return { files, info, manifest, integrity, provenance, digest, fileSha256: sha256(buf) };
}

/** Run every wasm module's KATs in this process. Returns per-module report. */
export async function runAllKats(pkg) {
  const out = [];
  for (const spec of pkg.manifest.wasm) {
    const prov = pkg.provenance.get(spec.id);
    const entry = { id: spec.id, declared: spec.status, role: spec.role || null };
    try {
      const mod = await compileModule(spec, pkg.files.get(spec.path), sha256Async);
      const run = await instantiate(spec, mod);
      const kat = await runKat(spec, prov, run);
      entry.kat = { total: kat.total, passed: kat.passed, failed: kat.failed };
      entry.effective = effectiveStatus(spec.status, kat);
    } catch (e) {
      entry.error = e.code || String(e);
      entry.effective = 'FAILED';
    }
    entry.consistent = entry.effective === spec.status || (spec.status === 'FAILED' && entry.effective === 'FAILED');
    out.push(entry);
  }
  return out;
}

/** Walk a staging directory: regular files only; symlinks and specials are refused. */
export function collectStaging(dir) {
  const files = new Map();
  const root = fs.realpathSync(dir);
  const walk = (abs, rel) => {
    for (const name of fs.readdirSync(abs).sort()) {
      const a = path.join(abs, name);
      const r = rel ? `${rel}/${name}` : name;
      const st = fs.lstatSync(a);
      if (st.isSymbolicLink()) throw new IpwaError(E.SYMLINK, `staging contains a symlink: ${r}`);
      if (st.isDirectory()) walk(a, r);
      else if (st.isFile()) files.set(checkPath(r.normalize('NFC')), fs.readFileSync(a));
      else throw new IpwaError(E.PATH, `staging contains a non-regular file: ${r}`);
    }
  };
  walk(root, '');
  return files;
}

/** Build: staging dir (with manifest.json) -> deterministic .ipwa bytes. */
export function buildPackage(stagingDir, { store = false } = {}) {
  const files = collectStaging(stagingDir);
  files.delete('integrity.sha256'); // always regenerated
  const hashes = new Map();
  for (const p of sortPaths(files.keys())) hashes.set(p, sha256(files.get(p)));
  files.set('integrity.sha256', Buffer.from(serializeIntegrity(hashes), 'utf8'));
  const zip = writeZip(files, { store });
  const pkg = openPackage(zip); // self-check: the builder never emits a package it cannot verify
  return { zip, pkg };
}

/** Extract a verified package into a new directory. Never follows or creates links. */
export function extractPackage(buf, dest, opts = {}) {
  const pkg = openPackage(buf, opts);
  if (fs.existsSync(dest)) {
    const st = fs.lstatSync(dest);
    if (!st.isDirectory() || st.isSymbolicLink()) throw new IpwaError(E.PATH, `destination ${dest} exists and is not a plain directory`);
    if (fs.readdirSync(dest).length) throw new IpwaError(E.PATH, `destination ${dest} is not empty`);
  } else {
    fs.mkdirSync(dest, { recursive: true, mode: 0o755 });
  }
  const root = fs.realpathSync(dest);
  for (const [rel, data] of pkg.files) {
    const target = path.resolve(root, ...rel.split('/'));
    if (!target.startsWith(root + path.sep)) throw new IpwaError(E.PATH, `${rel} escapes the destination`);
    const parent = path.dirname(target);
    fs.mkdirSync(parent, { recursive: true, mode: 0o755 });
    // re-check after mkdir: no component may be a symlink
    if (fs.realpathSync(parent) !== parent) throw new IpwaError(E.SYMLINK, `${rel}: parent resolves through a link`);
    fs.writeFileSync(target, data, { flag: 'wx', mode: 0o644 });
  }
  return pkg;
}
