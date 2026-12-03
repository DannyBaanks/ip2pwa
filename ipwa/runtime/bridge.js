// IPWA JS↔native bridge, protocol ipwa.bridge.v1.
//
// Deny-by-default on the JS side too: a call is only *sent* if the contract defines the
// capability+method, the host declared the capability in `hello`, the declared
// permission is granted and the arguments validate. Replies are validated against the
// contract's result schema, so a host that answers `{ok:true}` to everything (the
// "fake success adapter" negative control) is rejected with IPWA_E_PROTOCOL.
//
// Transports:
//  - WebKitTransport: window.webkit.messageHandlers.ipwa (WKScriptMessageHandlerWithReply)
//    + window.__ipwaNativeEvent(json) for host→page events. Only present inside the
//    native host; the host itself only answers the main frame of ipwa://app.
//  - none: in a plain browser there is no native host. All native strategies then
//    resolve as unavailable — nothing is mocked.
//  Test doubles live in tools/ipwa/test only and are never packaged.
import { IpwaError, IPWA_ERRORS as E } from './errors.js';
import { validateSchema } from './schema-lite.js';

const BRIDGE_CODES = new Set([E.INVALID_ARGS, E.CAPABILITY_UNAVAILABLE, E.PERMISSION_DENIED, E.METHOD_DENIED, E.TIMEOUT, E.CANCELLED, E.PROTOCOL, E.NATIVE_FAILURE, E.ORIGIN_DENIED, E.VERSION]);

export class WebKitTransport {
  static available(win = globalThis) {
    return !!(win.webkit && win.webkit.messageHandlers && win.webkit.messageHandlers.ipwa && typeof win.webkit.messageHandlers.ipwa.postMessage === 'function');
  }
  constructor(win = globalThis) {
    this.win = win;
    this.handler = win.webkit.messageHandlers.ipwa;
    this.listeners = new Set();
    // host → page events. Defined non-writable so page code cannot swap the sink later.
    if (!Object.prototype.hasOwnProperty.call(win, '__ipwaNativeEvent')) {
      Object.defineProperty(win, '__ipwaNativeEvent', {
        value: (json) => { for (const l of this.listeners) l(json); },
        writable: false, configurable: false,
      });
    }
  }
  async send(message) {
    // WKScriptMessageHandlerWithReply returns a Promise resolving to the reply string.
    const reply = await this.handler.postMessage(JSON.stringify(message));
    return typeof reply === 'string' ? JSON.parse(reply) : reply;
  }
  onEvent(fn) { this.listeners.add((json) => fn(typeof json === 'string' ? JSON.parse(json) : json)); }
}

export class Bridge {
  constructor({ contract, transport = null, timers = globalThis }) {
    if (!contract || contract.contract !== 'ipwa.bridge.v1') throw new IpwaError(E.VERSION, 'bridge contract missing or not ipwa.bridge.v1');
    this.contract = contract;
    this.transport = transport;
    this.timers = timers;
    this.declared = new Map(); // capId -> {version, impl, permissions}
    this.host = null;
    this.helloError = null;
    this.nextId = 1;
    this.inFlight = new Map();
    this.handlers = new Map(); // event -> Set
    this.rejectedEvents = 0;
    if (transport && transport.onEvent) transport.onEvent((m) => this._event(m));
  }

  get connected() { return this.host !== null; }

  /** Negotiate with the host. Without a transport this records "no native host". */
  async hello({ timeoutMs = 3000 } = {}) {
    if (!this.transport) { this.helloError = 'no native host (plain browser)'; return null; }
    let res;
    try {
      res = await this._send({ v: 1, id: this.nextId++, cap: '$bridge', method: 'hello', args: { protocol: 'ipwa.bridge.v1' } }, timeoutMs, null);
    } catch (e) {
      this.helloError = e.message;
      throw e;
    }
    const errs = validateSchema(this.contract.hello.result, res, this.contract);
    if (errs.length) { this.helloError = errs.join('; '); throw new IpwaError(E.PROTOCOL, `hello: ${errs.slice(0, 4).join('; ')}`); }
    for (const c of res.capabilities) {
      const def = this.contract.capabilities[c.id];
      if (!def) continue; // host offers something the contract does not know: ignored (deny)
      if (c.version !== def.version) continue; // version mismatch: not usable
      this.declared.set(c.id, { version: c.version, impl: c.impl, permissions: { ...c.permissions } });
    }
    this.host = res.host;
    return res;
  }

  declares(capId) { return this.declared.get(capId) || null; }

  on(event, fn) {
    if (!this.handlers.has(event)) this.handlers.set(event, new Set());
    this.handlers.get(event).add(fn);
    return () => this.handlers.get(event).delete(fn);
  }

