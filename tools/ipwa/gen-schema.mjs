#!/usr/bin/env node
// Writes docs/ipwa/manifest.schema.json and docs/ipwa/provenance.schema.json from the
// normative objects in ipwa/runtime/manifest-schema.js.  --check: fail if they drift.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { MANIFEST_SCHEMA, PROVENANCE_SCHEMA } from '../../ipwa/runtime/manifest-schema.js';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const out = [
  ['docs/ipwa/manifest.schema.json', MANIFEST_SCHEMA],
  ['docs/ipwa/provenance.schema.json', PROVENANCE_SCHEMA],
];
let drift = 0;
for (const [rel, obj] of out) {
  const text = JSON.stringify(obj, null, 2) + '\n';
  const p = path.join(root, rel);
  if (process.argv.includes('--check')) {
    if (!fs.existsSync(p) || fs.readFileSync(p, 'utf8') !== text) { console.error(`drift: ${rel}`); drift++; }
  } else {
    fs.mkdirSync(path.dirname(p), { recursive: true });
    fs.writeFileSync(p, text);
    console.log(`wrote ${rel}`);
  }
}
process.exit(drift ? 1 : 0);
