// Manifest + integrity validation shared by the packer (Node), the dev host and the
// browser runtime. Pure functions: callers supply the parsed file list and hashes.
import { IpwaError, IPWA_ERRORS as E } from './errors.js';
import { parseStrictJSON } from './strict-json.js';
import { validateSchema } from './schema-lite.js';
import { MANIFEST_SCHEMA, PROVENANCE_SCHEMA, SUPPORTED_FORMAT, RUNTIME_VERSION } from './manifest-schema.js';

export const parseSemver = (v) => {
  const m = /^(\d+)\.(\d+)\.(\d+)/.exec(v);
  if (!m) throw new IpwaError(E.VERSION, `not a version: ${v}`);
  return m.slice(1, 4).map(Number);
};
const cmp = (a, b) => { for (let i = 0; i < 3; i++) if (a[i] !== b[i]) return a[i] - b[i]; return 0; };

/** Parse integrity.sha256: "<64 hex>  <path>\n" lines, byte-sorted, unique, LF only. */
export function parseIntegrity(text) {
  if (typeof text !== 'string' || text.length === 0) throw new IpwaError(E.INTEGRITY_FORMAT, 'empty integrity file');
  if (text.includes('\r')) throw new IpwaError(E.INTEGRITY_FORMAT, 'CR characters are not allowed');
  if (!text.endsWith('\n')) throw new IpwaError(E.INTEGRITY_FORMAT, 'must end with a newline');
  const lines = text.slice(0, -1).split('\n');
  const map = new Map();
  let prev = null;
  for (const [i, line] of lines.entries()) {
    const m = /^([0-9a-f]{64}) {2}(\S(?:.*\S)?)$/.exec(line);
    if (!m) throw new IpwaError(E.INTEGRITY_FORMAT, `line ${i + 1} malformed`);
    const path = m[2];
    if (map.has(path)) throw new IpwaError(E.DUPLICATE, `integrity lists ${path} twice`);
    if (prev !== null && !(utf8Less(prev, path))) throw new IpwaError(E.INTEGRITY_FORMAT, `line ${i + 1}: not byte-sorted`);
    if (path === 'integrity.sha256') throw new IpwaError(E.INTEGRITY_FORMAT, 'integrity.sha256 cannot list itself');
    map.set(path, m[1]);
    prev = path;
  }
  return map;
}
const enc = new TextEncoder();
function utf8Less(a, b) {
  const x = enc.encode(a); const y = enc.encode(b);
  const n = Math.min(x.length, y.length);
  for (let i = 0; i < n; i++) if (x[i] !== y[i]) return x[i] < y[i];
  return x.length < y.length;
}
export function serializeIntegrity(map) {
  const paths = [...map.keys()].sort((a, b) => (utf8Less(a, b) ? -1 : utf8Less(b, a) ? 1 : 0));
  return paths.map((p) => `${map.get(p)}  ${p}`).join('\n') + '\n';
}

/**
 * Full check of a package given its entries.
 * files: Map<path, {size:number, sha256:string, text?:()=>string}>
 * Returns {manifest, integrity, warnings}. Throws IpwaError on the first violation.
 */
