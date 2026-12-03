// Dynamic capability resolution. For each capability the manifest gives an ordered list
// of strategies; the first one that is *actually available right now* wins. Every
// attempt is recorded with its reason, so the matrix shown to the user explains why a
// capability resolved the way it did. Nothing is ever reported as native unless the
// native host declared it in the bridge handshake.
const NATIVE = new Set(['swift-adapted', 'swift-original', 'linked-native']);

/**
 * @param {object} cap        manifest capability entry
 * @param {object} env        { bridge, webProbes: {capId: () => {ok, reason}}, wasmProbes: {capId: () => {ok, reason}}, fallbacks: {capId: string} }
 */
export function resolveCapability(cap, env) {
  const tried = [];
  for (const strategy of cap.resolution) {
    let ok = false;
    let reason = '';
    if (NATIVE.has(strategy)) {
      const d = env.bridge && env.bridge.declares(cap.id);
      if (!env.bridge || !env.bridge.connected) reason = 'no native host connected';
      else if (!d) reason = 'host did not declare this capability';
      else if (d.impl !== strategy) reason = `host implements it as ${d.impl}`;
      else if (d.version !== cap.version) reason = `host version ${d.version} != ${cap.version}`;
      else { ok = true; reason = `declared by ${env.bridge.host.name} ${env.bridge.host.version}`; }
    } else if (strategy === 'web') {
      const p = env.webProbes && env.webProbes[cap.id];
      const r = p ? safe(p) : { ok: false, reason: 'no web implementation' };
      ok = r.ok; reason = r.reason;
    } else if (strategy === 'wasm') {
      const p = env.wasmProbes && env.wasmProbes[cap.id];
      const r = p ? safe(p) : { ok: false, reason: 'no wasm implementation' };
      ok = r.ok; reason = r.reason;
    } else if (strategy === 'fallback') {
      const f = env.fallbacks && env.fallbacks[cap.id];
      ok = !!f; reason = f || 'no fallback defined';
    } else if (strategy === 'unavailable') {
      ok = true; reason = 'explicitly unavailable in this environment';
    }
    tried.push({ strategy, ok, reason });
    if (ok) return { id: cap.id, version: cap.version, required: cap.required, strategy, available: strategy !== 'unavailable', reason, tried };
  }
  return { id: cap.id, version: cap.version, required: cap.required, strategy: null, available: false, reason: 'no strategy available', tried };
}

function safe(p) {
  try { const r = p(); return { ok: !!(r && r.ok), reason: (r && r.reason) || '' }; } catch (e) { return { ok: false, reason: `probe threw: ${e.message}` }; }
}

export function resolveAll(manifest, env) {
  return manifest.capabilities.map((c) => resolveCapability(c, env));
}
