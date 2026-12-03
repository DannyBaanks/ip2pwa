// Dedicated worker that executes IPA-translated wasm. Isolation from the page means a
// runaway or hostile module can be killed (terminate) on timeout without freezing the UI.
// Receives bytes that the main thread already hash-checked; compiles with NO imports.
const instances = new Map();

self.onmessage = async (ev) => {
  const m = ev.data;
  try {
    if (m.type === 'load') {
      const mod = await WebAssembly.compile(m.bytes);
      if (WebAssembly.Module.imports(mod).length) throw new Error('module requests imports');
      const inst = await WebAssembly.instantiate(mod, {});
      if (typeof inst.exports[m.export] !== 'function') throw new Error(`no export ${m.export}`);
      instances.set(m.id, inst.exports[m.export]);
      self.postMessage({ callId: m.callId, ok: true });
    } else if (m.type === 'call') {
      const fn = instances.get(m.id);
      if (!fn) throw new Error(`module ${m.id} not loaded`);
      const r = fn(BigInt(m.args[0]), BigInt(m.args[1]), BigInt(m.args[2]));
      self.postMessage({ callId: m.callId, ok: true, value: String(r), type: typeof r });
    }
  } catch (e) {
    self.postMessage({ callId: m.callId, ok: false, error: String(e && e.message || e) });
  }
};
