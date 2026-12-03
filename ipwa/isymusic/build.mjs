#!/usr/bin/env node
// Reproducible build of ISyMusic.ipwa:
//   real ISyMusic frontend (pinned commit, git archive) + reproducible patch + IPWA runtime
//   + wasm translated by ip2pwa from the pinned ISyWebKit IPA (with provenance + KATs)
//   + bridge contract + Swift host sources (source-only) + evidence.
//
// node ipwa/isymusic/build.mjs [--isymusic DIR] [--ipa FILE] [--ip2pwa BIN] [--zig BIN]
//                              [--out FILE] [--work DIR] [--store]
// Nothing is downloaded: inputs are local and verified against pinned hashes/commits.
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { sha256, buildPackage, collectStaging } from '../../tools/ipwa/lib/package.mjs';
import { canonicalJSON } from '../runtime/strict-json.js';
import { compileModule, instantiate, runKat } from '../runtime/wasm-core.js';
import { probe, fold, shouldRelaunchOnForeground } from '../runtime/ref-isywebkit.js';
import { RUNTIME_VERSION } from '../runtime/manifest-schema.js';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const arg = (k, d) => { const i = process.argv.indexOf(k); return i > -1 ? process.argv[i + 1] : d; };
const has = (k) => process.argv.includes(k);

export const PIN = Object.freeze({
  isymusicRepo: 'https://github.com/DannyBaanks/ISyMusic',
  isymusicCommit: 'f374256600b9e5e8c9a544c50147de5bf6c4b42e',
  isywebkitRepo: 'https://github.com/DannyBaanks/ISyWebKit',
  isywebkitCommit: '9c3bfa8fbd1dae5eef0e92b4dfb52fdfb273d4d5',
  ipaName: 'ISyWebKit-0.1.0-unsigned.ipa',
  ipaSha256: '21d1d8a9d9960855f2ac47d580fb503612eceeda470c882e412dba7e289d6b31',
  ipaSize: 241054,
  legacyWasmSha256: 'b57d9fd60c93161d1ff5eb918bf4962f912ee06faa041dd7b3fcaac2a68041fa',
  legacyTranslatorCommit: '1ba3dc5d9030fd09d5affa4758182017fc519085',
});

const RUNTIME_FILES = ['boot.js', 'runtime.js', 'errors.js', 'strict-json.js', 'schema-lite.js', 'manifest-schema.js', 'manifest.js', 'bridge.js', 'wasm-host.js', 'wasm-worker.js', 'wasm-core.js', 'capabilities.js', 'audio.js', 'native-audio.js', 'lifecycle.js', 'ref-isywebkit.js', 'sha256.js', 'panel.html', 'panel.js', 'panel.css'];

const I64 = (a) => a.map((name) => ({ name, type: 'i64' }));
const PROBE_KAT = [
  ['7', '11', '13'], ['0', '0', '0'], ['-5', '3', '7'], ['1', '1', '1'], ['123456789', '987654321', '-42'],
  ['4294967296', '65535', '3'], ['-9223372036854775807', '1', '1'], ['1000003', '1000003', '1000003'],
  ['9223372036854775807', '-9223372036854775808', '-1'],
].map((args) => ({ args })).concat([
  ['0', '1', '-3'], ['1', '-2', '-3'],
  ['-3447570584521229372', '-2436469898645588932', '976888125603'],
  ['2390978841596054555', '-738703391925352938', '1044080176780'],
  ['1243857249013855033', '-4199915739713061156', '-1058531573218'],
  ['-2620705663635407595', '-1591985476673731613', '529969995193'],
].map((args) => ({ args, tag: 'cneg: acc<0 path' })));
const FOLD_KAT = [['7', '11'], ['0', '0'], ['-1', '1'], ['9223372036854775807', '1'], ['-9223372036854775808', '-1'], ['123456789', '987654321'], ['-42', '42'], ['255', '256']].map((args) => ({ args }));
const RELAUNCH_KAT = [['0', '0'], ['0', '1'], ['1', '0'], ['1', '1']].map((args) => ({ args, tag: 'exhaustive domain' }));

