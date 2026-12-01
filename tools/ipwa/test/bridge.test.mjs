// Bridge + capability resolution + audio facade, against a TEST DOUBLE transport.
// These tests prove the JS side's policy (deny-by-default, validation, timeouts, typed
// errors, single owner). They prove NOTHING about native iOS behaviour.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { Bridge } from '../../../ipwa/runtime/bridge.js';
import { resolveAll } from '../../../ipwa/runtime/capabilities.js';
import { createAudioFacade } from '../../../ipwa/runtime/audio.js';
import { TestDoubleTransport, HELLO } from './helpers.mjs';

const contract = JSON.parse(fs.readFileSync(new URL('../../../ipwa/contracts/bridge.v1.json', import.meta.url)));
const STATE = (o = {}) => ({ owner: 'native', state: 'ready', position: 0, duration: 120, volume: 1, token: 'imp_ABCDEFGHIJKLMNOP', eqEnabled: false, ...o });
const CAPS = [
  { id: 'audio.playback', version: 1, impl: 'swift-adapted', permissions: {} },
  { id: 'audio.equalizer', version: 1, impl: 'swift-adapted', permissions: {} },
  { id: 'files.import', version: 1, impl: 'swift-adapted', permissions: { 'files.user-selected': 'denied' } },
];
const reply = (msg, result) => ({ v: 1, id: msg.id, ok: true, result });
const fail = (msg, code, message = 'x') => ({ v: 1, id: msg.id, ok: false, error: { code, message } });
const codeOf = async (p) => { try { await p; } catch (e) { return e.code; } return 'NO_ERROR'; };

function host(handlers = {}) {
  return new TestDoubleTransport((msg) => {
    if (msg.cap === '$bridge' && msg.method === 'hello') return reply(msg, HELLO(CAPS));
    if (msg.cap === '$bridge' && msg.method === 'cancel') return reply(msg, { cancelled: true });
    const h = handlers[`${msg.cap}.${msg.method}`];
    return h ? h(msg) : fail(msg, 'IPWA_E_METHOD_DENIED');
  });
}

test('no transport: everything native is unavailable, nothing is sent', async () => {
  const b = new Bridge({ contract });
  assert.equal(await b.hello(), null);
  assert.equal(await codeOf(b.call('audio.playback', 'play', {})), 'IPWA_E_CAPABILITY_UNAVAILABLE');
});

test('hello: validates the host reply, ignores unknown / wrong-version capabilities', async () => {
  const t = new TestDoubleTransport((m) => reply(m, HELLO([...CAPS, { id: 'shell.exec', version: 1, impl: 'linked-native', permissions: {} }, { id: 'audio.spectrum', version: 2, impl: 'swift-adapted', permissions: {} }])));
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  assert.ok(b.declares('audio.playback'));
  assert.equal(b.declares('shell.exec'), null);
  assert.equal(b.declares('audio.spectrum'), null);
  const bad = new Bridge({ contract, transport: new TestDoubleTransport((m) => reply(m, { protocol: 'ipwa.bridge.v0', host: {}, capabilities: [] })) });
  assert.equal(await codeOf(bad.hello()), 'IPWA_E_PROTOCOL');
});

test('valid call round-trips and the result is schema-checked', async () => {
  const b = new Bridge({ contract, transport: host({ 'audio.playback.seek': (m) => reply(m, STATE({ position: m.args.position })) }) });
  await b.hello();
  const st = await b.call('audio.playback', 'seek', { position: 42.5 });
  assert.equal(st.position, 42.5);
});

test('negative: fake-success adapter ({} for everything) → PROTOCOL', async () => {
  const b = new Bridge({ contract, transport: host({ 'audio.playback.play': (m) => reply(m, {}) }) });
  await b.hello();
  assert.equal(await codeOf(b.call('audio.playback', 'play', {})), 'IPWA_E_PROTOCOL');
});

test('negative: fake-success that claims web ownership with extra fields → PROTOCOL', async () => {
  const b = new Bridge({ contract, transport: host({ 'audio.playback.play': (m) => reply(m, { ...STATE(), nativeAccess: true }) }) });
  await b.hello();
  assert.equal(await codeOf(b.call('audio.playback', 'play', {})), 'IPWA_E_PROTOCOL');
});

