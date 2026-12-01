// IPWA web runtime v0.1 — entry point used inside the package (web/ipwa-runtime/).
//
// Responsibilities:
//  1. load manifest.json + integrity.sha256 from the package root (offline: Cache API);
//  2. validate the manifest with the runtime's own schema and version rules;
//  3. check that manifest, provenance and wasm bytes match integrity.sha256;
//  4. connect the native bridge if (and only if) a native host injected it;
//  5. load + KAT-gate the IPA-translated wasm modules (Worker, timeout);
//  6. resolve capabilities dynamically (native > wasm > web > fallback > unavailable);
//  7. expose a frozen window.IPWA API.
import { IpwaError, IPWA_ERRORS as E } from './errors.js';
import { parseStrictJSON } from './strict-json.js';
import { validateSchema } from './schema-lite.js';
import { MANIFEST_SCHEMA, PROVENANCE_SCHEMA, SUPPORTED_FORMAT, RUNTIME_VERSION } from './manifest-schema.js';
import { parseIntegrity, parseSemver } from './manifest.js';
import { Bridge, WebKitTransport } from './bridge.js';
import { loadModules, sha256Hex } from './wasm-host.js';
import { resolveAll } from './capabilities.js';
import { createAudioFacade } from './audio.js';
import { installLifecycle } from './lifecycle.js';

const CACHE = 'ipwa-runtime-v0.1';

async function fetchBuf(url) {
  let res = null;
  try {
    res = await fetch(url, { cache: 'no-cache' });
  } catch { res = null; }
  if (res && res.ok) {
    const buf = await res.arrayBuffer();
    try { if (globalThis.caches) await (await caches.open(CACHE)).put(url, new Response(buf.slice(0))); } catch { /* storage may be unavailable */ }
    return { buf, from: 'network' };
  }
  try {
    if (globalThis.caches) {
      const hit = await (await caches.open(CACHE)).match(url);
      if (hit) return { buf: await hit.arrayBuffer(), from: 'cache' };
    }
  } catch { /* ignore */ }
  throw new IpwaError(E.MISSING, `cannot load ${url} (${res ? `HTTP ${res.status}` : 'offline'}, not cached)`);
}
const text = (buf) => new TextDecoder('utf-8', { fatal: true }).decode(buf);