const RELAUNCH_SYM = '_$s13ISyWebKitCore26shouldRelaunchOnForeground6policy21wasPlayingWhenLeavingSbAA21BackgroundAudioPolicyO_SbtF';

const MODULES = [
  {
    id: 'isywebkit.should_relaunch_on_foreground', sym: RELAUNCH_SYM, role: 'product', py: 'relaunch',
    demangled: 'ISyWebKitCore.shouldRelaunchOnForeground(policy: ISyWebKitCore.BackgroundAudioPolicy, wasPlayingWhenLeaving: Swift.Bool) -> Swift.Bool',
    sourceFile: 'Browser/AudioSessionPlan.swift',
    args: [{ name: 'policy', type: 'enum', values: { relaunchIfPlaying: 0, off: 1 } }, { name: 'wasPlayingWhenLeaving', type: 'bool' }],
    returns: { type: 'bool', note: 'Swift Bool in w0; the runtime rejects anything other than 0/1' },
    ref: (a, b) => shouldRelaunchOnForeground(a, b), kat: RELAUNCH_KAT,
    note: 'Real product logic of ISyWebKit (background-audio relaunch policy), plain Swift ABI (not @_cdecl): enum tag in w0, Bool in w1. Used by the IPWA lifecycle hook inside ISyMusic.',
  },
  {
    id: 'isywebkit.ip2pwa_probe', sym: 'ip2pwa_probe', role: 'probe', py: 'probe',
    demangled: 'ISyWebKitCore.ip2pwa_probe(Swift.Int64, Swift.Int64, Swift.Int64) -> Swift.Int64 (@_cdecl ip2pwa_probe)',
    sourceFile: 'Core/ip2pwa_probe.swift', args: I64(['a', 'b', 'c']), returns: { type: 'i64' },
    ref: probe, kat: PROBE_KAT,
    note: 'Integer probe compiled into the shipped app; includes the cneg (acc<0) vectors that exposed bug N6.',
  },
  {
    id: 'isywebkit.ip2pwa_fold', sym: 'ip2pwa_fold', role: 'probe', py: 'fold',
    demangled: 'ISyWebKitCore.ip2pwa_fold(Swift.Int64, Swift.Int64) -> Swift.Int64 (@_cdecl ip2pwa_fold)',
    sourceFile: 'Core/ip2pwa_probe.swift', args: I64(['a', 'b']), returns: { type: 'i64' },
    ref: fold, kat: FOLD_KAT,
    note: 'FNV-1a probe: loops, xor, wrapping multiply.',
  },
];

function sh(cmd, args, opts = {}) {
  const r = spawnSync(cmd, args, { encoding: 'utf8', maxBuffer: 64 << 20, ...opts });
  if (r.status !== 0) throw new Error(`${cmd} ${args.join(' ')} failed (${r.status}): ${r.stderr || r.stdout}`);
  return r.stdout;
}

