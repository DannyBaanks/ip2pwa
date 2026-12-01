#!/usr/bin/env node
// Development/browser host for an .ipwa package.
//
//   node tools/ipwa/serve.mjs <pkg.ipwa> [--host 0.0.0.0] [--port 8080] [--expect <digest>]
//
// The package is fully verified (container, manifest, integrity) before the socket opens,
// then served from memory: only entries of the verified archive exist; nothing is read
// from disk afterwards. Same CSP policy as the Swift scheme handler. There is no native
// bridge here: the runtime will report host=browser and resolve native strategies as
// unavailable (nothing is mocked).
import http from 'node:http';
import fs from 'node:fs';
import { openPackage } from './lib/package.mjs';

const argv = process.argv.slice(2);
const opt = (k, d) => { const i = argv.indexOf(k); if (i < 0) return d; const v = argv[i + 1]; argv.splice(i, 2); return v; };
const host = opt('--host', '0.0.0.0');
const port = Number(opt('--port', '8080'));
const expectDigest = opt('--expect');
const file = argv[0];
if (!file) { console.error('usage: serve.mjs <pkg.ipwa> [--host h] [--port p] [--expect digest]'); process.exit(2); }

let pkg;
try {
  pkg = openPackage(fs.readFileSync(file), { expectDigest });
} catch (e) {
  console.error(`refusing to serve: ${e.message}`);
  process.exit(1);
}

const TYPES = {
  html: 'text/html; charset=utf-8', js: 'text/javascript; charset=utf-8', mjs: 'text/javascript; charset=utf-8', css: 'text/css; charset=utf-8',
  json: 'application/json; charset=utf-8', webmanifest: 'application/manifest+json', wasm: 'application/wasm', svg: 'image/svg+xml',
  png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', pdf: 'application/pdf', txt: 'text/plain; charset=utf-8', md: 'text/plain; charset=utf-8',
  sha256: 'text/plain; charset=utf-8', swift: 'text/plain; charset=utf-8', patch: 'text/plain; charset=utf-8',
};
const net = pkg.manifest.web.network;
const CSP = [
  "default-src 'self'",
  "script-src 'self' 'wasm-unsafe-eval'",
  "style-src 'self' 'unsafe-inline'",
  `img-src 'self' blob: data: ${net.img.join(' ')}`,
  "media-src 'self' blob:",
  `connect-src 'self' ${net.connect.join(' ')}`,
  "worker-src 'self' blob:",
  "object-src 'none'",
  "base-uri 'self'",
  "form-action 'none'",
  "frame-src 'none'",
].join('; ');

const server = http.createServer((req, res) => {
  if (req.method !== 'GET' && req.method !== 'HEAD') { res.writeHead(405, { Allow: 'GET, HEAD' }); return res.end(); }
  let p;
  try { p = decodeURIComponent(new URL(req.url, 'http://x').pathname); } catch { res.writeHead(400); return res.end(); }
  if (p === '/') { res.writeHead(302, { Location: `/${pkg.manifest.web.entry}` }); return res.end(); }
  if (p.endsWith('/')) p += 'index.html';
  const rel = p.slice(1);
  const data = pkg.files.get(rel); // lookup in the verified map only: no filesystem, no traversal
  if (!data) { res.writeHead(404, { 'Content-Type': 'text/plain' }); return res.end('not in package\n'); }
  const ext = rel.split('.').pop().toLowerCase();
  res.writeHead(200, {
    'Content-Type': TYPES[ext] || 'application/octet-stream',
    'Content-Length': data.length,
    'Content-Security-Policy': CSP,
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'no-referrer',
    'Cache-Control': 'no-cache',
    'X-IPWA-Digest': pkg.digest,
  });
  res.end(req.method === 'HEAD' ? undefined : data);
});
server.listen(port, host, () => {
  console.log(`IPWA host: ${pkg.manifest.package.name} ${pkg.manifest.package.version}`);
  console.log(`  digest ${pkg.digest}`);
  console.log(`  http://${host}:${port}/  →  /${pkg.manifest.web.entry}`);
  console.log(`  panel: /web/ipwa-runtime/panel.html`);
});
