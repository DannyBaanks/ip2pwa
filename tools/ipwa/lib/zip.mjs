// IPWA container = a ZIP file restricted to a strict, deterministic profile.
//
// Writer: entries sorted by UTF-8 bytes, fixed DOS timestamp (1980-01-01 00:00),
// no extra fields, no comments, no directory entries, regular-file mode 0644,
// UTF-8 flag set, DEFLATE (raw) or STORE, no data descriptors, no ZIP64.
//
// Reader: accepts ONLY that profile. Everything else (encryption, data descriptors,
// ZIP64, extra fields, comments, prepended/trailing bytes, gaps or overlaps between
// entries, local/central mismatches, symlinks, directories, traversal, duplicates,
// case/Unicode collisions, size/ratio limits, CRC errors) is rejected with a typed error.
import zlib from 'node:zlib';
import { IpwaError, IPWA_ERRORS as E } from '../../../ipwa/runtime/errors.js';

export const LIMITS = Object.freeze({
  maxArchiveBytes: 256 * 1024 * 1024,
  maxEntries: 4096,
  maxEntryBytes: 64 * 1024 * 1024,
  maxTotalBytes: 512 * 1024 * 1024,
  // ratio check only applies to entries whose uncompressed size exceeds ratioFloorBytes;
  // the hard guarantees are the absolute limits + bounded inflate + exact-size check.
  maxRatio: 500,
  ratioFloorBytes: 1024 * 1024,
  maxPathBytes: 240,
  maxDepth: 16,
});

export const TOP_LEVEL = Object.freeze(['manifest.json', 'integrity.sha256', 'web', 'wasm', 'native', 'contracts', 'resources', 'provenance', 'evidence']);

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();
export function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

const utf8 = new TextEncoder();
const utf8Fatal = new TextDecoder('utf-8', { fatal: true });

