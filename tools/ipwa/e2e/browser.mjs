#!/usr/bin/env node
// Browser E2E for an IPWA package served by tools/ipwa/serve.mjs, in real headless Chromium.
//
//   node tools/ipwa/e2e/browser.mjs --url http://127.0.0.1:8080 [--chromium PATH]
//
// Needs playwright-core and a Chromium binary. In the sandbox used for this work the
// binary came from the npm package @sparticuz/chromium (see docs/ipwa/REPRODUCE.md).
// This is Chromium on Linux, NOT WebKit on iOS: it demonstrates web-runtime behaviour,
// never native/iOS behaviour.
import { createRequire } from 'node:module';
import path from 'node:path';

const argv = process.argv.slice(2);
const opt = (k, d) => { const i = argv.indexOf(k); return i < 0 ? d : argv[i + 1]; };
const base = opt('--url', 'http://127.0.0.1:8080');
const modDir = opt('--modules', path.resolve('.local/chr/node_modules'));
const req = createRequire(path.join(modDir, 'x.js'));
const { chromium } = req('playwright-core');
// --chromium PATH | --chromium playwright (browser installed by `playwright install chromium`)
let exe = opt('--chromium');
const sparticuz = !exe;
if (exe === 'playwright') exe = undefined;
else if (!exe) { const s = req('@sparticuz/chromium'); exe = await (s.default || s).executablePath(); }
const jsonOut = opt('--json');