export async function createRuntime({ root, element = null, features = null, log = () => {} }) {
  const events = [];
  const note = (e) => { events.unshift({ at: new Date().toISOString(), ...e }); events.length = Math.min(events.length, 50); log(e); };
  const url = (p) => new URL(p, root).href;
  const sources = {};

  // 1-3. manifest + integrity
  const integ = await fetchBuf(url('integrity.sha256'));
  sources['integrity.sha256'] = integ.from;
  const integrity = parseIntegrity(text(integ.buf));
  const digest = await sha256Hex(integ.buf);
  const verified = async (path) => {
    const want = integrity.get(path);
    if (!want) throw new IpwaError(E.UNLISTED, `${path} is not listed in integrity.sha256`);
    const r = await fetchBuf(url(path));
    sources[path] = r.from;
    const got = await sha256Hex(r.buf);
    if (got !== want) throw new IpwaError(E.HASH_MISMATCH, `${path}: ${got} != ${want}`);
    return r.buf;
  };
  const manifest = parseStrictJSON(text(await verified('manifest.json')), { maxBytes: 256 * 1024, what: 'manifest.json' });
  const [maj, min] = parseSemver(String(manifest.formatVersion || '0.0.0'));
  if (maj !== SUPPORTED_FORMAT.major || min !== SUPPORTED_FORMAT.minor) throw new IpwaError(E.VERSION, `formatVersion ${manifest.formatVersion} unsupported`);
  const errs = validateSchema(MANIFEST_SCHEMA, manifest);
  if (errs.length) throw new IpwaError(E.SCHEMA, errs.slice(0, 5).join('; '), errs);
  const [a, b, c] = parseSemver(manifest.runtime.min);
  const [x, y, z] = parseSemver(RUNTIME_VERSION);
  if (a > x || (a === x && (b > y || (b === y && c > z)))) throw new IpwaError(E.VERSION, `needs runtime ${manifest.runtime.min}`);

  const provenance = new Map();
  for (const m of manifest.wasm) {
    const p = parseStrictJSON(text(await verified(m.provenance)), { what: m.provenance });
    const perr = validateSchema(PROVENANCE_SCHEMA, p);
    if (perr.length) throw new IpwaError(E.SCHEMA, `${m.provenance}: ${perr[0]}`);
    provenance.set(m.id, p);
  }
  const contract = parseStrictJSON(text(await verified('contracts/bridge.v1.json')), { what: 'bridge.v1.json' });

  // 4. bridge
  const transport = WebKitTransport.available() ? new WebKitTransport() : null;
  const bridge = new Bridge({ contract, transport });
  let hello = null;
  try { hello = await bridge.hello(); } catch (e) { note({ kind: 'bridge-hello-failed', error: e.code || String(e) }); }

  // 5. wasm
  const wasm = await loadModules({
    manifest, provenance,
    fetchBytes: (p) => verified(p),
    workerUrl: new URL('./wasm-worker.js', import.meta.url),
  });

  // 6. capabilities
  const f = features || {};
  const webProbes = {
    'audio.playback': () => (element ? { ok: true, reason: 'ISyMusic <audio id="audio"> owns playback' } : { ok: false, reason: 'no <audio> element' }),
    'audio.equalizer': () => (f.dsp ? { ok: true, reason: 'ISyMusic Web Audio route (FEATURES.dsp=true)' } : { ok: false, reason: 'ISyMusic FEATURES.dsp=false: WebKit suspends the AudioContext in background (stutter/repeat on return, 2026-11-30)' }),
    'audio.spectrum': () => (f.dsp ? { ok: true, reason: 'AnalyserNode on the DSP route' } : { ok: false, reason: 'needs the DSP route, disabled (FEATURES.dsp=false)' }),
    'audio.session.background': () => ({ ok: false, reason: 'the web platform has no AVAudioSession / background-mode API' }),
    'files.import': () => (typeof HTMLInputElement !== 'undefined' ? { ok: true, reason: 'ISyMusic importer: <input type=file> → OPFS/IndexedDB' } : { ok: false, reason: 'no file input' }),
    'lifecycle.foreground': () => (typeof document !== 'undefined' && 'visibilityState' in document ? { ok: true, reason: 'document.visibilityState' } : { ok: false, reason: 'no Page Visibility API' }),
  };
  const relaunch = wasm.modules.get('isywebkit.should_relaunch_on_foreground');
  const wasmProbes = {
    'lifecycle.foreground': () => (relaunch && relaunch.status === 'SEMANTICALLY_VERIFIED'
      ? { ok: true, reason: `decision from IPA wasm ${relaunch.spec.id} (KAT ${relaunch.kat.passed}/${relaunch.kat.total}) + visibilityState inputs` }
      : { ok: false, reason: `relaunch module ${relaunch ? relaunch.status : 'missing'}` }),
  };
  const fallbacks = {
    'audio.session.background': 'navigator.mediaSession metadata/controls only (already used by ISyMusic); no background guarantee',
  };
  const resolved = resolveAll(manifest, { bridge, webProbes, wasmProbes, fallbacks });

  // 7. audio + lifecycle
  const audio = createAudioFacade({ bridge, element, resolved, log: (e) => note({ kind: 'audio', ...e }) });
  const lifecycle = typeof document !== 'undefined' ? installLifecycle({ element, wasm, log: (d) => note({ kind: 'lifecycle', ...d }) }) : null;

  return Object.freeze({
    version: RUNTIME_VERSION,
    digest,
    manifest,
    provenance,
    sources,
    host: hello ? { kind: 'native', ...hello.host } : { kind: 'browser', reason: bridge.helloError },
    bridge,
    wasm,
    capabilities: Object.freeze({
      list: () => resolved.map((r) => ({ ...r, tried: r.tried.map((t) => ({ ...t })) })),
      get: (id) => resolved.find((r) => r.id === id) || null,
    }),
    audio,
    lifecycle,
    events,
  });
}