/** Validate a package-relative path. Returns the path or throws IPWA_E_PATH. */
export function checkPath(name, limits = LIMITS) {
  const bad = (why) => { throw new IpwaError(E.PATH, `illegal entry path ${JSON.stringify(name)}: ${why}`); };
  if (typeof name !== 'string' || name.length === 0) bad('empty');
  if (utf8.encode(name).length > limits.maxPathBytes) bad('too long');
  if (name !== name.normalize('NFC')) bad('not Unicode NFC');
  if (/[\u0000-\u001f\u007f\\:*?"<>|]/.test(name)) bad('forbidden character');
  if (name.startsWith('/')) bad('absolute');
  if (/^[A-Za-z]:/.test(name)) bad('drive letter');
  if (name.endsWith('/')) bad('directory entries are not allowed');
  const segs = name.split('/');
  if (segs.length > limits.maxDepth) bad('too deep');
  for (const s of segs) {
    if (s === '' || s === '.' || s === '..') bad('empty, "." or ".." segment');
    if (s.endsWith(' ') || s.endsWith('.')) bad('segment ends with space or dot');
  }
  if (segs.length === 1 && !['manifest.json', 'integrity.sha256'].includes(name)) bad('only manifest.json and integrity.sha256 may live at the root');
  if (!TOP_LEVEL.includes(segs[0])) bad(`top-level "${segs[0]}" not in the IPWA layout`);
  return name;
}

const byteCompare = (a, b) => Buffer.compare(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8'));
export const sortPaths = (paths) => [...paths].sort(byteCompare);

/**
 * Deterministic writer. files: Map<string, Buffer>. Returns a Buffer.
 * store=true disables compression (output independent of the zlib version).
 */
export function writeZip(files, { store = false } = {}) {
  const names = sortPaths(files.keys());
  const seen = new Set();
  for (const n of names) {
    checkPath(n);
    const k = n.toLowerCase();
    if (seen.has(k)) throw new IpwaError(E.DUPLICATE, `case-insensitive duplicate ${n}`);
    seen.add(k);
  }
  const locals = [];
  const centrals = [];
  let offset = 0;
  for (const name of names) {
    const data = files.get(name);
    const nameBuf = Buffer.from(name, 'utf8');
    const crc = crc32(data);
    let method = 0;
    let body = data;
    if (!store && data.length > 0) {
      const d = zlib.deflateRawSync(data, { level: 9, memLevel: 9, strategy: zlib.constants.Z_DEFAULT_STRATEGY });
      if (d.length < data.length) { method = 8; body = d; }
    }
    const lh = Buffer.alloc(30);
    lh.writeUInt32LE(0x04034b50, 0);
    lh.writeUInt16LE(20, 4); // version needed
    lh.writeUInt16LE(0x0800, 6); // UTF-8
    lh.writeUInt16LE(method, 8);
    lh.writeUInt16LE(0, 10); // time 00:00:00
    lh.writeUInt16LE(0x21, 12); // date 1980-01-01
    lh.writeUInt32LE(crc, 14);
    lh.writeUInt32LE(body.length, 18);
    lh.writeUInt32LE(data.length, 22);
    lh.writeUInt16LE(nameBuf.length, 26);
    lh.writeUInt16LE(0, 28);
    locals.push(lh, nameBuf, body);
    const ch = Buffer.alloc(46);
    ch.writeUInt32LE(0x02014b50, 0);
    ch.writeUInt16LE((3 << 8) | 20, 4); // made by: Unix, 2.0
    ch.writeUInt16LE(20, 6);
    ch.writeUInt16LE(0x0800, 8);
    ch.writeUInt16LE(method, 10);
    ch.writeUInt16LE(0, 12);
    ch.writeUInt16LE(0x21, 14);
    ch.writeUInt32LE(crc, 16);
    ch.writeUInt32LE(body.length, 20);
    ch.writeUInt32LE(data.length, 24);
    ch.writeUInt16LE(nameBuf.length, 28);
    ch.writeUInt16LE(0, 30); // extra
    ch.writeUInt16LE(0, 32); // comment
    ch.writeUInt16LE(0, 34); // disk
    ch.writeUInt16LE(0, 36); // internal attrs
    ch.writeUInt32LE((0o100644 << 16) >>> 0, 38);
    ch.writeUInt32LE(offset, 42);
    centrals.push(ch, nameBuf);
    offset += 30 + nameBuf.length + body.length;
  }
  const cd = Buffer.concat(centrals);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(names.length, 8);
  eocd.writeUInt16LE(names.length, 10);
  eocd.writeUInt32LE(cd.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);
  if (offset > 0xfffffffe || names.length > 0xfffe) throw new IpwaError(E.LIMIT, 'archive needs ZIP64, which the IPWA profile forbids');
  return Buffer.concat([...locals, cd, eocd]);
}

/**
 * Strict reader. Returns Map<string, Buffer> (insertion order = archive order).
 */
export function readZip(buf, limits = LIMITS) {
  const malformed = (m) => { throw new IpwaError(E.ZIP_MALFORMED, m); };
  const unsupported = (m) => { throw new IpwaError(E.ZIP_UNSUPPORTED, m); };
  if (!Buffer.isBuffer(buf)) buf = Buffer.from(buf);
  if (buf.length > limits.maxArchiveBytes) throw new IpwaError(E.LIMIT, `archive larger than ${limits.maxArchiveBytes} bytes`);
  if (buf.length < 22) malformed('too small to be a zip');
  // The profile forbids archive comments, so the EOCD must be the last 22 bytes.
  const eo = buf.length - 22;
  if (buf.readUInt32LE(eo) !== 0x06054b50) {
    const idx = buf.lastIndexOf(Buffer.from([0x50, 0x4b, 0x05, 0x06]));
    if (idx >= 0) malformed('trailing bytes or archive comment after end-of-central-directory');
    malformed('end-of-central-directory not found');
  }
  const disk = buf.readUInt16LE(eo + 4);
  const cdDisk = buf.readUInt16LE(eo + 6);
  const nDisk = buf.readUInt16LE(eo + 8);
  const n = buf.readUInt16LE(eo + 10);
  const cdSize = buf.readUInt32LE(eo + 12);
  const cdOff = buf.readUInt32LE(eo + 16);
  const commentLen = buf.readUInt16LE(eo + 20);
  if (n === 0xffff || cdSize === 0xffffffff || cdOff === 0xffffffff) unsupported('ZIP64 is not part of the IPWA profile');
  if (disk !== 0 || cdDisk !== 0 || nDisk !== n) unsupported('multi-disk archives are not supported');
  if (commentLen !== 0) malformed('archive comment not allowed');
  if (n > limits.maxEntries) throw new IpwaError(E.LIMIT, `more than ${limits.maxEntries} entries`);
  if (cdOff + cdSize !== eo) malformed('central directory does not end at EOCD (gap or overlap)');
  if (cdOff > buf.length) malformed('central directory offset out of range');

  const entries = [];
  let p = cdOff;
  for (let i = 0; i < n; i++) {
    if (p + 46 > eo || buf.readUInt32LE(p) !== 0x02014b50) malformed(`bad central header #${i}`);
    const madeBy = buf.readUInt16LE(p + 4);
    const flags = buf.readUInt16LE(p + 8);
    const method = buf.readUInt16LE(p + 10);
    const crc = buf.readUInt32LE(p + 16);
    const csize = buf.readUInt32LE(p + 20);
    const usize = buf.readUInt32LE(p + 24);
    const nlen = buf.readUInt16LE(p + 28);
    const xlen = buf.readUInt16LE(p + 30);
    const clen = buf.readUInt16LE(p + 32);
    const diskStart = buf.readUInt16LE(p + 34);
    const extAttr = buf.readUInt32LE(p + 38);
    const lho = buf.readUInt32LE(p + 42);
    if (p + 46 + nlen + xlen + clen > eo) malformed(`central header #${i} overruns`);
    const rawName = buf.subarray(p + 46, p + 46 + nlen);
    let name;
    try { name = utf8Fatal.decode(rawName); } catch { throw new IpwaError(E.PATH, `entry #${i}: name is not valid UTF-8`); }
    if (flags & 0x0001) unsupported(`${name}: encrypted entries are not allowed`);
    if (flags & 0x0008) unsupported(`${name}: data descriptors are not part of the profile`);
    if (flags & ~0x0800) unsupported(`${name}: unsupported general-purpose flags 0x${flags.toString(16)}`);
    if (!(flags & 0x0800) && /[^\x20-\x7e]/.test(name)) malformed(`${name}: non-ASCII name without UTF-8 flag`);
    if (method !== 0 && method !== 8) unsupported(`${name}: compression method ${method}`);
    if (xlen !== 0 || clen !== 0) unsupported(`${name}: extra fields / entry comments are not allowed`);
    if (diskStart !== 0) unsupported(`${name}: multi-disk`);
    const host = madeBy >> 8;
    const mode = extAttr >>> 16;
    if (host === 3) {
      const type = mode & 0o170000;
      if (type === 0o120000) throw new IpwaError(E.SYMLINK, `${name}: symbolic links are not allowed`);
      if (type === 0o040000) throw new IpwaError(E.PATH, `${name}: directory entries are not allowed`);
      if (type !== 0o100000) unsupported(`${name}: not a regular file (mode ${mode.toString(8)})`);
    } else if (host !== 0) {
      unsupported(`${name}: unsupported host system ${host}`);
    } else if (extAttr & 0x10) {
      throw new IpwaError(E.PATH, `${name}: DOS directory attribute`);
    }
    checkPath(name, limits);
    if (method === 0 && csize !== usize) malformed(`${name}: stored entry with csize != usize`);
    if (usize > limits.maxEntryBytes) throw new IpwaError(E.LIMIT, `${name}: ${usize} bytes exceeds per-entry limit`);
    entries.push({ name, flags, method, crc, csize, usize, lho, nlen });
    p += 46 + nlen + xlen + clen;
  }
  if (p !== eo) malformed('central directory size mismatch');

  // duplicates: exact, case-insensitive and Unicode-compatibility collisions
  const exact = new Set();
  const folded = new Map();
  for (const e of entries) {
    if (exact.has(e.name)) throw new IpwaError(E.DUPLICATE, `duplicate entry ${e.name}`);
    exact.add(e.name);
    const k = e.name.normalize('NFKC').toLowerCase();
    if (folded.has(k)) throw new IpwaError(E.DUPLICATE, `colliding entries ${folded.get(k)} / ${e.name}`);
    folded.set(k, e.name);
  }

  // Layout must be exactly: local entries back to back from offset 0, then CD.
  const byOffset = [...entries].sort((a, b) => a.lho - b.lho);
  let expect = 0;
  let total = 0;
  const out = new Map();
  for (const e of byOffset) {
    if (e.lho !== expect) malformed(`${e.name}: local header at ${e.lho}, expected ${expect} (prepended data, gap or overlapping entries)`);
    const q = e.lho;
    if (q + 30 > cdOff || buf.readUInt32LE(q) !== 0x04034b50) malformed(`${e.name}: bad local header`);
    const lflags = buf.readUInt16LE(q + 6);
    const lmethod = buf.readUInt16LE(q + 8);
    const lcrc = buf.readUInt32LE(q + 14);
    const lcsize = buf.readUInt32LE(q + 18);
    const lusize = buf.readUInt32LE(q + 22);
    const lnlen = buf.readUInt16LE(q + 26);
    const lxlen = buf.readUInt16LE(q + 28);
    if (lxlen !== 0) unsupported(`${e.name}: local extra field`);
    if (lnlen !== e.nlen || lflags !== e.flags || lmethod !== e.method || lcrc !== e.crc || lcsize !== e.csize || lusize !== e.usize) {
      malformed(`${e.name}: local header disagrees with central directory`);
    }
    const lname = buf.subarray(q + 30, q + 30 + lnlen).toString('utf8');
    if (lname !== e.name) malformed(`${e.name}: local name differs (${JSON.stringify(lname)})`);
    const ds = q + 30 + lnlen;
    const de = ds + e.csize;
    if (de > cdOff) malformed(`${e.name}: data overruns into central directory`);
    total += e.usize;
    if (total > limits.maxTotalBytes) throw new IpwaError(E.LIMIT, `total uncompressed size exceeds ${limits.maxTotalBytes}`);
    if (e.usize > limits.ratioFloorBytes && e.csize > 0 && e.usize / e.csize > limits.maxRatio) {
      throw new IpwaError(E.BOMB, `${e.name}: compression ratio ${(e.usize / e.csize).toFixed(0)} exceeds ${limits.maxRatio}`);
    }
    if (e.usize > 0 && e.csize === 0) throw new IpwaError(E.BOMB, `${e.name}: non-empty entry with empty payload`);
    const raw = buf.subarray(ds, de);
    let data;
    if (e.method === 0) {
      data = Buffer.from(raw);
    } else {
      try {
        // bounded: inflate can never allocate more than the declared size (+1 to detect overrun)
        data = zlib.inflateRawSync(raw, { maxOutputLength: Math.max(1, e.usize + 1), finishFlush: zlib.constants.Z_SYNC_FLUSH });
      } catch (err) {
        if (err && (err.code === 'ERR_BUFFER_TOO_LARGE' || err instanceof RangeError)) {
          throw new IpwaError(E.BOMB, `${e.name}: inflates beyond its declared ${e.usize} bytes`);
        }
        malformed(`${e.name}: deflate stream error: ${err.message}`);
      }
    }
    if (data.length !== e.usize) {
      throw new IpwaError(data.length > e.usize ? E.BOMB : E.ZIP_MALFORMED, `${e.name}: inflated to ${data.length} bytes, header says ${e.usize}`);
    }
    if (crc32(data) !== e.crc) throw new IpwaError(E.CRC, `${e.name}: CRC-32 mismatch`);
    out.set(e.name, data);
    expect = de;
  }
  if (expect !== cdOff) malformed('unreferenced bytes between last entry and central directory');
  return out;
}
