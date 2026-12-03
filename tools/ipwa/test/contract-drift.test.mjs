import { fileURLToPath } from 'node:url';
// The Swift host cannot be compiled in this environment (no swiftc). These tests do not
// prove the Swift is correct; they only prove that its compiled-in allowlists, error codes,
// event names/payload keys and limits match the JSON contract and the JS runtime, so drift
// between the three is caught mechanically.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { spawnSync } from 'node:child_process';
import { IPWA_ERRORS as CODES } from '../../../ipwa/runtime/errors.js';

const root = new URL('../../../', import.meta.url);
const read = (p) => fs.readFileSync(new URL(p, root), 'utf8');
const contract = JSON.parse(read('ipwa/contracts/bridge.v1.json'));
const envelope = read('native/ios/Sources/IPWACore/BridgeEnvelope.swift');
const errSwift = read('native/ios/Sources/IPWACore/IPWAError.swift');
const hostKit = fs.readdirSync(new URL('native/ios/Sources/IPWAHostKit/', root)).map((f) => read(`native/ios/Sources/IPWAHostKit/${f}`)).join('\n');

test('Swift method allowlist == JSON contract methods', () => {
  const block = envelope.match(/static let methods: \[String: Set<String>\] = \[([\s\S]*?)\n {4}\]/)[1];
  const swift = {};
  for (const m of block.matchAll(/"([a-z.]+)": \[([^\]]*)\]/g)) swift[m[1]] = [...m[2].matchAll(/"(\w+)"/g)].map((x) => x[1]).sort();
  const json = Object.fromEntries(Object.entries(contract.capabilities).map(([k, v]) => [k, Object.keys(v.methods).sort()]));
  assert.deepEqual(swift, json);
});

test('every Swift capability class only dispatches contract methods', () => {
  const allowed = new Set(Object.values(contract.capabilities).flatMap((v) => Object.keys(v.methods)));
  const used = new Set([...hostKit.matchAll(/case "(\w+)"(?=[,:])/g), ...hostKit.matchAll(/method == "(\w+)"/g)].map((m) => m[1]));
  for (const m of ['hello', 'cancel']) used.delete(m); // $bridge control methods
  for (const m of used) assert.ok(allowed.has(m) || !/^[a-z][A-Za-z]+$/.test(m) || ['began', 'ended', 'audio', 'play', 'pause'].includes(m), `Swift dispatches ${m}, not in contract`);
});

test('Swift error codes ⊆ JS error codes; bridge-facing codes ⊆ contract.errors', () => {
  const swift = [...errSwift.matchAll(/case \w+ = "(IPWA_E_[A-Z_]+)"/g)].map((m) => m[1]);
  assert.ok(swift.length >= 10);
  const js = new Set(Object.values(CODES));
  for (const c of swift) assert.ok(js.has(c), `${c} missing in errors.js`);
  for (const c of contract.errors) assert.ok(swift.includes(c), `${c} in contract but not in Swift IPWAErrorCode`);
});

test('Swift events: names declared for their capability, payload keys within the event schema', () => {
  const emits = [...hostKit.matchAll(/emit\("([a-z.]+)", "([a-zA-Z.]+)", \[([^\n]*?)\]\)/g)];
  assert.ok(emits.length >= 8, `found ${emits.length} emit sites`);
  for (const [, cap, ev, payload] of emits) {
    assert.ok(contract.capabilities[cap]?.events?.includes(ev), `${cap} does not declare ${ev}`);
    const props = contract.eventSchemas[ev].properties ?? {};
    for (const k of [...payload.matchAll(/"(\w+)":/g)].map((m) => m[1])) assert.ok(k in props, `${ev} payload key ${k} not in schema`);
  }
});

test('limits: token pattern, message size, timeouts', () => {
  assert.equal(envelope.match(/tokenPattern = "([^"]+)"/)[1], contract.capabilities['audio.playback'].methods.load.args.properties.token.pattern);
  assert.equal(Number(envelope.match(/maxMessageBytes = ([\d_]+)/)[1].replace(/_/g, '')), contract.limits.maxMessageBytes);
  assert.equal(Number(envelope.match(/defaultTimeout: Duration = \.seconds\((\d+)\)/)[1]) * 1000, contract.limits.defaultTimeoutMs);
  assert.ok(Number(envelope.match(/\? \.seconds\((\d+)\)/)[1]) * 1000 <= contract.limits.maxTimeoutMs);
});

test('EQ: Swift accepted ranges match the contract band schema', () => {
  const band = contract.capabilities['audio.equalizer'].methods.setEqualizer.args.properties.bands.items.properties;
  const rng = (k) => hostKit.match(new RegExp(`double\\("${k}", min: ([-\\d._]+), max: ([-\\d._]+)\\)`)).slice(1).map((x) => Number(x.replace(/_/g, '')));
  for (const k of ['frequency', 'gainDb', 'bandwidthOct']) assert.deepEqual(rng(k), [band[k].minimum, band[k].maximum], k);
  assert.deepEqual(band.type.enum.sort(), ['highShelf', 'lowShelf', 'parametric']);
});

test('generated JSON Schemas are in sync with the runtime schema (gen-schema --check)', () => {
  const r = spawnSync(process.execPath, [fileURLToPath(new URL('tools/ipwa/gen-schema.mjs', root)), '--check'], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr + r.stdout);
});
