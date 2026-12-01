// IPWA panel: evidence UI for the runtime. Shows what was verified, lets the user call
// IPA-translated wasm with their own inputs and compares every result with the
// independent JS transcription of the Swift source. A mismatch is shown, never hidden.
import { createRuntime } from './runtime.js';
import { REFERENCES } from './ref-isywebkit.js';
import { compileModule, coerceArgs } from './wasm-core.js';
import { sha256Hex } from './wasm-host.js';

const $ = (id) => document.getElementById(id);
const el = (tag, attrs = {}, ...kids) => {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) if (k === 'class') n.className = v; else n.setAttribute(k, v);
  for (const k of kids) n.append(k instanceof Node ? k : document.createTextNode(String(k)));
  return n;
};
const cls = (status) => (status === 'SEMANTICALLY_VERIFIED' ? 'ok' : status === 'FAILED' || status === 'BLOCKED' ? 'bad' : 'warn');
const ROOT = new URL('../../', import.meta.url);

let rt;
try {
  rt = await createRuntime({ root: ROOT });
} catch (e) {
  $('pkg').replaceChildren(el('dt', {}, 'error'), el('dd', { class: 'bad' }, `${e.code || ''} ${e.message}`));
  throw e;
}

// --- package
const m = rt.manifest;
const ipa = m.provenance.sources.find((s) => s.kind === 'ipa');
const rows = [
  ['paquete', `${m.package.name} · ${m.package.id} ${m.package.version}`],
  ['formato', `${m.format} ${m.formatVersion} · runtime ${rt.version}`],
  ['digest', `${rt.digest}  (sha256 de integrity.sha256 — integridad, no autenticidad)`],
  ['host', rt.host.kind === 'native' ? `nativo: ${rt.host.name} ${rt.host.version} (${rt.host.platform})` : `navegador (${rt.host.reason})`],
  ['aislamiento wasm', rt.wasm.isolation],
  ['IPA', ipa ? `${ipa.name} · sha256 ${ipa.sha256} · ${ipa.signed ? 'firmado' : 'sin firmar'}` : '—'],
  ['fuentes', m.provenance.sources.filter((s) => s.kind === 'git').map((s) => `${s.repo.split('/').pop()}@${s.commit.slice(0, 7)}`).join(' · ')],
  ['carga', Object.values(rt.sources).includes('cache') ? 'parte desde caché offline' : 'red (verificada)'],
];
$('pkg').replaceChildren(...rows.flatMap(([k, v]) => [el('dt', {}, k), el('dd', {}, v)]));

// --- modules
const tbody = $('mods').querySelector('tbody');
const fails = [];
for (const mod of rt.wasm.modules.values()) {
  const kat = mod.kat ? `${mod.kat.passed}/${mod.kat.total}` : (mod.error || '—');
  tbody.append(el('tr', {},
    el('td', {}, el('code', {}, mod.spec.id)),
    el('td', {}, mod.spec.role || ''),
    el('td', {}, mod.spec.status),
    el('td', { class: cls(mod.status) }, mod.status),
    el('td', { class: mod.kat && mod.kat.failed.length === 0 ? 'ok' : 'bad' }, kat)));
  if (mod.kat) for (const f of mod.kat.failed) fails.push(`${mod.spec.id}: run(${f.args.join(', ')}) = ${f.got} ≠ ${f.expect}${f.tag ? ` [${f.tag}]` : ''}`);
}
if (fails.length) $('katfail').append(el('pre', { class: 'out bad' }, `KAT fallidos (${fails.length}):\n` + fails.slice(0, 12).join('\n')));

// --- invoke
const sel = $('mod');
for (const mod of rt.wasm.modules.values()) sel.append(el('option', { value: mod.spec.id }, `${mod.spec.id} (${mod.status})`));
const drawArgs = () => {
  const spec = rt.wasm.modules.get(sel.value).spec;
  const box = $('args');
  box.replaceChildren();
  for (const a of spec.args) {
    let input;
    if (a.type === 'enum') { input = el('select', { name: a.name }); for (const k of Object.keys(a.values)) input.append(el('option', { value: k }, k)); }
    else if (a.type === 'bool') { input = el('select', { name: a.name }); input.append(el('option', { value: 'true' }, 'true'), el('option', { value: 'false' }, 'false')); }
    else input = el('input', { name: a.name, value: '0', inputmode: 'numeric', autocomplete: 'off' });
    box.append(el('label', {}, `${a.name} (${a.type})`, input));
  }
};
sel.addEventListener('change', drawArgs);
drawArgs();

