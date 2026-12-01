// Test helpers: a raw ZIP crafter (to build archives the IPWA writer would never emit),
// tiny hand-assembled wasm modules, a synthetic package and a bridge TEST DOUBLE.
// None of this is packaged; the test double is never presented as native access.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { crc32 } from '../lib/zip.mjs';
import { sha256 } from '../lib/package.mjs';
import { canonicalJSON } from '../../../ipwa/runtime/strict-json.js';

/** entries: [{name, data, method?, flags?, extAttr?, madeBy?, usize?, csize?, crc?, offset?, lname?, extra?}] */
export function craftZip(entries, { comment = '', prefix = Buffer.alloc(0), trailer = Buffer.alloc(0), eocdOverride = {} } = {}) {
  const locals = [];
  const cds = [];
  let off = prefix.length;
  const offsets = [];
  for (const e of entries) {
    const data = Buffer.from(e.data ?? '');
    const method = e.method ?? 0;
    const body = e.body ?? (method === 8 ? zlib.deflateRawSync(data) : data);
    const name = Buffer.from(e.name, 'utf8');
    const lname = Buffer.from(e.lname ?? e.name, 'utf8');
    const extra = Buffer.from(e.extra ?? '');
    const crc = e.crc ?? crc32(data);
    const usize = e.usize ?? data.length;
    const csize = e.csize ?? body.length;
    const flags = e.flags ?? 0x0800;
    const lh = Buffer.alloc(30);
    lh.writeUInt32LE(0x04034b50, 0); lh.writeUInt16LE(20, 4); lh.writeUInt16LE(e.lflags ?? flags, 6); lh.writeUInt16LE(method, 8);
    lh.writeUInt16LE(0, 10); lh.writeUInt16LE(0x21, 12); lh.writeUInt32LE(crc, 14); lh.writeUInt32LE(csize, 18); lh.writeUInt32LE(usize, 22);
    lh.writeUInt16LE(lname.length, 26); lh.writeUInt16LE(e.lextra ? e.lextra.length : 0, 28);
    const localOffset = e.offset ?? off;
    offsets.push(localOffset);
    if (!e.skipLocal) { locals.push(lh, lname, Buffer.from(e.lextra ?? ''), body); off += 30 + lname.length + (e.lextra ? e.lextra.length : 0) + body.length; }
    const ch = Buffer.alloc(46);
    ch.writeUInt32LE(0x02014b50, 0); ch.writeUInt16LE(e.madeBy ?? ((3 << 8) | 20), 4); ch.writeUInt16LE(20, 6); ch.writeUInt16LE(flags, 8);
    ch.writeUInt16LE(method, 10); ch.writeUInt16LE(0, 12); ch.writeUInt16LE(0x21, 14); ch.writeUInt32LE(crc, 16); ch.writeUInt32LE(csize, 20);
    ch.writeUInt32LE(usize, 24); ch.writeUInt16LE(name.length, 28); ch.writeUInt16LE(extra.length, 30); ch.writeUInt16LE(0, 32);
    ch.writeUInt16LE(0, 34); ch.writeUInt16LE(0, 36); ch.writeUInt32LE((e.extAttr ?? (0o100644 << 16)) >>> 0, 38); ch.writeUInt32LE(localOffset, 42);
    cds.push(ch, name, extra);
  }
  const cd = Buffer.concat(cds);
  const c = Buffer.from(comment);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4); eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(eocdOverride.n ?? entries.length, 8); eocd.writeUInt16LE(eocdOverride.n ?? entries.length, 10);
  eocd.writeUInt32LE(cd.length, 12); eocd.writeUInt32LE(eocdOverride.cdOff ?? off, 16); eocd.writeUInt16LE(c.length, 20);
  return Buffer.concat([prefix, ...locals, cd, eocd, c, trailer]);
}

// (i64,i64,i64)->i64 modules. body bytes after "locals" count.
const wasmModule = (body) => {
  const code = Buffer.from([0x00, ...body, 0x0b]);
  const fn = Buffer.from([code.length, ...code]);
  const codeSec = Buffer.from([0x01, ...fn]);
  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x08, 0x01, 0x60, 0x03, 0x7e, 0x7e, 0x7e, 0x01, 0x7e,
    0x03, 0x02, 0x01, 0x00,
    0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00,
    0x0a, codeSec.length, ...codeSec,
  ]);
};
export const WASM_ADD = wasmModule([0x20, 0x00, 0x20, 0x01, 0x7c]); // a + b
export const WASM_SUB = wasmModule([0x20, 0x00, 0x20, 0x01, 0x7d]); // a - b (the "wrong wasm")
export const WASM_LOOP = wasmModule([0x03, 0x40, 0x0c, 0x00, 0x0b, 0x42, 0x00]); // loop br 0 end; i64.const 0
export const WASM_IMPORT = Buffer.from([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
  0x01, 0x04, 0x01, 0x60, 0x00, 0x00,
  0x02, 0x09, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x01, 0x66, 0x00, 0x00,
]);