  _event(msg) {
    // {v:1, event, cap, data}
    const schema = msg && this.contract.eventSchemas[msg.event];
    const cap = msg && this.contract.capabilities[msg.cap];
    if (!msg || msg.v !== 1 || !schema || !cap || !cap.events.includes(msg.event) || !this.declared.has(msg.cap) ||
        validateSchema(schema, msg.data, this.contract).length) {
      this.rejectedEvents += 1;
      return;
    }
    for (const fn of this.handlers.get(msg.event) || []) {
      try { fn(msg.data); } catch (e) { void e; }
    }
  }

  /**
   * call(capId, method, args, {timeoutMs, signal}) -> validated result.
   */
  async call(capId, method, args = {}, { timeoutMs, signal } = {}) {
    const cap = Object.prototype.hasOwnProperty.call(this.contract.capabilities, capId) ? this.contract.capabilities[capId] : null;
    if (!cap) throw new IpwaError(E.METHOD_DENIED, `capability ${capId} is not in ipwa.bridge.v1`);
    const def = Object.prototype.hasOwnProperty.call(cap.methods, method) ? cap.methods[method] : null;
    if (!def) throw new IpwaError(E.METHOD_DENIED, `${capId}.${method} is not in ipwa.bridge.v1`);
    const decl = this.declared.get(capId);
    if (!this.transport || !decl) throw new IpwaError(E.CAPABILITY_UNAVAILABLE, `${capId}: no native implementation declared by the host`);
    if (def.permission) {
      const st = decl.permissions[def.permission];
      if (st === 'denied' || st === undefined) throw new IpwaError(E.PERMISSION_DENIED, `${capId}.${method}: permission ${def.permission} is ${st || 'not declared'}`);
    }
    const aerrs = validateSchema(def.args, args, this.contract);
    if (aerrs.length) throw new IpwaError(E.INVALID_ARGS, `${capId}.${method}: ${aerrs.slice(0, 4).join('; ')}`, aerrs);
    const lim = this.contract.limits;
    const t = timeoutMs === undefined ? lim.defaultTimeoutMs : timeoutMs;
    if (!(t > 0 && t <= lim.maxTimeoutMs)) throw new IpwaError(E.INVALID_ARGS, `timeout ${t} outside (0, ${lim.maxTimeoutMs}]`);
    if (this.inFlight.size >= lim.maxInFlight) throw new IpwaError(E.NATIVE_FAILURE, 'too many calls in flight');
    const msg = { v: 1, id: this.nextId++, cap: capId, method, args };
    if (JSON.stringify(msg).length > lim.maxMessageBytes) throw new IpwaError(E.INVALID_ARGS, 'message too large');
    const result = await this._send(msg, t, signal);
    const rerrs = validateSchema(def.result, result, this.contract);
    if (rerrs.length) throw new IpwaError(E.PROTOCOL, `${capId}.${method}: host reply does not match the contract: ${rerrs.slice(0, 4).join('; ')}`, rerrs);
    return result;
  }

  _send(msg, timeoutMs, signal) {
    return new Promise((resolve, reject) => {
      if (signal && signal.aborted) { reject(new IpwaError(E.CANCELLED, `${msg.cap}.${msg.method} cancelled before send`)); return; }
      let done = false;
      const finish = (fn, v) => {
        if (done) return;
        done = true;
        this.timers.clearTimeout(timer);
        if (signal) signal.removeEventListener('abort', onAbort);
        this.inFlight.delete(msg.id);
        fn(v);
      };
      const cancelRemote = () => { this.transport.send({ v: 1, id: this.nextId++, cap: '$bridge', method: 'cancel', args: { id: msg.id } }).catch(() => {}); };
      const onAbort = () => { cancelRemote(); finish(reject, new IpwaError(E.CANCELLED, `${msg.cap}.${msg.method} cancelled`)); };
      const timer = this.timers.setTimeout(() => { cancelRemote(); finish(reject, new IpwaError(E.TIMEOUT, `${msg.cap}.${msg.method} timed out after ${timeoutMs} ms`)); }, timeoutMs);
      if (signal) signal.addEventListener('abort', onAbort, { once: true });
      this.inFlight.set(msg.id, msg);
      Promise.resolve().then(() => this.transport.send(msg)).then((reply) => {
        if (!reply || reply.v !== 1 || reply.id !== msg.id || typeof reply.ok !== 'boolean') {
          finish(reject, new IpwaError(E.PROTOCOL, `${msg.cap}.${msg.method}: malformed reply envelope`));
        } else if (reply.ok) {
          finish(resolve, reply.result);
        } else {
          const code = reply.error && BRIDGE_CODES.has(reply.error.code) ? reply.error.code : E.PROTOCOL;
          const text = reply.error && typeof reply.error.message === 'string' ? reply.error.message.slice(0, 256) : 'host error without message';
          finish(reject, new IpwaError(code, `${msg.cap}.${msg.method}: ${text}`));
        }
      }, (err) => finish(reject, new IpwaError(E.NATIVE_FAILURE, `${msg.cap}.${msg.method}: transport error: ${err && err.message || err}`)));
    });
  }
}