test('negative: method outside the contract is never sent', async () => {
  const t = host();
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const before = t.sent.length;
  assert.equal(await codeOf(b.call('audio.playback', 'evaluateSwift', { code: 'exit(0)' })), 'IPWA_E_METHOD_DENIED');
  assert.equal(await codeOf(b.call('ui.webkit', 'eval', {})), 'IPWA_E_METHOD_DENIED');
  assert.equal(await codeOf(b.call('audio.playback', '__proto__', {})), 'IPWA_E_METHOD_DENIED');
  assert.equal(t.sent.length, before);
});

test('negative: capability not declared by host → CAPABILITY_UNAVAILABLE', async () => {
  const b = new Bridge({ contract, transport: host() });
  await b.hello();
  assert.equal(await codeOf(b.call('audio.spectrum', 'getSpectrum', { bins: 64 })), 'IPWA_E_CAPABILITY_UNAVAILABLE');
});

test('negative: invalid arguments never reach the host', async () => {
  const t = host();
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const before = t.sent.length;
  for (const args of [{ position: -1 }, { position: '10' }, { position: 1, extra: true }, {}]) {
    assert.equal(await codeOf(b.call('audio.playback', 'seek', args)), 'IPWA_E_INVALID_ARGS', JSON.stringify(args));
  }
  assert.equal(await codeOf(b.call('audio.playback', 'load', { token: '../../etc/passwd' })), 'IPWA_E_INVALID_ARGS');
  assert.equal(t.sent.length, before);
});

test('negative: permission denied (declared denied) is enforced client-side', async () => {
  const b = new Bridge({ contract, transport: host() });
  await b.hello();
  assert.equal(await codeOf(b.call('files.import', 'pick', { kind: 'audio' })), 'IPWA_E_PERMISSION_DENIED');
});

test('negative: host-side permission denial is passed through typed', async () => {
  const b = new Bridge({ contract, transport: host({ 'audio.equalizer.enableEqualizer': (m) => fail(m, 'IPWA_E_PERMISSION_DENIED', 'user said no') }) });
  await b.hello();
  assert.equal(await codeOf(b.call('audio.equalizer', 'enableEqualizer', { enabled: true })), 'IPWA_E_PERMISSION_DENIED');
});

test('negative: unknown host error code is not trusted → PROTOCOL', async () => {
  const b = new Bridge({ contract, transport: host({ 'audio.playback.play': (m) => fail(m, 'OK_TRUST_ME') }) });
  await b.hello();
  assert.equal(await codeOf(b.call('audio.playback', 'play', {})), 'IPWA_E_PROTOCOL');
});

test('negative: reply with a different id → PROTOCOL', async () => {
  const b = new Bridge({ contract, transport: host({ 'audio.playback.play': (m) => ({ ...reply(m, STATE()), id: m.id + 1 }) }) });
  await b.hello();
  assert.equal(await codeOf(b.call('audio.playback', 'play', {})), 'IPWA_E_PROTOCOL');
});

test('negative: bridge timeout → TIMEOUT and a cancel message is sent', async () => {
  const t = host({ 'audio.playback.play': () => new Promise(() => {}) });
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const t0 = Date.now();
  assert.equal(await codeOf(b.call('audio.playback', 'play', {}, { timeoutMs: 50 })), 'IPWA_E_TIMEOUT');
  assert.ok(Date.now() - t0 < 1000);
  await new Promise((r) => setTimeout(r, 10));
  assert.ok(t.sent.some((m) => m.cap === '$bridge' && m.method === 'cancel'));
  assert.equal(b.inFlight.size, 0);
});

test('cancellation via AbortSignal → CANCELLED', async () => {
  const t = host({ 'files.import.release': () => new Promise(() => {}) });
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const ac = new AbortController();
  const p = b.call('files.import', 'release', { token: 'imp_ABCDEFGHIJKLMNOP' }, { signal: ac.signal });
  setTimeout(() => ac.abort(), 10);
  assert.equal(await codeOf(p), 'IPWA_E_CANCELLED');
  assert.equal(await codeOf(b.call('files.import', 'release', { token: 'imp_ABCDEFGHIJKLMNOP' }, { signal: ac.signal })), 'IPWA_E_CANCELLED');
});