async function main() {
  const isymusic = path.resolve(arg('--isymusic', path.join(REPO, '.local/src/ISyMusic')));
  const ipa = path.resolve(arg('--ipa', path.join(REPO, '.local/ipa', PIN.ipaName)));
  const ip2pwa = path.resolve(arg('--ip2pwa', path.join(REPO, 'zig-out/bin/ip2pwa')));
  const zig = arg('--zig', process.env.ZIG || 'zig');
  const out = path.resolve(arg('--out', path.join(REPO, '.local/out/ISyMusic.ipwa')));
  const work = path.resolve(arg('--work', path.join(REPO, '.local/ipwa-work')));
  const store = has('--store');
  const log = (...a) => console.log('[build]', ...a);

  // ---- inputs, verified
  const ipaBuf = fs.readFileSync(ipa);
  if (sha256(ipaBuf) !== PIN.ipaSha256) throw new Error(`IPA sha256 ${sha256(ipaBuf)} != pinned ${PIN.ipaSha256}`);
  sh('git', ['-C', isymusic, 'cat-file', '-e', `${PIN.isymusicCommit}^{commit}`]);
  const sde = Number(sh('git', ['-C', isymusic, 'show', '-s', '--format=%ct', PIN.isymusicCommit]).trim());
  // the translator's identity is the last commit that touched its sources, not HEAD: docs or
  // test commits must not change the package digest (dirty sources are flagged below).
  const translatorCommit = sh('git', ['-C', REPO, 'log', '-1', '--format=%H', '--', 'src', 'build.zig']).trim();
  const translatorDirty = sh('git', ['-C', REPO, 'status', '--porcelain', '--', 'src', 'build.zig']).trim().length > 0;
  const zigVersion = sh(zig, ['version']).trim();
  log(`IPA ok · ISyMusic ${PIN.isymusicCommit.slice(0, 7)} · ip2pwa ${translatorCommit.slice(0, 7)}${translatorDirty ? ' (dirty)' : ''} · zig ${zigVersion}`);

  fs.rmSync(work, { recursive: true, force: true });
  const src = path.join(work, 'isymusic-src');
  const stage = path.join(work, 'stage');
  fs.mkdirSync(src, { recursive: true });
  fs.mkdirSync(stage, { recursive: true });

  // ---- ISyMusic, exact tracked tree at the pinned commit
  const tar = execFileSync('git', ['-C', isymusic, 'archive', '--format=tar', PIN.isymusicCommit, 'web', 'scripts', 'package.json', 'LICENSE'], { maxBuffer: 256 << 20 });
  sh('tar', ['-x', '-C', src], { input: tar });
  const patches = fs.readdirSync(path.join(HERE, 'patches')).filter((f) => f.endsWith('.patch')).sort();
  // GIT_CEILING_DIRECTORIES: never let `git apply` discover an enclosing repository (inside
  // a repo it silently skips paths outside the index). Each patch is then proven applied.
  const gitEnv = { ...process.env, GIT_CEILING_DIRECTORIES: path.dirname(src) };
  for (const p of patches) {
    const pf = path.join(HERE, 'patches', p);
    sh('git', ['apply', '--check', pf], { cwd: src, env: gitEnv });
    sh('git', ['apply', pf], { cwd: src, env: gitEnv });
    sh('git', ['apply', '--reverse', '--check', pf], { cwd: src, env: gitEnv });
  }
  fs.mkdirSync(path.join(src, 'web/ipwa-runtime'), { recursive: true });
  for (const f of RUNTIME_FILES) fs.copyFileSync(path.join(REPO, 'ipwa/runtime', f), path.join(src, 'web/ipwa-runtime', f));
  // ISyMusic's own build stamp: deterministic SHA (inputs) and date (commit time)
  const runtimeHash = sha256(Buffer.concat(RUNTIME_FILES.map((f) => fs.readFileSync(path.join(REPO, 'ipwa/runtime', f)))));
  const patchHash = sha256(Buffer.concat(patches.map((p) => fs.readFileSync(path.join(HERE, 'patches', p)))));
  const buildSha = sha256(`${PIN.isymusicCommit}\n${patchHash}\n${runtimeHash}\n`).slice(0, 40);
  sh(process.execPath, ['scripts/stamp-build.mjs', '--sha', buildSha, '--date', new Date(sde * 1000).toISOString(), '--dir', 'web'], { cwd: src });
  fs.cpSync(path.join(src, 'web'), path.join(stage, 'web'), { recursive: true });

  // ---- wasm from the IPA
  fs.mkdirSync(path.join(stage, 'wasm'));
  fs.mkdirSync(path.join(stage, 'provenance/patches'), { recursive: true });
  const wasmEntries = [];
  const pyBatch = [];
  for (const m of MODULES) {
    const dir = path.join(work, 'tr', m.id);
    const stdout = sh(ip2pwa, ['translate', ipa, '--sym', m.sym, '--out', dir]);
    const tj = JSON.parse(fs.readFileSync(path.join(dir, 'translate.json'), 'utf8'));
    const bytes = fs.readFileSync(path.join(dir, 'program.wasm'));
    if (tj.wasm_sha256 !== sha256(bytes)) throw new Error(`${m.id}: translate.json sha does not match program.wasm`);
    if (tj.externals.length) throw new Error(`${m.id}: translation has externals ${tj.externals}`);
    fs.writeFileSync(path.join(stage, `wasm/${m.id}.wasm`), bytes);
    fs.writeFileSync(path.join(stage, `provenance/${m.id}.translate.json`), fs.readFileSync(path.join(dir, 'translate.json')));
    const kat = m.kat.map((k) => ({ ...k, expect: String(m.ref(...k.args.map(BigInt))) }));
    for (const k of kat) pyBatch.push({ id: m.id, line: `${m.py} ${k.args.join(' ')}`, expect: k.expect });
    m.built = { bytes, tj, kat, stdout: stdout.trim() };
  }
  // legacy wasm shipped by upstream ISyMusic (negative control)
  const legacyBytes = fs.readFileSync(path.join(stage, 'web/ipa/program.wasm'));
  if (sha256(legacyBytes) !== PIN.legacyWasmSha256) throw new Error('upstream web/ipa/program.wasm changed; re-evaluate the negative control');
  fs.copyFileSync(path.join(stage, 'web/ipa/translate.json'), path.join(stage, 'provenance/isymusic.legacy_ip2pwa_probe.translate.json'));

  // ---- independent cross-check of every KAT expectation (Python transcription)
  const py = spawnSync('python3', [path.join(REPO, 'tools/ipwa/ref/isywebkit_core_ref.py'), '--batch'], { input: pyBatch.map((b) => b.line).join('\n') + '\n', encoding: 'utf8' });
  let pyCheck;
  if (py.status === 0) {
    const got = py.stdout.trim().split('\n');
    const bad = pyBatch.filter((b, i) => got[i] !== b.expect);
    if (bad.length) throw new Error(`JS and Python references disagree on ${bad.length} vector(s): ${bad[0].line}`);
    pyCheck = `python3 transcription agrees on ${pyBatch.length}/${pyBatch.length} vectors`;
  } else {
    pyCheck = 'python3 unavailable: JS reference only';
  }
  log(pyCheck);

  // ---- provenance + KAT run on the staged bytes
  const evidence = { schema: 'ipwa.build-evidence.v0.1', inputs: {}, modules: [], references: pyCheck, toolchain: {} };
  for (const m of MODULES) {
    const { bytes, tj, kat } = m.built;
    const prov = {
      schema: 'ipwa.provenance.v0.1',
      module: m.id,
      source: { ipaSha256: PIN.ipaSha256, binary: 'Payload/ISyWebKit.app/ISyWebKit', symbol: tj.symbol, demangled: m.demangled, vaddr: tj.vaddr, section: tj.section, instructions: tj.instructions, sourceFile: `ISyWebKit@${PIN.isywebkitCommit.slice(0, 7)}:${m.sourceFile}` },
      translation: { tool: 'ip2pwa', commit: translatorCommit, dirty: translatorDirty, translateJson: `provenance/${m.id}.translate.json`, command: `ip2pwa translate ${PIN.ipaName} --sym '${m.sym}'` },
      reference: { kind: 'source-transcription', description: `Expected values computed from an independent transcription of ${m.sourceFile} (ipwa/runtime/ref-isywebkit.js)`, independentChecks: [pyCheck].concat(m.py === 'probe' ? ['corpus/001_pure_arithmetic/ref_main.c (native C twin) agrees on the cneg vectors (tools/gate.sh)'] : []) },
      kat,
    };
    fs.writeFileSync(path.join(stage, `provenance/${m.id}.json`), canonicalJSON(prov));
    const spec = { id: m.id, path: `wasm/${m.id}.wasm`, sha256: sha256(bytes), size: bytes.length, abi: 'ip2pwa.run3.i64.v0', export: 'run', args: m.args, returns: m.returns, status: 'SEMANTICALLY_VERIFIED', role: m.role, provenance: `provenance/${m.id}.json`, note: m.note };
    const mod = await compileModule(spec, bytes, async (b) => sha256(Buffer.from(b)));
    const res = await runKat(spec, prov, await instantiate(spec, mod));
    if (res.failed.length) throw new Error(`${m.id}: ${res.failed.length} KAT failure(s) at build time: ${JSON.stringify(res.failed[0])}`);
    evidence.modules.push({ id: m.id, sha256: spec.sha256, vaddr: tj.vaddr, instructions: tj.instructions, kat: `${res.passed}/${res.total}`, translate: m.built.stdout });
    wasmEntries.push(spec);
  }
  {
    const tj = JSON.parse(fs.readFileSync(path.join(stage, 'web/ipa/translate.json'), 'utf8'));
    const m = MODULES.find((x) => x.id === 'isywebkit.ip2pwa_probe');
    const prov = {
      schema: 'ipwa.provenance.v0.1',
      module: 'isymusic.legacy_ip2pwa_probe',
      source: { ipaSha256: PIN.ipaSha256, binary: 'Payload/ISyWebKit.app/ISyWebKit', symbol: tj.symbol, vaddr: tj.vaddr, section: tj.section, instructions: tj.instructions, sourceFile: `ISyWebKit@${PIN.isywebkitCommit.slice(0, 7)}:Core/ip2pwa_probe.swift` },
      translation: { tool: 'ip2pwa', commit: PIN.legacyTranslatorCommit, dirty: false, translateJson: 'provenance/isymusic.legacy_ip2pwa_probe.translate.json', command: `shipped by ISyMusic@${PIN.isymusicCommit.slice(0, 7)} web/ipa/program.wasm; byte-identical to ip2pwa@1ba3dc5 translate --sym ip2pwa_probe (pre-fix, bug N6 csneg)` },
      reference: { kind: 'source-transcription', description: 'Same reference and vectors as isywebkit.ip2pwa_probe' },
      kat: m.built.kat,
      blockers: ['Translated before fix N6 (csneg emitted without negation in wasm): wrong on every input that reaches acc < 0.'],
    };
    fs.writeFileSync(path.join(stage, 'provenance/isymusic.legacy_ip2pwa_probe.json'), canonicalJSON(prov));
    const spec = { id: 'isymusic.legacy_ip2pwa_probe', path: 'web/ipa/program.wasm', sha256: PIN.legacyWasmSha256, size: legacyBytes.length, abi: 'ip2pwa.run3.i64.v0', export: 'run', args: I64(['a', 'b', 'c']), returns: { type: 'i64' }, status: 'FAILED', role: 'negative-control', provenance: 'provenance/isymusic.legacy_ip2pwa_probe.json', note: 'Upstream ISyMusic still ships this pre-fix translation in web/ipa/. Kept intact (the frontend is not rewritten) and declared FAILED: the runtime proves it wrong with the cneg KATs and refuses to expose it.' };
    const mod = await compileModule(spec, legacyBytes, async (b) => sha256(Buffer.from(b)));
    const res = await runKat(spec, prov, await instantiate(spec, mod));
    if (res.failed.length === 0) throw new Error('legacy negative control unexpectedly passes its KATs');
    evidence.modules.push({ id: spec.id, sha256: spec.sha256, kat: `${res.passed}/${res.total}`, expectedFailure: true, failedTags: [...new Set(res.failed.map((f) => f.tag))] });
    wasmEntries.push(spec);
  }

  // ---- contracts, native sources, licenses, patches
  fs.mkdirSync(path.join(stage, 'contracts'));
  fs.copyFileSync(path.join(REPO, 'ipwa/contracts/bridge.v1.json'), path.join(stage, 'contracts/bridge.v1.json'));
  fs.copyFileSync(path.join(REPO, 'docs/ipwa/manifest.schema.json'), path.join(stage, 'contracts/ipwa-manifest.schema.json'));
  // Host source = git-tracked files under native/ios (working-tree contents), minus the CI
  // tooling in native/ios/ci. A recursive copy would also pick up untracked build output
  // (.build/, .swiftpm/, a generated .xcodeproj) or an extracted package in App/Resources/,
  // making the digest depend on whatever happens to be on disk.
  const nativeFiles = sh('git', ['-C', REPO, 'ls-files', '-z', '--', 'native/ios']).split('\0')
    .filter((f) => f && !f.startsWith('native/ios/ci/')).sort();
  for (const f of nativeFiles) {
    fs.mkdirSync(path.dirname(path.join(stage, f)), { recursive: true });
    fs.copyFileSync(path.join(REPO, f), path.join(stage, f));
  }
  fs.mkdirSync(path.join(stage, 'resources/licenses'), { recursive: true });
  fs.copyFileSync(path.join(src, 'LICENSE'), path.join(stage, 'resources/licenses/ISyMusic-LICENSE.txt'));
  const patchEntries = patches.map((p) => {
    const buf = fs.readFileSync(path.join(HERE, 'patches', p));
    fs.writeFileSync(path.join(stage, 'provenance/patches', p), buf);
    return { path: `provenance/patches/${p}`, sha256: sha256(buf), appliesTo: `ISyMusic@${PIN.isymusicCommit.slice(0, 7)}` };
  });

  // ---- evidence
  evidence.inputs = { ipa: { name: PIN.ipaName, sha256: PIN.ipaSha256, size: ipaBuf.length }, isymusic: PIN.isymusicCommit, isywebkit: PIN.isywebkitCommit, buildSha, runtimeHash, patchHash };
  evidence.toolchain = { node: process.version, zig: zigVersion, ip2pwa: translatorCommit, ip2pwaDirty: translatorDirty };
  evidence.labels = {
    'IPA functions translated + KAT-verified in Node at build time': 'DEMONSTRATED',
    'legacy ISyMusic wasm rejected by KATs': 'DEMONSTRATED',
    'Swift host + audio adapter compiled (iOS Simulator + iOS device SDK) and run in the iOS Simulator (CI job ios-host)': 'DEMONSTRATED',
    'Swift host on a physical device (background audio, lock screen, interruptions, routes, signing)': 'NOT_DEMONSTRATED',
    'equivalence beyond the KAT vectors': 'INFERRED (sampled, not proven)',
  };
  fs.mkdirSync(path.join(stage, 'evidence'));
  fs.writeFileSync(path.join(stage, 'evidence/build.json'), canonicalJSON(evidence));
  fs.copyFileSync(path.join(HERE, 'evidence-README.md'), path.join(stage, 'evidence/README.md'));

  // ---- manifest
  const manifest = {
    format: 'ipwa',
    formatVersion: '0.1.0',
    package: {
      id: 'io.github.dannybaanks.isymusic.ipwa',
      name: 'ISyMusic',
      version: '2.0.0+ipwa.1',
      description: 'ISyMusic (local-first music PWA) fused with logic translated from the ISyWebKit IPA, plus native-capability contracts for an iOS host.',
      licenses: [
        { component: 'ISyMusic web/', spdx: 'MIT', file: 'resources/licenses/ISyMusic-LICENSE.txt' },
        { component: 'wasm/ (translated from ISyWebKit)', spdx: 'NOASSERTION', note: 'ISyWebKit has no LICENSE file; same owner as ISyMusic. Derived machine code, not redistributed outside this experiment.' },
        { component: 'ipwa-runtime, native/ios', spdx: 'NOASSERTION', note: 'ip2pwa has no LICENSE file yet.' },
      ],
    },
    runtime: { min: RUNTIME_VERSION, bridge: 'ipwa.bridge.v1' },
    web: {
      root: 'web/',
      entry: 'web/index.html',
      remoteContent: 'deny',
      network: {
        connect: ['https:'],
        img: ['https://coverartarchive.org', 'https://*.archive.org'],
        note: 'Remote code/documents are denied. Data requests may go to https endpoints because ISyMusic talks to MusicBrainz and to a user-configured discovery provider.',
      },
    },
    wasm: wasmEntries,
    capabilities: [
      { id: 'audio.playback', version: 1, required: true, resolution: ['swift-adapted', 'web'], note: 'native AVAudioEngine owner when the iOS host is present; otherwise ISyMusic\'s <audio> element' },
      { id: 'audio.equalizer', version: 1, required: false, resolution: ['swift-adapted', 'web', 'unavailable'], note: 'AVAudioUnitEQ (10 bands) natively; Web Audio route is disabled upstream (FEATURES.dsp=false)' },
      { id: 'audio.spectrum', version: 1, required: false, resolution: ['swift-adapted', 'web', 'unavailable'], note: 'feeds the optional visualizer; never owns playback' },
      { id: 'audio.session.background', version: 1, required: false, resolution: ['swift-original', 'fallback', 'unavailable'], permissions: ['audio.background'], note: 'ISyWebKit AudioSessionController (.playback) reused natively' },
      { id: 'files.import', version: 1, required: true, resolution: ['swift-adapted', 'web'], permissions: ['files.user-selected'], note: 'native picker → sandboxed copy → opaque token (Swift cannot read OPFS)' },
      { id: 'lifecycle.foreground', version: 1, required: false, resolution: ['wasm', 'web', 'unavailable'], note: 'relaunch decision computed by the IPA function shouldRelaunchOnForeground (wasm)' },
    ],
    native: { kind: 'source-only', path: 'native/ios', status: 'EXECUTED', evidence: 'DEMONSTRATED', note: 'Swift host (WKWebView + ipwa:// scheme + bridge) and AVAudioEngine adapter. Compiled for the iOS Simulator and the iOS device SDK (unsigned) and run in the iOS Simulator by CI job ios-host (App/SelfTest.swift). Not run on a physical device; not signed.' },
    provenance: {
      sources: [
        { kind: 'git', repo: PIN.isymusicRepo, commit: PIN.isymusicCommit, role: 'web frontend', subtree: 'web' },
        { kind: 'git', repo: PIN.isywebkitRepo, commit: PIN.isywebkitCommit, role: 'Swift source of the IPA (reference for KATs)' },
        { kind: 'ipa', name: PIN.ipaName, sha256: PIN.ipaSha256, size: PIN.ipaSize, signed: false, role: 'binary the wasm was translated from', origin: `${PIN.isywebkitRepo} IPA/ @ ${PIN.isywebkitCommit.slice(0, 7)}` },
      ],
      builder: { tool: 'ipwa', version: RUNTIME_VERSION, translator: { repo: 'https://github.com/DannyBaanks/ip2pwa', commit: translatorCommit, dirty: translatorDirty, zig: zigVersion }, sourceDateEpoch: sde },
      patches: patchEntries,
    },
    evidence: { path: 'evidence', labels: ['DEMONSTRATED', 'INFERRED', 'NOT_DEMONSTRATED', 'FAILED'] },
    integrity: { algorithm: 'sha256', file: 'integrity.sha256', scope: 'integrity-only-not-authenticity' },
  };
  fs.writeFileSync(path.join(stage, 'manifest.json'), canonicalJSON(manifest));

  // ---- pack
  collectStaging(stage); // refuses symlinks / specials before anything is written
  const { zip, pkg } = buildPackage(stage, { store });
  fs.mkdirSync(path.dirname(out), { recursive: true });
  fs.writeFileSync(out, zip);
  log(`wrote ${out}`);
  log(`entries=${pkg.files.size} bytes=${zip.length} digest=${pkg.digest} file_sha256=${pkg.fileSha256}`);
}

main().catch((e) => { console.error('[build] FAILED:', e.message); process.exit(1); });
