// Browser host for IPA-translated wasm: fetch (offline cache) → sha256 check → compile
// without imports → execute in a Worker with per-call timeout → KAT gate → expose.
import { IpwaError, IPWA_ERRORS as E } from './errors.js';
import { compileModule, coerceArgs, decodeResult, runKat, effectiveStatus } from './wasm-core.js';
import { sha256HexSync } from './sha256.js';

export const sha256Hex = async (buf) => {
  if (globalThis.crypto && globalThis.crypto.subtle) {
    const d = await crypto.subtle.digest('SHA-256', buf);
    return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, '0')).join('');
  }
  return sha256HexSync(buf instanceof ArrayBuffer ? new Uint8Array(buf) : new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength));
};

export class WorkerExec {
  constructor(url, timeoutMs) {
    this.url = url;
    this.timeoutMs = timeoutMs;
    this.loaded = new Map(); // id -> {bytes, export}
    this.spawn();
  }
  spawn() {
    this.w = new Worker(this.url, { type: 'module', name: 'ipwa-wasm' });
    this.pending = new Map();
    this.seq = 1;
    this.w.onmessage = (ev) => { const p = this.pending.get(ev.data.callId); if (p) { this.pending.delete(ev.data.callId); p(ev.data); } };
    this.w.onerror = (ev) => { for (const p of this.pending.values()) p({ ok: false, error: `worker error: ${ev.message || 'unknown'}` }); this.pending.clear(); };
  }
  post(msg, transfer, timeoutMs = this.timeoutMs) {
    return new Promise((resolve, reject) => {
      const callId = this.seq++;
      const t = setTimeout(async () => {
        this.pending.delete(callId);
        // kill the stuck worker, start a fresh one and reload every module into it
        this.w.terminate();
        this.spawn();
        for (const [id, m] of this.loaded) await this.post({ type: 'load', id, bytes: m.bytes.slice(0), export: m.export }, undefined, 5000).catch(() => {});
        reject(new IpwaError(E.TIMEOUT, `${msg.id}: exceeded ${timeoutMs} ms; worker terminated`));
      }, timeoutMs);
      this.pending.set(callId, (r) => { clearTimeout(t); resolve(r); });
      this.w.postMessage({ ...msg, callId }, transfer || []);
    });
  }
  async load(id, bytes, exportName) {
    this.loaded.set(id, { bytes: bytes.slice(0), export: exportName });
    const r = await this.post({ type: 'load', id, bytes: bytes.slice(0), export: exportName }, undefined, 10000);
    if (!r.ok) throw new IpwaError(E.WASM_INSTANTIATE, `${id}: ${r.error}`);
  }
  async call(id, args) {
    const r = await this.post({ type: 'call', id, args: args.map(String) });
    if (!r.ok) throw new IpwaError(E.NATIVE_FAILURE, `${id}: trap: ${r.error}`);
    if (r.type !== 'bigint') throw new IpwaError(E.PROTOCOL, `${id}: returned ${r.type}`);
    return BigInt(r.value);
  }
}

class MainThreadExec {
  constructor() { this.fns = new Map(); }
  async load(id, bytes, exportName) {
    const inst = await WebAssembly.instantiate(await WebAssembly.compile(bytes), {});
    this.fns.set(id, inst.exports[exportName]);
  }
  async call(id, args) {
    try { return this.fns.get(id)(...args); } catch (e) { throw new IpwaError(E.NATIVE_FAILURE, `${id}: trap: ${e.message}`); }
  }
}

/**
 * Load every wasm module declared in the manifest.
 * fetchVerified(path) -> ArrayBuffer (served from the verified package / offline cache).
 */
export async function loadModules({ manifest, provenance, fetchBytes, workerUrl, timeoutMs = 1000 }) {
  let exec;
  let isolation;
  try {
    exec = new WorkerExec(workerUrl, timeoutMs);
    isolation = 'worker';
  } catch (e) {
    exec = new MainThreadExec();
    isolation = `main-thread (no timeout): ${e.message}`;
  }
  const modules = new Map();
  for (const spec of manifest.wasm) {
    const prov = provenance.get(spec.id);
    const m = { spec, prov, status: 'DISCOVERED', kat: null, error: null };
    modules.set(spec.id, m);
    try {
      const bytes = await fetchBytes(spec.path);
      await compileModule(spec, bytes, sha256Hex); // sha256 + no-imports + export check
      await exec.load(spec.id, bytes, spec.export);
      m.kat = await runKat(spec, prov, (a, b, c) => exec.call(spec.id, [a, b, c]));
      m.status = effectiveStatus(spec.status, m.kat);
    } catch (e) {
      m.error = e.code ? `${e.code}: ${e.message}` : String(e);
      m.status = 'FAILED';
    }
  }
  return {
    isolation,
    modules,
    /** Invoke a module with runtime inputs. Refuses modules that did not pass their KATs. */
    async call(id, inputs) {
      const m = modules.get(id);
      if (!m) throw new IpwaError(E.CAPABILITY_UNAVAILABLE, `no wasm module ${id}`);
      // INVOCABLE (no KAT) is not enough for the default path: only callUnverified runs it.
      if (m.status !== 'SEMANTICALLY_VERIFIED') throw new IpwaError(E.NOT_VERIFIED, `${id} is ${m.status}; refusing to run it`);
      const args = coerceArgs(m.spec, inputs);
      const t0 = performance.now();
      const raw = await exec.call(id, args);
      return { value: decodeResult(m.spec, raw), raw, ms: performance.now() - t0 };
    },
    /** Same as call() but for negative-control modules: runs even when FAILED, for display. */
    async callUnverified(id, inputs) {
      const m = modules.get(id);
      if (!m || m.error) throw new IpwaError(E.CAPABILITY_UNAVAILABLE, `${id} not loadable`);
      const args = coerceArgs(m.spec, inputs);
      return { raw: await exec.call(id, args) };
    },
  };
}