export function checkPackage(files, { getText, runtimeVersion = RUNTIME_VERSION } = {}) {
  if (!files.has('manifest.json')) throw new IpwaError(E.MISSING, 'manifest.json missing');
  if (!files.has('integrity.sha256')) throw new IpwaError(E.INTEGRITY_MISSING, 'integrity.sha256 missing');

  // 1. integrity: every entry except integrity.sha256 listed exactly once, with matching hash
  const integrity = parseIntegrity(getText('integrity.sha256'));
  for (const [path, info] of files) {
    if (path === 'integrity.sha256') continue;
    const want = integrity.get(path);
    if (want === undefined) throw new IpwaError(E.UNLISTED, `${path} is in the archive but not in integrity.sha256`);
    if (want !== info.sha256) throw new IpwaError(E.HASH_MISMATCH, `${path}: sha256 ${info.sha256} != integrity ${want}`);
  }
  for (const path of integrity.keys()) {
    if (!files.has(path)) throw new IpwaError(E.MISSING, `integrity.sha256 lists ${path}, which is not in the archive`);
  }

  // 2. manifest: strict JSON, schema, version, semantics
  const manifest = parseStrictJSON(getText('manifest.json'), { maxBytes: 256 * 1024, what: 'manifest.json' });
  if (manifest && typeof manifest === 'object' && typeof manifest.formatVersion === 'string') {
    const [maj, min] = parseSemver(manifest.formatVersion);
    if (maj !== SUPPORTED_FORMAT.major || min !== SUPPORTED_FORMAT.minor) {
      throw new IpwaError(E.VERSION, `formatVersion ${manifest.formatVersion} not supported (this tool reads ${SUPPORTED_FORMAT.major}.${SUPPORTED_FORMAT.minor}.x)`);
    }
  }
  const errs = validateSchema(MANIFEST_SCHEMA, manifest);
  if (errs.length) throw new IpwaError(E.SCHEMA, `${errs.length} schema violation(s): ${errs.slice(0, 8).join('; ')}`, errs);
  if (cmp(parseSemver(manifest.runtime.min), parseSemver(runtimeVersion)) > 0) {
    throw new IpwaError(E.VERSION, `package needs runtime >= ${manifest.runtime.min}, this is ${runtimeVersion}`);
  }
  const sem = (m) => { throw new IpwaError(E.SEMANTIC, m); };
  const need = (path, prefix, what) => {
    if (!files.has(path)) sem(`${what}: ${path} does not exist in the package`);
    if (prefix && !path.startsWith(prefix)) sem(`${what}: ${path} must live under ${prefix}`);
  };
  need(manifest.web.entry, 'web/', 'web.entry');
  if (!manifest.web.entry.endsWith('.html')) sem('web.entry must be an .html document');

  const ids = new Set();
  const warnings = [];
  const provenance = new Map();
  for (const m of manifest.wasm) {
    if (ids.has(m.id)) sem(`duplicate wasm id ${m.id}`);
    ids.add(m.id);
    if (!m.path.endsWith('.wasm')) sem(`${m.id}: path must end in .wasm`);
    if (!m.path.startsWith('wasm/') && !m.path.startsWith('web/')) sem(`${m.id}: wasm must live under wasm/ or web/`);
    need(m.path, null, `wasm ${m.id}`);
    const f = files.get(m.path);
    if (f.sha256 !== m.sha256) throw new IpwaError(E.HASH_MISMATCH, `wasm ${m.id}: manifest sha256 ${m.sha256} != actual ${f.sha256}`);
    if (f.size !== m.size) sem(`wasm ${m.id}: manifest size ${m.size} != actual ${f.size}`);
    for (const a of m.args) {
      if (a.type === 'enum' && (!a.values || Object.keys(a.values).length === 0)) sem(`${m.id}.${a.name}: enum without values`);
      if (a.type !== 'enum' && a.values) sem(`${m.id}.${a.name}: values only allowed for enum`);
    }
    need(m.provenance, 'provenance/', `wasm ${m.id} provenance`);
    const prov = parseStrictJSON(getText(m.provenance), { maxBytes: 256 * 1024, what: m.provenance });
    const perrs = validateSchema(PROVENANCE_SCHEMA, prov);
    if (perrs.length) throw new IpwaError(E.SCHEMA, `${m.provenance}: ${perrs.slice(0, 6).join('; ')}`, perrs);
    if (prov.module !== m.id) sem(`${m.provenance}: module ${prov.module} != ${m.id}`);
    if (prov.translation.translateJson) need(prov.translation.translateJson, 'provenance/', `${m.id} translate.json`);
    for (const k of prov.kat) if (k.args.length !== m.args.length) sem(`${m.id}: KAT arity ${k.args.length} != ${m.args.length}`);
    const ipa = manifest.provenance.sources.find((s) => s.kind === 'ipa' && s.sha256 === prov.source.ipaSha256);
    if (!ipa) sem(`${m.id}: provenance IPA ${prov.source.ipaSha256} is not declared in provenance.sources`);
    if (['SEMANTICALLY_VERIFIED'].includes(m.status) && prov.kat.length === 0) sem(`${m.id}: SEMANTICALLY_VERIFIED requires known-answer tests`);
    if (m.status === 'SEMANTICALLY_VERIFIED' && prov.reference.kind === 'none') sem(`${m.id}: SEMANTICALLY_VERIFIED requires a reference`);
    provenance.set(m.id, prov);
  }
  const capIds = new Set();
  for (const c of manifest.capabilities) {
    if (capIds.has(c.id)) sem(`duplicate capability ${c.id}`);
    capIds.add(c.id);
    if (c.required && c.resolution.length === 1 && c.resolution[0] === 'unavailable') sem(`${c.id}: required capability cannot resolve only to unavailable`);
  }
  for (const l of manifest.package.licenses) if (l.file) need(l.file, null, `license ${l.component}`);
  for (const p of manifest.provenance.patches) {
    need(p.path, 'provenance/', 'patch');
    if (files.get(p.path).sha256 !== p.sha256) throw new IpwaError(E.HASH_MISMATCH, `patch ${p.path}: sha256 mismatch`);
  }
  if (manifest.native) {
    const prefix = manifest.native.path.endsWith('/') ? manifest.native.path : manifest.native.path + '/';
    if (!prefix.startsWith('native/')) sem('native.path must be under native/');
    if (![...files.keys()].some((p) => p.startsWith(prefix))) sem(`native.path ${prefix} is empty`);
    if (manifest.native.status === 'HARDWARE_VALIDATED' && manifest.native.evidence !== 'DEMONSTRATED') sem('HARDWARE_VALIDATED requires DEMONSTRATED evidence');
  }
  const evPrefix = manifest.evidence.path.endsWith('/') ? manifest.evidence.path : manifest.evidence.path + '/';
  if (!evPrefix.startsWith('evidence/')) sem('evidence.path must be under evidence/');
  return { manifest, integrity, provenance, warnings };
}
