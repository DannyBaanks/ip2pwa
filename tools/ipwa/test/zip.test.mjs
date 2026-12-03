import test from 'node:test';
import assert from 'node:assert/strict';
import zlib from 'node:zlib';
import { readZip, writeZip, checkPath } from '../lib/zip.mjs';
import { craftZip } from './helpers.mjs';

const code = (fn) => { try { fn(); } catch (e) { return e.code; } return 'NO_ERROR'; };
const ok = { name: 'manifest.json', data: '{}' };

test('writer is deterministic and the reader round-trips', () => {
  const files = new Map([['web/b.js', Buffer.from('b'.repeat(500))], ['manifest.json', Buffer.from('{}')], ['web/a.html', Buffer.from('<p>')]]);
  const z1 = writeZip(files);
  const z2 = writeZip(new Map([...files].reverse()));
  assert.deepEqual(z1, z2, 'insertion order must not matter');
  const back = readZip(z1);
  assert.deepEqual([...back.keys()], ['manifest.json', 'web/a.html', 'web/b.js']);
  assert.equal(back.get('web/b.js').toString(), 'b'.repeat(500));
  assert.deepEqual(readZip(writeZip(files, { store: true })).get('web/b.js'), files.get('web/b.js'));
});

test('craftZip baseline is accepted (so negatives below test one thing each)', () => {
  assert.equal(readZip(craftZip([ok, { name: 'web/x.js', data: 'x', method: 8 }])).size, 2);
});

const NEG = [
  ['path traversal ../', [{ name: 'web/../../etc/passwd', data: 'x' }], 'IPWA_E_PATH'],
  ['absolute path', [{ name: '/etc/passwd', data: 'x' }], 'IPWA_E_PATH'],
  ['backslash', [{ name: 'web\\..\\x', data: 'x' }], 'IPWA_E_PATH'],
  ['drive letter', [{ name: 'C:/x', data: 'x' }], 'IPWA_E_PATH'],
  ['NUL in name', [{ name: 'web/a\u0000.js', data: 'x' }], 'IPWA_E_PATH'],
  ['not NFC', [{ name: 'web/cafe\u0301.js', data: 'x' }], 'IPWA_E_PATH'],
  ['top-level outside layout', [{ name: 'evil/x', data: 'x' }], 'IPWA_E_PATH'],
  ['root file other than manifest/integrity', [{ name: 'run.sh', data: 'x' }], 'IPWA_E_PATH'],
  ['directory entry', [{ name: 'web/', data: '' }], 'IPWA_E_PATH'],
  ['duplicate entry', [ok, { name: 'manifest.json', data: '{}' }], 'IPWA_E_DUPLICATE'],
  ['case-insensitive collision', [{ name: 'web/A.js', data: '1' }, { name: 'web/a.js', data: '2' }], 'IPWA_E_DUPLICATE'],
  ['NFKC collision (fullwidth)', [{ name: 'web/a.js', data: '1' }, { name: 'web/\uff41.js', data: '2' }], 'IPWA_E_DUPLICATE'],
  ['symlink (unix mode 120777)', [{ name: 'web/link', data: '/etc/passwd', extAttr: (0o120777 << 16) >>> 0 }], 'IPWA_E_SYMLINK'],
  ['unix directory mode', [{ name: 'web/d', data: '', extAttr: (0o040755 << 16) >>> 0 }], 'IPWA_E_PATH'],
  ['encrypted flag', [{ name: 'web/x', data: 'x', flags: 0x0801 }], 'IPWA_E_ZIP_UNSUPPORTED'],
  ['data descriptor flag', [{ name: 'web/x', data: 'x', flags: 0x0808 }], 'IPWA_E_ZIP_UNSUPPORTED'],
  ['bzip2 method', [{ name: 'web/x', data: 'x', method: 12 }], 'IPWA_E_ZIP_UNSUPPORTED'],
  ['extra field', [{ name: 'web/x', data: 'x', extra: 'UT\u0005\u0000\u0001abcd' }], 'IPWA_E_ZIP_UNSUPPORTED'],
  ['local/central name mismatch', [{ name: 'web/x.js', lname: 'web/y.js', data: 'x' }], 'IPWA_E_ZIP_MALFORMED'],
  ['CRC mismatch', [{ name: 'web/x', data: 'hello', crc: 1234 }], 'IPWA_E_CRC'],
  ['inflates beyond declared size (bomb)', [{ name: 'web/x', data: 'A'.repeat(100000), method: 8, usize: 10 }], 'IPWA_E_BOMB'],
  ['declared size larger than inflated', [{ name: 'web/x', data: 'abc', method: 8, usize: 10 }], 'IPWA_E_ZIP_MALFORMED'],
  ['stored with csize != usize', [{ name: 'web/x', data: 'abc', usize: 5 }], 'IPWA_E_ZIP_MALFORMED'],
];
for (const [label, entries, want] of NEG) {
  test(`reject: ${label}`, () => assert.equal(code(() => readZip(craftZip(entries))), want));
}

