// Loaded by ISyMusic's index.html inside an IPWA package (the only change to the page
// besides the service-worker shell list; see provenance/patches/). Everything here is
// isolated: if the runtime fails, ISyMusic keeps working exactly as upstream.
import { createRuntime } from './runtime.js';
import { createNativeAudio } from './native-audio.js';

const ROOT = new URL('../../', import.meta.url); // package root (web/ipwa-runtime/ → /)

function waitForDebug(ms = 4000) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    const tick = () => {
      if (window.ISyMusicDebug) return resolve(window.ISyMusicDebug);
      if (Date.now() - t0 > ms) return resolve(null);
      setTimeout(tick, 50);
    };
    tick();
  });
}

function injectSettingsEntry(status) {
  const view = document.getElementById('view');
  const tabs = document.getElementById('tabs');
  if (!view || !tabs) return;
  const active = () => { const b = document.querySelector('#tabs button.on'); return b ? b.dataset.tab : null; };
  const inject = () => {
    if (active() !== 'settings') { view.querySelectorAll('[data-ipwa-entry]').forEach((n) => n.remove()); return; }
    if (view.querySelector('[data-ipwa-entry]')) return;
    const group = document.createElement('div');
    group.className = 'group';
    group.dataset.ipwaEntry = '1';
    const link = document.createElement('a');
    link.className = 'it';
    link.href = 'ipwa-runtime/panel.html';
    const b = document.createElement('b');
    b.textContent = 'IPWA · runtime híbrido';
    const s = document.createElement('span');
    s.textContent = status;
    link.append(b, s);
    group.appendChild(link);
    view.append(group);
  };
  new MutationObserver(inject).observe(view, { childList: true });
  new MutationObserver(() => setTimeout(inject, 0)).observe(tabs, { subtree: true, attributes: true, attributeFilter: ['class'] });
  tabs.addEventListener('click', () => setTimeout(inject, 0));
  inject();
}

(async () => {
  const element = document.getElementById('audio');
  const dbg = await waitForDebug();
  let rt;
  try {
    rt = await createRuntime({ root: ROOT, element, features: dbg ? dbg.features() : null });
  } catch (e) {
    console.warn('[ipwa] runtime unavailable:', e && e.message);
    window.IPWA_ERROR = Object.freeze({ code: e && e.code || 'unknown', message: String(e && e.message || e) });
    injectSettingsEntry(`no disponible: ${e && e.code || e}`);
    return;
  }
  const verified = [...rt.wasm.modules.values()].filter((m) => m.status === 'SEMANTICALLY_VERIFIED').length;
  const api = Object.freeze({
    version: rt.version,
    digest: rt.digest,
    host: rt.host,
    modules: () => [...rt.wasm.modules.values()].map((m) => ({ id: m.spec.id, role: m.spec.role || null, declared: m.spec.status, status: m.status, kat: m.kat && { passed: m.kat.passed, total: m.kat.total }, error: m.error })),
    call: (id, inputs) => rt.wasm.call(id, inputs),
    capabilities: rt.capabilities,
    audio: rt.audio,
    native: Object.freeze({ connected: rt.bridge.connected, call: (cap, method, args, opts) => rt.bridge.call(cap, method, args, opts) }),
    lifecycle: rt.lifecycle && Object.freeze({ decisions: () => rt.lifecycle.state.decisions.slice(), mode: rt.lifecycle.getMode, policy: rt.lifecycle.getPolicy }),
  });
  Object.defineProperty(window, 'IPWA', { value: api, writable: false, configurable: false });

  // Native DSP: the EQ and the orb only exist when the host really provides them.
  // The flags are what features.js exposes to ISyMusic; the event tells an already
  // rendered settings tab to re-evaluate. Nothing is enabled in a plain browser.
  const nd = createNativeAudio({ bridge: rt.bridge, audio: rt.audio, resolved: rt.capabilities.list() });
  Object.defineProperty(window, 'IPWA_NATIVE_AUDIO', { value: nd, writable: false, configurable: false });
  window.__IPWA_NATIVE_DSP = nd.eqAvailable();
  window.__IPWA_NATIVE_SPECTRUM = nd.spectrumAvailable();
  window.dispatchEvent(new CustomEvent('ipwa:capabilities', { detail: { eq: nd.eqAvailable(), spectrum: nd.spectrumAvailable() } }));

  console.info(`[ipwa] runtime ${rt.version} · host=${rt.host.kind} · wasm verified ${verified}/${rt.wasm.modules.size} · isolation=${rt.wasm.isolation} · eq=${nd.eqAvailable() ? 'native' : 'off'} · spectrum=${nd.spectrumAvailable() ? 'native' : 'off'}`);
  injectSettingsEntry(`${rt.host.kind === 'native' ? 'host nativo' : 'navegador'} · WASM del IPA verificado ${verified}/${rt.wasm.modules.size}`);
})();