test('timeout bounds are part of the contract', async () => {
  const b = new Bridge({ contract, transport: host() });
  await b.hello();
  assert.equal(await codeOf(b.call('audio.playback', 'play', {}, { timeoutMs: 10 ** 9 })), 'IPWA_E_INVALID_ARGS');
});

test('events: only declared, schema-valid events reach listeners', async () => {
  const t = host();
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const seen = [];
  b.on('audio.interruption', (d) => seen.push(d));
  t.fire({ v: 1, event: 'audio.interruption', cap: 'audio.playback', data: { phase: 'began' } });
  t.fire({ v: 1, event: 'audio.interruption', cap: 'audio.playback', data: { phase: 'exploded' } });
  t.fire({ v: 1, event: 'lifecycle.phase', cap: 'lifecycle.foreground', data: { phase: 'active' } }); // cap not declared
  t.fire({ v: 1, event: 'eval', cap: 'audio.playback', data: {} });
  assert.deepEqual(seen, [{ phase: 'began' }]);
  assert.equal(b.rejectedEvents, 3);
});

// ---------------------------------------------------------------- capability resolution

const MANIFEST = { capabilities: [
  { id: 'audio.playback', version: 1, required: true, resolution: ['swift-adapted', 'web'] },
  { id: 'audio.equalizer', version: 1, required: false, resolution: ['swift-adapted', 'web', 'unavailable'] },
  { id: 'lifecycle.foreground', version: 1, required: false, resolution: ['wasm', 'web', 'unavailable'] },
  { id: 'audio.session.background', version: 1, required: false, resolution: ['swift-original', 'fallback', 'unavailable'] },
] };
const webProbes = { 'audio.playback': () => ({ ok: true, reason: '<audio>' }), 'audio.equalizer': () => ({ ok: false, reason: 'dsp=false' }), 'lifecycle.foreground': () => ({ ok: true, reason: 'visibility' }) };

test('resolution without native host: web / unavailable / wasm / fallback, with reasons', async () => {
  const b = new Bridge({ contract });
  await b.hello();
  const r = Object.fromEntries(resolveAll(MANIFEST, { bridge: b, webProbes, wasmProbes: { 'lifecycle.foreground': () => ({ ok: true, reason: 'KAT 4/4' }) }, fallbacks: { 'audio.session.background': 'mediaSession' } }).map((x) => [x.id, x]));
  assert.equal(r['audio.playback'].strategy, 'web');
  assert.equal(r['audio.playback'].tried[0].reason, 'no native host connected');
  assert.equal(r['audio.equalizer'].strategy, 'unavailable');
  assert.equal(r['audio.equalizer'].available, false);
  assert.equal(r['lifecycle.foreground'].strategy, 'wasm');
  assert.equal(r['audio.session.background'].strategy, 'fallback');
});

test('resolution with a host: native wins only when declared with the same impl kind', async () => {
  const b = new Bridge({ contract, transport: host() });
  await b.hello();
  const r = Object.fromEntries(resolveAll(MANIFEST, { bridge: b, webProbes, wasmProbes: { 'lifecycle.foreground': () => ({ ok: false, reason: 'KAT failed' }) } }).map((x) => [x.id, x]));
  assert.equal(r['audio.playback'].strategy, 'swift-adapted');
  assert.equal(r['audio.equalizer'].strategy, 'swift-adapted');
  assert.equal(r['lifecycle.foreground'].strategy, 'web', 'wasm with failed KAT is skipped');
  assert.equal(r['audio.session.background'].strategy, 'unavailable', 'host did not declare it; no fallback configured');
});

// ---------------------------------------------------------------- audio facade, single owner

function fakeElement() {
  return {
    paused: false, ended: false, currentTime: 33, duration: 200, readyState: 4, volume: 1, error: null,
    async play() { this.paused = false; }, pause() { this.paused = true; },
  };
}