test('reject: high-ratio entry (4 MiB of zeros)', () => {
  const data = Buffer.alloc(4 * 1024 * 1024);
  assert.equal(code(() => readZip(craftZip([{ name: 'web/z.bin', data, method: 8 }]))), 'IPWA_E_BOMB');
});

test('reject: absolute size limits are enforced before inflating', () => {
  const body = zlib.deflateRawSync(Buffer.from('x'));
  assert.equal(code(() => readZip(craftZip([{ name: 'web/x', data: 'x', body, method: 8, usize: 65 * 1024 * 1024 }]))), 'IPWA_E_LIMIT');
});

test('reject: overlapping entries (two central records → one local record)', () => {
  const z = craftZip([{ name: 'web/a', data: 'same' }, { name: 'web/b', data: 'same', offset: 0, skipLocal: true }]);
  assert.equal(code(() => readZip(z)), 'IPWA_E_ZIP_MALFORMED');
});

test('reject: prepended bytes (e.g. a script stub before the zip)', () => {
  assert.equal(code(() => readZip(craftZip([ok], { prefix: Buffer.from('#!/bin/sh\n') }))), 'IPWA_E_ZIP_MALFORMED');
});

test('reject: trailing bytes and archive comments', () => {
  assert.equal(code(() => readZip(craftZip([ok], { trailer: Buffer.from('junk') }))), 'IPWA_E_ZIP_MALFORMED');
  assert.equal(code(() => readZip(craftZip([ok], { comment: 'hi' }))), 'IPWA_E_ZIP_MALFORMED');
});

test('reject: ZIP64 markers', () => {
  assert.equal(code(() => readZip(craftZip([ok], { eocdOverride: { n: 0xffff } }))), 'IPWA_E_ZIP_UNSUPPORTED');
});

test('reject: truncated / garbage input', () => {
  assert.equal(code(() => readZip(Buffer.from('PK'))), 'IPWA_E_ZIP_MALFORMED');
  assert.equal(code(() => readZip(Buffer.alloc(100, 7))), 'IPWA_E_ZIP_MALFORMED');
  const z = writeZip(new Map([['manifest.json', Buffer.from('{}')]]));
  assert.equal(code(() => readZip(z.subarray(0, z.length - 5))), 'IPWA_E_ZIP_MALFORMED');
});

test('checkPath accepts the layout and rejects the rest', () => {
  for (const p of ['manifest.json', 'integrity.sha256', 'web/index.html', 'wasm/a.b.wasm', 'native/ios/Sources/A.swift', 'provenance/patches/0001-x.patch']) assert.equal(checkPath(p), p);
  for (const p of ['', 'web//a', 'web/./a', 'web/a ', 'web/a.', 'web/a:b', 'Web/x']) assert.notEqual(code(() => checkPath(p)), 'NO_ERROR', p);
});
