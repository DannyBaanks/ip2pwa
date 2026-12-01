#!/usr/bin/env node
// ipwa — IPWA v0.1 (experimental) packer / validator.
//
//   ipwa build   <staging-dir> -o <out.ipwa> [--store]
//   ipwa inspect <pkg.ipwa> [--json]
//   ipwa verify  <pkg.ipwa> [--expect <digest>] [--kat] [--json]
//   ipwa extract <pkg.ipwa> <dest-dir> [--expect <digest>]
//
// Exit codes: 0 ok · 1 verification failed · 2 usage · 3 I/O error.
// SHA-256 gives integrity, not authenticity: anyone can rebuild a consistent package.
// Pin the digest out of band (--expect) to detect substitution.
import fs from 'node:fs';
import { buildPackage, openPackage, extractPackage, runAllKats } from './lib/package.mjs';
import { RUNTIME_VERSION } from '../../ipwa/runtime/manifest-schema.js';

const argv = process.argv.slice(2);
const cmd = argv.shift();
const flag = (name) => { const i = argv.indexOf(name); if (i < 0) return false; argv.splice(i, 1); return true; };
const opt = (name) => { const i = argv.indexOf(name); if (i < 0) return undefined; const v = argv[i + 1]; argv.splice(i, 2); return v; };
const usage = () => { console.error('usage: ipwa build <staging> -o <out.ipwa> [--store] | inspect <pkg> [--json] | verify <pkg> [--expect <digest>] [--kat] [--json] | extract <pkg> <dest> [--expect <digest>]'); process.exit(2); };
const fail = (e) => {
  if (e && e.code && String(e.code).startsWith('IPWA_E_')) {
    console.error(`FAIL ${e.message}`);
    process.exit(1);
  }
  console.error(`ERROR ${e && e.stack || e}`);
  process.exit(3);
};
const read = (p) => { try { return fs.readFileSync(p); } catch (e) { console.error(`ERROR cannot read ${p}: ${e.message}`); process.exit(3); } };

function summary(pkg) {
  const m = pkg.manifest;
  const bytes = [...pkg.files.values()].reduce((a, b) => a + b.length, 0);
  return {
    format: `${m.format} ${m.formatVersion}`,
    package: `${m.package.id} ${m.package.version}`,
    name: m.package.name,
    digest: pkg.digest,
    fileSha256: pkg.fileSha256,
    entries: pkg.files.size,
    uncompressedBytes: bytes,
    entry: m.web.entry,
    wasm: m.wasm.map((w) => ({ id: w.id, path: w.path, status: w.status, role: w.role || null, sha256: w.sha256 })),
    capabilities: m.capabilities.map((c) => ({ id: c.id, v: c.version, required: c.required, resolution: c.resolution })),
    native: m.native,
    sources: m.provenance.sources,
    topLevel: Object.fromEntries([...pkg.files.keys()].reduce((acc, p) => { const t = p.split('/')[0]; acc.set(t, (acc.get(t) || 0) + 1); return acc; }, new Map())),
  };
}

try {
  if (cmd === 'build') {
    const out = opt('-o');
    const store = flag('--store');
    const dir = argv[0];
    if (!dir || !out) usage();
    const { zip, pkg } = buildPackage(dir, { store });
    fs.writeFileSync(out, zip);
    console.log(`built ${out}`);
    console.log(`  entries=${pkg.files.size} bytes=${zip.length}`);
    console.log(`  digest(sha256 of integrity.sha256)=${pkg.digest}`);
    console.log(`  file sha256=${pkg.fileSha256}`);
  } else if (cmd === 'inspect') {
    const json = flag('--json');
    if (!argv[0]) usage();
    const s = summary(openPackage(read(argv[0])));
    if (json) console.log(JSON.stringify(s, null, 2));
    else {
      console.log(`${s.name} — ${s.package}  (${s.format})`);
      console.log(`digest ${s.digest}`);
      console.log(`file   ${s.fileSha256}`);
      console.log(`entries ${s.entries}, ${s.uncompressedBytes} bytes uncompressed; layout ${JSON.stringify(s.topLevel)}`);
      console.log(`entry  ${s.entry}`);
      for (const w of s.wasm) console.log(`wasm   ${w.id.padEnd(34)} ${w.status.padEnd(22)} ${w.role || ''} ${w.path}`);
      for (const c of s.capabilities) console.log(`cap    ${(c.id + ' v' + c.v).padEnd(30)} ${c.required ? 'required' : 'optional'} → ${c.resolution.join(' > ')}`);
      console.log(`native ${s.native ? `${s.native.kind} ${s.native.status} (${s.native.evidence})` : 'none'}`);
      for (const src of s.sources) console.log(`source ${src.kind} ${src.repo || src.name} ${src.commit || src.sha256}`);
    }
  } else if (cmd === 'verify') {
    const expectDigest = opt('--expect');
    const kat = flag('--kat');
    const json = flag('--json');
    if (!argv[0]) usage();
    const pkg = openPackage(read(argv[0]), { expectDigest });
    const report = { ok: true, runtime: RUNTIME_VERSION, digest: pkg.digest, pinned: expectDigest !== undefined, entries: pkg.files.size, kat: null };
    if (kat) {
      report.kat = await runAllKats(pkg);
      report.ok = report.kat.every((k) => k.consistent);
    }
    if (json) console.log(JSON.stringify(report, null, 2));
    else {
      console.log(`OK container+manifest+integrity  digest=${pkg.digest}${expectDigest ? ' (pinned: match)' : ' (not pinned: integrity only, not authenticity)'}`);
      if (report.kat) {
        for (const k of report.kat) {
          const tag = k.consistent ? 'OK  ' : 'FAIL';
          const kt = k.kat ? `${k.kat.passed}/${k.kat.total}` : k.error;
          console.log(`${tag} kat ${k.id.padEnd(34)} declared=${k.declared.padEnd(22)} effective=${k.effective.padEnd(22)} ${kt}`);
          if (k.kat) for (const f of k.kat.failed.slice(0, 3)) console.log(`       ✗ run(${f.args.join(', ')}) = ${f.got} ≠ ${f.expect}${f.tag ? ` [${f.tag}]` : ''}`);
        }
      }
    }
    process.exit(report.ok ? 0 : 1);
  } else if (cmd === 'extract') {
    const expectDigest = opt('--expect');
    if (argv.length !== 2) usage();
    const pkg = extractPackage(read(argv[0]), argv[1], { expectDigest });
    console.log(`extracted ${pkg.files.size} entries to ${argv[1]} (digest ${pkg.digest})`);
  } else {
    usage();
  }
} catch (e) {
  fail(e);
}