test('audio: web owner by default; EQ/spectrum unavailable without native', async () => {
  const b = new Bridge({ contract });
  await b.hello();
  const el = fakeElement();
  const resolved = resolveAll(MANIFEST, { bridge: b, webProbes });
  const a = createAudioFacade({ bridge: b, element: el, resolved });
  assert.equal(a.owner(), 'web');
  assert.equal((await a.getState()).state, 'playing');
  assert.equal(await codeOf(a.setEqualizer({ bands: [], preampDb: 0 })), 'IPWA_E_CAPABILITY_UNAVAILABLE');
  assert.equal(await codeOf(a.load('imp_ABCDEFGHIJKLMNOP')), 'IPWA_E_CAPABILITY_UNAVAILABLE');
  assert.equal(await codeOf(a.transferToNative('imp_ABCDEFGHIJKLMNOP')), 'IPWA_E_CAPABILITY_UNAVAILABLE');
});

test('audio: setVolume ignored by the engine (iOS WebKit behaviour) is reported, not faked', async () => {
  const el = fakeElement();
  Object.defineProperty(el, 'volume', { get: () => 1, set: () => {} });
  const b = new Bridge({ contract });
  const a = createAudioFacade({ bridge: b, element: el, resolved: resolveAll(MANIFEST, { bridge: b, webProbes }) });
  assert.equal(await codeOf(a.setVolume(0.3)), 'IPWA_E_CAPABILITY_UNAVAILABLE');
});

test('audio: transfer web→native keeps position, pauses web, single owner', async () => {
  const calls = [];
  const t = host({
    'audio.playback.load': (m) => { calls.push(['load', m.args]); return reply(m, STATE({ position: m.args.startAt })); },
    'audio.playback.play': (m) => { calls.push(['play']); return reply(m, STATE({ state: 'playing', position: 33 })); },
    'audio.playback.getState': (m) => reply(m, STATE({ state: 'playing', position: 33.2 })),
  });
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const el = fakeElement();
  const a = createAudioFacade({ bridge: b, element: el, resolved: resolveAll(MANIFEST, { bridge: b, webProbes }) });
  const st = await a.transferToNative('imp_ABCDEFGHIJKLMNOP');
  assert.equal(a.owner(), 'native');
  assert.equal(el.paused, true, 'web element must not keep playing');
  assert.equal(calls[0][1].startAt, 33);
  assert.equal(st.state, 'playing');
  assert.equal(await codeOf(a.transferToNative('imp_ABCDEFGHIJKLMNOP')), 'IPWA_E_INVALID_ARGS');
});

test('audio: failed transfer rolls back to web and resumes', async () => {
  const t = host({
    'audio.playback.load': (m) => fail(m, 'IPWA_E_INVALID_ARGS', 'malformed audio'),
    'audio.playback.stop': (m) => reply(m, STATE({ state: 'stopped' })),
  });
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const el = fakeElement();
  const a = createAudioFacade({ bridge: b, element: el, resolved: resolveAll(MANIFEST, { bridge: b, webProbes }) });
  assert.equal(await codeOf(a.transferToNative('imp_ABCDEFGHIJKLMNOP')), 'IPWA_E_INVALID_ARGS');
  assert.equal(a.owner(), 'web');
  assert.equal(el.paused, false, 'web resumed after rollback');
  assert.equal(el.currentTime, 33);
});

test('audio: a host that loads but reports a web owner is rejected', async () => {
  const t = host({
    'audio.playback.load': (m) => reply(m, STATE({ owner: 'web' })),
    'audio.playback.stop': (m) => reply(m, STATE({ state: 'stopped' })),
  });
  const b = new Bridge({ contract, transport: t });
  await b.hello();
  const a = createAudioFacade({ bridge: b, element: fakeElement(), resolved: resolveAll(MANIFEST, { bridge: b, webProbes }) });
  assert.equal(await codeOf(a.transferToNative('imp_ABCDEFGHIJKLMNOP')), 'IPWA_E_PROTOCOL');
  assert.equal(a.owner(), 'web');
});
