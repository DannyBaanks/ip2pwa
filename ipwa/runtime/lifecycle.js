// Foreground relaunch decision, computed by code translated from the ISyWebKit IPA:
// shouldRelaunchOnForeground(policy:wasPlayingWhenLeaving:) (Browser/AudioSessionPlan.swift).
//
// The decision function is the wasm; this file only gathers the inputs at runtime
// (policy chosen by the user, and whether ISyMusic's <audio> was playing when the page
// was hidden) and, ONLY in "act" mode, asks the existing owner to resume. Default mode
// is "advisory": decisions are logged and shown, ISyMusic behaviour is unchanged.
const MODE_KEY = 'ipwa.lifecycle.mode';
const POLICY_KEY = 'ipwa.lifecycle.policy';
const MODULE = 'isywebkit.should_relaunch_on_foreground';

export function installLifecycle({ doc = document, element, wasm, storage = globalThis.localStorage, log = () => {} }) {
  const state = { wasPlayingWhenLeaving: null, decisions: [] };
  const getMode = () => (storage && storage.getItem(MODE_KEY) === 'act' ? 'act' : 'advisory');
  const getPolicy = () => (storage && storage.getItem(POLICY_KEY) === 'off' ? 'off' : 'relaunchIfPlaying');
  const push = (d) => { state.decisions.unshift(d); state.decisions.length = Math.min(state.decisions.length, 20); log(d); };

  const onVisibility = async () => {
    if (!element) return;
    if (doc.visibilityState === 'hidden') {
      state.wasPlayingWhenLeaving = !element.paused && !element.ended;
      return;
    }
    if (state.wasPlayingWhenLeaving === null) return;
    const inputs = [getPolicy(), state.wasPlayingWhenLeaving];
    const d = { at: new Date().toISOString(), module: MODULE, inputs, mode: getMode(), decision: null, acted: false, error: null };
    try {
      const r = await wasm.call(MODULE, inputs);
      d.decision = r.value;
      if (d.decision && d.mode === 'act' && element.paused && !element.ended) {
        await element.play();
        d.acted = true;
      }
    } catch (e) {
      d.error = e.code || String(e);
    }
    state.wasPlayingWhenLeaving = null;
    push(d);
  };
  doc.addEventListener('visibilitychange', onVisibility);
  return {
    state,
    getMode, getPolicy,
    setMode: (m) => storage && storage.setItem(MODE_KEY, m === 'act' ? 'act' : 'advisory'),
    setPolicy: (p) => storage && storage.setItem(POLICY_KEY, p === 'off' ? 'off' : 'relaunchIfPlaying'),
    simulate: async (policy, wasPlaying) => {
      const r = await wasm.call(MODULE, [policy, wasPlaying]);
      return r.value;
    },
    uninstall: () => doc.removeEventListener('visibilitychange', onVisibility),
  };
}