export const tmpdir = (tag) => fs.mkdtempSync(path.join(os.tmpdir(), `ipwa-${tag}-`));

export const IPA_SHA = 'a'.repeat(64);
/** Writes a minimal valid package staging dir. Returns {dir, manifest, write(path, data)} */
export function stagePackage({ wasm = WASM_ADD, status = 'SEMANTICALLY_VERIFIED', kat = [{ args: ['2', '3'], expect: '5' }, { args: ['-1', '1'], expect: '0' }], mutate = (m) => m, extra = {} } = {}) {
  const dir = tmpdir('stage');
  const write = (rel, data) => { const p = path.join(dir, ...rel.split('/')); fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, data); };
  write('web/index.html', '<!doctype html><title>t</title>');
  write('wasm/t.add.wasm', wasm);
  write('provenance/t.add.translate.json', '{}\n');
  write('provenance/t.add.json', canonicalJSON({
    schema: 'ipwa.provenance.v0.1', module: 't.add',
    source: { ipaSha256: IPA_SHA, binary: 'Payload/T.app/T', symbol: 'add', vaddr: '100000000', section: '__TEXT.__text' },
    translation: { tool: 'ip2pwa', commit: 'b'.repeat(40), translateJson: 'provenance/t.add.translate.json' },
    reference: { kind: 'source-transcription', description: 'a + b' },
    kat,
  }));
  write('contracts/bridge.v1.json', fs.readFileSync(new URL('../../../ipwa/contracts/bridge.v1.json', import.meta.url)));
  write('evidence/README.md', 'e\n');
  for (const [k, v] of Object.entries(extra)) write(k, v);
  const manifest = mutate({
    format: 'ipwa', formatVersion: '0.1.0',
    package: { id: 'io.example.test', name: 'T', version: '1.0.0', licenses: [] },
    runtime: { min: '0.1.0', bridge: 'ipwa.bridge.v1' },
    web: { root: 'web/', entry: 'web/index.html', remoteContent: 'deny', network: { connect: [], img: [] } },
    wasm: [{ id: 't.add', path: 'wasm/t.add.wasm', sha256: sha256(wasm), size: wasm.length, abi: 'ip2pwa.run3.i64.v0', export: 'run', args: [{ name: 'a', type: 'i64' }, { name: 'b', type: 'i64' }], returns: { type: 'i64' }, status, provenance: 'provenance/t.add.json' }],
    capabilities: [{ id: 'audio.playback', version: 1, required: true, resolution: ['swift-adapted', 'web'] }],
    native: null,
    provenance: { sources: [{ kind: 'ipa', name: 'T.ipa', sha256: IPA_SHA, size: 1, signed: false, role: 'test' }], builder: { tool: 'ipwa', version: '0.1.0', translator: { repo: 'https://github.com/x/y', commit: 'b'.repeat(40), dirty: false, zig: '0.16.0' } }, patches: [] },
    evidence: { path: 'evidence', labels: ['DEMONSTRATED'] },
    integrity: { algorithm: 'sha256', file: 'integrity.sha256', scope: 'integrity-only-not-authenticity' },
  });
  write('manifest.json', typeof manifest === 'string' ? manifest : canonicalJSON(manifest));
  return { dir, manifest, write };
}

/** Bridge TEST DOUBLE. `script(msg)` returns the reply (or a never-resolving promise). */
export class TestDoubleTransport {
  constructor(script) { this.script = script; this.sent = []; this.listeners = []; }
  async send(msg) { this.sent.push(msg); return this.script(msg); }
  onEvent(fn) { this.listeners.push(fn); }
  fire(ev) { for (const l of this.listeners) l(ev); }
}

export const HELLO = (caps) => ({ protocol: 'ipwa.bridge.v1', host: { name: 'TestDouble', version: '0', platform: 'test-double' }, capabilities: caps });