const results = [];
const check = (name, ok, detail = '') => { results.push({ name, ok: !!ok, detail }); console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ` — ${detail}` : ''}`); };

const browser = await chromium.launch({ executablePath: exe, args: ['--no-sandbox', '--autoplay-policy=no-user-gesture-required', '--disable-gpu', ...(sparticuz ? ['--single-process', '--no-zygote'] : [])] });
const ctx = await browser.newContext();
const errors = [];
const csp = [];
ctx.on('page', (p) => {
  p.on('pageerror', (e) => errors.push(`${p.url()}: ${e.message}`));
  p.on('console', (m) => { if (m.type() === 'error') errors.push(`${p.url()}: console: ${m.text()}`); if (/Content Security Policy/i.test(m.text())) csp.push(m.text()); });
});

try {
  // ---------- panel
  const panel = await ctx.newPage();
  await panel.goto(`${base}/web/ipwa-runtime/panel.html`);
  await panel.waitForFunction(() => window.__ipwaPanel && window.__ipwaPanel.ready, null, { timeout: 30000 });
  const info = await panel.evaluate(() => window.__ipwaPanel);
  const st = Object.fromEntries(info.modules.map((m) => [m.id, m]));
  check('panel: host is browser (no native bridge, nothing mocked)', info.host === 'browser', info.host);
  for (const id of ['isywebkit.should_relaunch_on_foreground', 'isywebkit.ip2pwa_probe', 'isywebkit.ip2pwa_fold']) {
    check(`panel: ${id} SEMANTICALLY_VERIFIED in browser worker`, st[id] && st[id].status === 'SEMANTICALLY_VERIFIED' && st[id].kat[0] === st[id].kat[1], st[id] && `${st[id].kat}`);
  }
  check('panel: legacy ISyMusic wasm detected FAILED by KAT', st['isymusic.legacy_ip2pwa_probe'] && st['isymusic.legacy_ip2pwa_probe'].status === 'FAILED', st['isymusic.legacy_ip2pwa_probe'] && `${st['isymusic.legacy_ip2pwa_probe'].kat}`);
  const caps = Object.fromEntries(info.caps);
  check('caps (panel page, no <audio>): required audio.playback stays unresolved, not faked', caps['audio.playback'] === null, String(caps['audio.playback']));
  check('caps: audio.equalizer → unavailable (FEATURES.dsp=false upstream)', caps['audio.equalizer'] === 'unavailable', String(caps['audio.equalizer']));
  check('caps: lifecycle.foreground → wasm', caps['lifecycle.foreground'] === 'wasm', String(caps['lifecycle.foreground']));
  check('caps: audio.session.background → fallback (Media Session only)', caps['audio.session.background'] === 'fallback', String(caps['audio.session.background']));

  // invoke with runtime inputs typed into the form
  await panel.selectOption('#mod', 'isywebkit.ip2pwa_probe');
  const inputs = panel.locator('#args input');
  await inputs.nth(0).fill('0'); await inputs.nth(1).fill('1'); await inputs.nth(2).fill('-3');
  await panel.click('#inv button[type=submit]');
  await panel.waitForFunction(() => /coinciden|DIVERGEN|IPWA_E/.test(document.getElementById('out').textContent));
  const out1 = await panel.textContent('#out');
  check('invoke: probe(0,1,-3) = 860740 from IPA wasm, matches reference', /= 860740/.test(out1) && /✓ coinciden/.test(out1), out1.split('\n')[1]);

  await panel.selectOption('#mod', 'isywebkit.should_relaunch_on_foreground');
  const sels = panel.locator('#args select');
  await sels.nth(0).selectOption('off'); await sels.nth(1).selectOption('true');
  await panel.click('#inv button[type=submit]');
  await panel.waitForFunction(() => /coinciden|DIVERGEN|IPWA_E/.test(document.getElementById('out').textContent) && /should_relaunch/.test(document.getElementById('out').textContent));
  const out2 = await panel.textContent('#out');
  check('invoke: shouldRelaunch(off, true) = false from IPA wasm', /= 0 → false/.test(out2) && /✓ coinciden/.test(out2), out2.split('\n')[1]);

  await panel.selectOption('#mod', 'isymusic.legacy_ip2pwa_probe');
  const li = panel.locator('#args input');
  await li.nth(0).fill('0'); await li.nth(1).fill('1'); await li.nth(2).fill('-3');
  await panel.click('#inv button[type=submit]');
  await panel.waitForFunction(() => /legacy/.test(document.getElementById('out').textContent));
  const out3 = await panel.textContent('#out');
  check('invoke: legacy wasm (0,1,-3) = 78625 shown as DIVERGEN', /= 78625/.test(out3) && /DIVERGEN/.test(out3), out3.split('\n')[1]);

  const negs = { 'neg-tamper': 'IPWA_E_HASH_MISMATCH', 'neg-args': 'IPWA_E_INVALID_ARGS', 'neg-native': 'IPWA_E_CAPABILITY_UNAVAILABLE', 'neg-method': 'IPWA_E_METHOD_DENIED', 'neg-legacy': 'IPWA_E_NOT_VERIFIED' };
  for (const [id, code] of Object.entries(negs)) {
    await panel.evaluate(() => { document.getElementById('neg').textContent = '…'; });
    await panel.click(`#${id}`);
    await panel.waitForFunction(() => document.getElementById('neg').textContent !== '…');
    const t = await panel.textContent('#neg');
    check(`negative: ${id} → ${code}`, t.includes('✓ rechazado') && t.includes(code), t.split('\n')[0]);
  }

  // ---------- wasm worker timeout: an infinite loop is killed, the worker respawns
  const to = await panel.evaluate(async () => {
    const { WorkerExec } = await import('./wasm-host.js');
    const mod = (body) => { const code = [0x00, ...body, 0x0b]; const fn = [code.length, ...code]; const sec = [0x01, ...fn];
      return new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 1, 8, 1, 0x60, 3, 0x7e, 0x7e, 0x7e, 1, 0x7e, 3, 2, 1, 0, 7, 7, 1, 3, 0x72, 0x75, 0x6e, 0, 0, 0x0a, sec.length, ...sec]).buffer; };
    const ex = new WorkerExec(new URL('./wasm-worker.js', location.href), 300);
    await ex.load('t.loop', mod([0x03, 0x40, 0x0c, 0x00, 0x0b, 0x42, 0x00]), 'run');
    await ex.load('t.add', mod([0x20, 0x00, 0x20, 0x01, 0x7c]), 'run');
    const t0 = performance.now(); let code = null;
    try { await ex.call('t.loop', [0n, 0n, 0n]); } catch (e) { code = e.code; }
    const ms = performance.now() - t0;
    const after = String(await ex.call('t.add', [2n, 3n, 0n]));
    ex.w.terminate();
    return { code, ms, after };
  });
  check('negative: infinite-loop wasm → IPWA_E_TIMEOUT, worker killed and respawned', to.code === 'IPWA_E_TIMEOUT' && to.ms < 2000 && to.after === '5', `${to.code} after ${Math.round(to.ms)} ms; next call = ${to.after}`);

  // ---------- unauthorized web code: remote script, inline script, remote frame (CSP)
  const cspBefore = csp.length;
  const errBefore = errors.length;
  const evil = await ctx.newPage();
  // test-only same-origin script (not in the package) that tries eval and new Function
  await evil.route('**/web/__e2e_eval_probe.js', (r) => r.fulfill({ contentType: 'text/javascript', body:
    "try { (0, eval)('1'); window.__evalProbe = 'allowed'; } catch (e) { try { new Function('return 1')(); window.__evalProbe = 'allowed'; } catch { window.__evalProbe = 'blocked'; } }" }));
  await evil.goto(`${base}/web/index.html`);
  await evil.waitForFunction(() => window.ISyMusicDebug && window.IPWA, null, { timeout: 30000 });
  const blocked = await evil.evaluate(async () => {
    const v = [];
    document.addEventListener('securitypolicyviolation', (e) => v.push(e.violatedDirective));
    const s1 = document.createElement('script'); s1.src = 'https://example.com/x.js'; document.head.append(s1);
    const s2 = document.createElement('script'); s2.textContent = 'window.__pwned = 1'; document.head.append(s2);
    const f = document.createElement('iframe'); f.src = 'https://example.com/'; document.body.append(f);
    // eval must be attempted by page-origin code: CDP Runtime.evaluate (page.evaluate) is
    // exempt from CSP eval checks, so testing eval directly here would be meaningless.
    const s3 = document.createElement('script'); s3.src = '/web/__e2e_eval_probe.js'; document.head.append(s3);
    await new Promise((r) => setTimeout(r, 500));
    const evalBlocked = window.__evalProbe === 'blocked';
    return { v, pwned: window.__pwned === 1, evalBlocked };
  });
  check('negative: remote <script> blocked by CSP', blocked.v.some((d) => d.startsWith('script-src')), blocked.v.join(','));
  check('negative: injected inline script not executed', !blocked.pwned);
  check('negative: eval() from page script blocked (no unsafe-eval)', blocked.evalBlocked, blocked.v.filter((d) => d.startsWith('script-src') && !d.endsWith('-elem')).join(',') || '');
  check('negative: remote iframe blocked (frame-src none)', blocked.v.some((d) => d.startsWith('frame-src')), blocked.v.join(','));
  await evil.close();
  csp.length = cspBefore; // the violations above were intentional
  errors.length = errBefore;

  // ---------- malformed audio: the facade must report an error, never a fake "playing"
  const fx = (await import(new URL('../../../fixtures/dsp/gen-fixtures.mjs', import.meta.url))).fixtures();
  const malformed = {};
  for (const name of ['neg-not-audio.wav', 'neg-truncated-header.wav']) malformed[name] = [...fx.get(name)];
  const audioPage = await ctx.newPage();
  await audioPage.goto(`${base}/web/index.html`);
  await audioPage.waitForFunction(() => window.ISyMusicDebug && window.IPWA && window.IPWA.audio, null, { timeout: 30000 });
  const bad = await audioPage.evaluate(async (files) => {
    const el = document.getElementById('audio');
    const out = {};
    for (const [name, bytes] of Object.entries(files)) {
      const url = URL.createObjectURL(new Blob([new Uint8Array(bytes)], { type: 'audio/wav' }));
      el.src = url;
      let playErr = null;
      try { await el.play(); } catch (e) { playErr = e.name; }
      await new Promise((r) => setTimeout(r, 300));
      const st = await window.IPWA.audio.getState();
      out[name] = { state: st.state, owner: st.owner, mediaError: el.error && el.error.code, playErr };
      URL.revokeObjectURL(url);
    }
    el.removeAttribute('src'); el.load();
    return out;
  }, malformed);
  for (const [name, r] of Object.entries(bad)) {
    check(`negative: malformed audio ${name} → state "error", not "playing"`, r.state === 'error' && r.mediaError > 0, JSON.stringify(r));
  }
  await audioPage.close();
  errors.length = errBefore; // the media decode errors above were intentional

  // ---------- ISyMusic itself, with the runtime booted inside it
  const app = await ctx.newPage();
  await app.goto(`${base}/web/index.html`);
  await app.waitForFunction(() => window.ISyMusicDebug && window.IPWA, null, { timeout: 30000 });
  const appInfo = await app.evaluate(() => ({ build: window.ISyMusicDebug.build, features: window.ISyMusicDebug.features(), mods: window.IPWA.modules(), host: window.IPWA.host.kind }));
  check('ISyMusic boots (ISyMusicDebug present) with IPWA runtime', !!appInfo.build && appInfo.mods.length === 4, `build ${appInfo.build.short} dsp=${appInfo.features.dsp}`);
  const appCaps = await app.evaluate(() => Object.fromEntries(window.IPWA.capabilities.list().map((c) => [c.id, c.strategy])));
  check('caps (ISyMusic page): audio.playback → web (ISyMusic <audio> owns playback)', appCaps['audio.playback'] === 'web', String(appCaps['audio.playback']));
  check('caps (ISyMusic page): files.import → web (ISyMusic importer)', appCaps['files.import'] === 'web', String(appCaps['files.import']));
  check('caps (ISyMusic page): audio.spectrum → unavailable', appCaps['audio.spectrum'] === 'unavailable', String(appCaps['audio.spectrum']));
  const callRes = await app.evaluate(async () => {
    const a = await window.IPWA.call('isywebkit.should_relaunch_on_foreground', ['relaunchIfPlaying', true]);
    const b = await window.IPWA.call('isywebkit.ip2pwa_probe', ['7', '11', '13']);
    let c = null; try { await window.IPWA.call('isywebkit.should_relaunch_on_foreground', ['sometimes', true]); } catch (e) { c = e.code; }
    return { a: a.value, b: String(b.raw), c };
  });
  check('ISyMusic: IPWA.call(relaunch, [relaunchIfPlaying, true]) = true', callRes.a === true);
  check('ISyMusic: IPWA.call(probe, 7 11 13) = 868205', callRes.b === '868205', callRes.b);
  check('ISyMusic: enum outside domain → IPWA_E_INVALID_ARGS', callRes.c === 'IPWA_E_INVALID_ARGS', String(callRes.c));

  // lifecycle: real <audio> playing a generated tone, page hidden → visible
  const life = await app.evaluate(async () => {
    const sr = 8000, n = sr * 4; const buf = new ArrayBuffer(44 + n * 2); const v = new DataView(buf);
    const w = (o, s) => { for (let i = 0; i < s.length; i++) v.setUint8(o + i, s.charCodeAt(i)); };
    w(0, 'RIFF'); v.setUint32(4, 36 + n * 2, true); w(8, 'WAVE'); w(12, 'fmt '); v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true);
    v.setUint32(24, sr, true); v.setUint32(28, sr * 2, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true); w(36, 'data'); v.setUint32(40, n * 2, true);
    for (let i = 0; i < n; i++) v.setInt16(44 + i * 2, Math.round(3000 * Math.sin(2 * Math.PI * 440 * i / sr)), true);
    const audio = document.getElementById('audio');
    audio.src = URL.createObjectURL(new Blob([buf], { type: 'audio/wav' }));
    await audio.play();
    await new Promise((r) => setTimeout(r, 300));
    let vis = 'visible';
    Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => vis });
    const cycle = async () => {
      vis = 'hidden'; document.dispatchEvent(new Event('visibilitychange'));
      audio.pause(); // what WebKit/iOS may do to a backgrounded page
      await new Promise((r) => setTimeout(r, 50));
      vis = 'visible'; document.dispatchEvent(new Event('visibilitychange'));
      await new Promise((r) => setTimeout(r, 400));
      return window.IPWA.lifecycle.decisions()[0];
    };
    const advisory = await cycle();
    const pausedAfterAdvisory = audio.paused;
    localStorage.setItem('ipwa.lifecycle.mode', 'act');
    if (audio.paused) await audio.play();
    await new Promise((r) => setTimeout(r, 200));
    const act = await cycle();
    const playingAfterAct = !audio.paused;
    localStorage.setItem('ipwa.lifecycle.mode', 'advisory');
    audio.pause();
    return { advisory, pausedAfterAdvisory, act, playingAfterAct };
  });
  check('lifecycle advisory: wasm decision=true, ISyMusic not touched', life.advisory && life.advisory.decision === true && life.advisory.acted === false && life.pausedAfterAdvisory, JSON.stringify(life.advisory && life.advisory.inputs));
  check('lifecycle act: wasm decision=true → owner element resumed', life.act && life.act.decision === true && life.act.acted === true && life.playingAfterAct);

  // ---------- offline: reload with the network cut
  await app.waitForTimeout(1500); // let the ISyMusic service worker finish installing
  const swReady = await app.evaluate(async () => !!(navigator.serviceWorker && (await navigator.serviceWorker.getRegistration())));
  await ctx.setOffline(true);
  const off = await ctx.newPage();
  let offOk = false; let offDetail = '';
  try {
    await off.goto(`${base}/web/ipwa-runtime/panel.html`, { timeout: 15000 });
    await off.waitForFunction(() => window.__ipwaPanel && window.__ipwaPanel.ready, null, { timeout: 20000 });
    const o = await off.evaluate(() => window.__ipwaPanel.modules.filter((m) => m.status === 'SEMANTICALLY_VERIFIED').length);
    offOk = o === 3; offDetail = `verified ${o}/3 offline (sw registered: ${swReady})`;
  } catch (e) { offDetail = `sw registered: ${swReady}; ${e.message.split('\n')[0]}`; }
  check('offline: panel + IPA wasm verified with network cut', offOk, offDetail);
  await ctx.setOffline(false);

  check('no CSP violations', csp.length === 0, csp.slice(0, 2).join(' | '));
  const realErrors = errors.filter((e) => !/net::ERR_INTERNET_DISCONNECTED|Failed to load resource|ERR_NAME_NOT_RESOLVED/.test(e));
  check('no uncaught page errors', realErrors.length === 0, realErrors.slice(0, 3).join(' | '));
} finally {
  await browser.close();
}
const failed = results.filter((r) => !r.ok);
console.log(`\n${results.length - failed.length}/${results.length} browser checks passed (Chromium ${browser.version()})`);
if (jsonOut) (await import('node:fs')).writeFileSync(jsonOut, JSON.stringify({ url: base, browser: browser.version(), passed: results.length - failed.length, total: results.length, results }, null, 2) + '\n');
process.exit(failed.length ? 1 : 0);