async function invoke() {
  const id = sel.value;
  const mod = rt.wasm.modules.get(id);
  const inputs = [...$('args').querySelectorAll('input,select')].map((i) => i.value);
  const out = $('out');
  try {
    const legacy = mod.status === 'FAILED';
    const r = legacy ? await rt.wasm.callUnverified(id, inputs) : await rt.wasm.call(id, inputs);
    const refFn = REFERENCES[id];
    const args = coerceArgs(mod.spec, inputs).slice(0, mod.spec.args.length);
    const ref = refFn ? refFn(...args) : null;
    const same = ref !== null && ref === r.raw;
    out.className = 'out ' + (same ? 'ok' : 'bad');
    out.textContent = [
      `${id}(${inputs.join(', ')})`,
      `wasm (IPA)        = ${r.raw}${r.value !== undefined && typeof r.value === 'boolean' ? ` → ${r.value}` : ''}${r.ms !== undefined ? `   [${r.ms.toFixed(2)} ms, ${rt.wasm.isolation.split(' ')[0]}]` : ''}`,
      `referencia (Swift→JS) = ${ref === null ? 'n/a' : ref}`,
      same ? '✓ coinciden' : `✗ DIVERGEN${legacy ? ' (módulo marcado FAILED: control negativo, se ejecuta sólo para mostrarlo)' : ''}`,
    ].join('\n');
  } catch (e) {
    out.className = 'out bad';
    out.textContent = `${e.code || 'error'}: ${e.message}`;
  }
}
$('inv').addEventListener('submit', (e) => { e.preventDefault(); invoke(); });
document.querySelectorAll('[data-preset]').forEach((b) => b.addEventListener('click', () => {
  if (!rt.wasm.modules.get(sel.value).spec.args.every((a) => a.type === 'i64') || rt.wasm.modules.get(sel.value).spec.args.length !== 3) sel.value = 'isywebkit.ip2pwa_probe';
  drawArgs();
  const vals = b.dataset.preset.split(',');
  $('args').querySelectorAll('input').forEach((i, k) => { i.value = vals[k]; });
  invoke();
}));

// --- capabilities
const ctb = $('caps').querySelector('tbody');
for (const c of rt.capabilities.list()) {
  const why = c.tried.map((t) => `${t.ok ? '✓' : '✗'} ${t.strategy}: ${t.reason}`).join('\n');
  ctb.append(el('tr', {}, el('td', {}, el('code', {}, `${c.id} v${c.version}`)), el('td', { class: c.available ? 'ok' : 'warn' }, c.strategy || '—'), el('td', { class: 'mut' }, el('pre', { class: 'out' }, why))));
}

// --- bridge
$('bridge').textContent = rt.bridge.connected
  ? `conectado: ${JSON.stringify(rt.host)}\ncapacidades declaradas: ${[...rt.bridge.declared.keys()].join(', ')}`
  : `sin host nativo. ${rt.host.reason}.\nNo hay mock: las estrategias nativas se resuelven como no disponibles.`;

// --- negative controls
const neg = $('neg');
const show = (label, fn) => async () => {
  try { const r = await fn(); neg.className = 'out bad'; neg.textContent = `${label}: ✗ NO se rechazó (${JSON.stringify(r, (k, v) => (typeof v === 'bigint' ? String(v) : v))})`; }
  catch (e) { neg.className = 'out ok'; neg.textContent = `${label}: ✓ rechazado → ${e.code}\n${e.message}`; }
};
$('neg-tamper').addEventListener('click', show('WASM alterado', async () => {
  const spec = rt.manifest.wasm.find((w) => w.id === 'isywebkit.ip2pwa_probe');
  const buf = new Uint8Array(await (await fetch(new URL(spec.path, ROOT), { cache: 'no-cache' })).arrayBuffer());
  buf[buf.length - 1] ^= 0x01;
  return compileModule(spec, buf.buffer, sha256Hex);
}));
$('neg-args').addEventListener('click', show('Argumentos inválidos', () => rt.wasm.call('isywebkit.ip2pwa_probe', ['9223372036854775808', '0', '0'])));
$('neg-native').addEventListener('click', show('Capacidad nativa ausente', () => rt.bridge.call('audio.playback', 'play', {})));
$('neg-method').addEventListener('click', show('Método fuera del contrato', () => rt.bridge.call('audio.playback', 'evaluateSwift', { code: 'exit(0)' })));
$('neg-legacy').addEventListener('click', show('WASM heredado de ISyMusic', () => rt.wasm.call('isymusic.legacy_ip2pwa_probe', ['0', '1', '-3'])));

window.__ipwaPanel = { ready: true, modules: [...rt.wasm.modules.values()].map((x) => ({ id: x.spec.id, status: x.status, kat: x.kat && [x.kat.passed, x.kat.total] })), caps: rt.capabilities.list().map((c) => [c.id, c.strategy]), host: rt.host.kind };
