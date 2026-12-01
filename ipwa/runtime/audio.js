// Audio facade with a single-owner invariant.
//
// Exactly one engine owns playback at any time:
//   - 'web'    → ISyMusic's own <audio id="audio"> element (the default, and the only
//                owner in a plain browser);
//   - 'native' → the host's AVAudioEngine adapter, reached through the bridge.
// The visualizer and every other consumer only *read* state/spectrum; they never own.
// transferToNative() moves position/playing state web→native and rolls back on failure,
// so there is never a moment with two engines playing or with none after an error.
import { IpwaError, IPWA_ERRORS as E } from './errors.js';

export function createAudioFacade({ bridge, element, resolved, log = () => {} }) {
  let owner = element ? 'web' : null;
  const cap = (id) => resolved.find((r) => r.id === id) || null;
  const unavailable = (id, why) => new IpwaError(E.CAPABILITY_UNAVAILABLE, `${id}: ${why}`);
  const nativeOwns = () => owner === 'native';

  const webState = () => {
    if (!element) throw unavailable('audio.playback', 'no <audio> element');
    const st = element.error ? 'error' : element.ended ? 'stopped' : element.paused ? (element.currentTime > 0 ? 'paused' : (element.readyState >= 2 ? 'ready' : 'idle')) : 'playing';
    return {
      owner: 'web', state: st,
      position: Number.isFinite(element.currentTime) ? element.currentTime : 0,
      duration: Number.isFinite(element.duration) ? element.duration : null,
      volume: element.volume, token: null, eqEnabled: false,
    };
  };

  const api = {
    owner: () => owner,
    async getState() { return nativeOwns() ? bridge.call('audio.playback', 'getState', {}) : webState(); },
    async play() {
      if (nativeOwns()) return bridge.call('audio.playback', 'play', {});
      if (!element) throw unavailable('audio.playback', 'no owner');
      await element.play();
      return webState();
    },
    async pause() {
      if (nativeOwns()) return bridge.call('audio.playback', 'pause', {});
      if (!element) throw unavailable('audio.playback', 'no owner');
      element.pause();
      return webState();
    },
    async stop() {
      if (nativeOwns()) return bridge.call('audio.playback', 'stop', {});
      if (!element) throw unavailable('audio.playback', 'no owner');
      element.pause(); element.currentTime = 0;
      return webState();
    },
    async seek(position) {
      if (nativeOwns()) return bridge.call('audio.playback', 'seek', { position });
      if (!element) throw unavailable('audio.playback', 'no owner');
      if (!(typeof position === 'number' && position >= 0)) throw new IpwaError(E.INVALID_ARGS, 'position must be a number >= 0');
      element.currentTime = position;
      return webState();
    },
    async setVolume(volume) {
      if (nativeOwns()) return bridge.call('audio.playback', 'setVolume', { volume });
      if (!(typeof volume === 'number' && volume >= 0 && volume <= 1)) throw new IpwaError(E.INVALID_ARGS, 'volume must be in [0,1]');
      const before = element.volume;
      element.volume = volume;
      // iOS WebKit ignores HTMLMediaElement.volume (hardware buttons only). Report it.
      if (Math.abs(element.volume - volume) > 1e-6) { element.volume = before; throw unavailable('audio.playback.setVolume', 'this WebKit ignores element.volume'); }
      return webState();
    },
    async load(token, opts = {}) {
      if (nativeOwns()) return bridge.call('audio.playback', 'load', { token, ...opts });
      throw unavailable('audio.playback.load', 'web owner: tracks are loaded by ISyMusic\'s own loader (OPFS/IndexedDB); import tokens only exist in the native host');
    },
    async setEqualizer(spec) {
      const r = cap('audio.equalizer');
      if (r && ['swift-adapted', 'swift-original', 'linked-native'].includes(r.strategy)) return bridge.call('audio.equalizer', 'setEqualizer', spec);
      throw unavailable('audio.equalizer', r ? r.reason : 'not declared in the manifest');
    },
    async enableEqualizer(enabled) {
      const r = cap('audio.equalizer');
      if (r && ['swift-adapted', 'swift-original', 'linked-native'].includes(r.strategy)) return bridge.call('audio.equalizer', 'enableEqualizer', { enabled });
      throw unavailable('audio.equalizer', r ? r.reason : 'not declared in the manifest');
    },
    async getSpectrum(bins = 64) {
      const r = cap('audio.spectrum');
      if (r && ['swift-adapted', 'swift-original', 'linked-native'].includes(r.strategy)) return bridge.call('audio.spectrum', 'getSpectrum', { bins });
      throw unavailable('audio.spectrum', r ? r.reason : 'not declared in the manifest');
    },
    /**
     * Hand playback from the web element to the native engine. `token` comes from
     * files.import.pick (Swift cannot read the page's OPFS; the user re-selects the file
     * through the system picker, which yields a token bound to a sandboxed copy).
     */
    async transferToNative(token, meta = {}) {
      if (owner === 'native') throw new IpwaError(E.INVALID_ARGS, 'native already owns playback');
      const r = cap('audio.playback');
      if (!r || !['swift-adapted', 'swift-original', 'linked-native'].includes(r.strategy)) throw unavailable('audio.playback', 'native strategy not resolved');
      const wasPlaying = element ? !element.paused : false;
      const startAt = element && Number.isFinite(element.currentTime) ? element.currentTime : 0;
      if (element) element.pause();
      try {
        const st = await bridge.call('audio.playback', 'load', { token, startAt, ...meta });
        if (st.owner !== 'native') throw new IpwaError(E.PROTOCOL, 'host reports a non-native owner after load');
        if (wasPlaying) await bridge.call('audio.playback', 'play', {});
        owner = 'native';
        log({ kind: 'transfer', to: 'native', startAt, wasPlaying });
        return await bridge.call('audio.playback', 'getState', {});
      } catch (e) {
        // rollback: web keeps ownership and resumes exactly where it was
        try { await bridge.call('audio.playback', 'stop', {}, { timeoutMs: 1000 }); } catch { /* host may be gone */ }
        if (element && wasPlaying) { try { element.currentTime = startAt; await element.play(); } catch { /* autoplay policy */ } }
        log({ kind: 'transfer-failed', error: e.code || String(e) });
        throw e;
      }
    },
    async transferToWeb() {
      if (owner !== 'native') throw new IpwaError(E.INVALID_ARGS, 'web already owns playback');
      const st = await bridge.call('audio.playback', 'getState', {});
      await bridge.call('audio.playback', 'stop', {});
      owner = 'web';
      if (element) { element.currentTime = st.position; if (st.state === 'playing') { try { await element.play(); } catch { /* user gesture */ } } }
      log({ kind: 'transfer', to: 'web', position: st.position });
      return webState();
    },
  };
  return Object.freeze(api);
}
