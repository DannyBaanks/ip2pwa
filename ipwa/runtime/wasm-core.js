// Environment-neutral core for IPA-translated wasm modules (works in Node and browsers).
//
// Policy:
//  - a module is compiled with NO imports; a module that declares any import is refused
//    (deny-by-default: translated code gets no host functions it did not ask for in the
//    manifest, and v0.1 grants none);
//  - the bytes must match the manifest sha256 before compilation;
//  - every module runs its known-answer tests (KAT) before it is exposed; a failing KAT
//    makes the module unusable (status FAILED), whatever the manifest claims;
//  - arguments are validated against the declared types; i64 is range-checked, bool and
//    enum are domain-checked, results of bool functions are domain-checked as well.
import { IpwaError, IPWA_ERRORS as E } from './errors.js';

const I64_MIN = -(1n << 63n);
const I64_MAX = (1n << 63n) - 1n;

export function coerceArgs(spec, inputs) {
  if (!Array.isArray(inputs)) throw new IpwaError(E.INVALID_ARGS, 'arguments must be an array');
  if (inputs.length !== spec.args.length) {
    throw new IpwaError(E.INVALID_ARGS, `${spec.id} expects ${spec.args.length} argument(s), got ${inputs.length}`);
  }
  const out = [0n, 0n, 0n];
  spec.args.forEach((a, i) => {
    const v = inputs[i];
    if (a.type === 'i64') {
      let b;
      if (typeof v === 'bigint') b = v;
      else if (typeof v === 'number' && Number.isSafeInteger(v)) b = BigInt(v);
      else if (typeof v === 'string' && /^-?[0-9]{1,20}$/.test(v.trim())) b = BigInt(v.trim());
      else throw new IpwaError(E.INVALID_ARGS, `${a.name}: not an integer: ${String(v)}`);
      if (b < I64_MIN || b > I64_MAX) throw new IpwaError(E.INVALID_ARGS, `${a.name}: outside the Int64 range`);
      out[i] = b;
    } else if (a.type === 'bool') {
      if (v === true || v === 1 || v === '1' || v === 1n || v === 'true') out[i] = 1n;
      else if (v === false || v === 0 || v === '0' || v === 0n || v === 'false') out[i] = 0n;
      else throw new IpwaError(E.INVALID_ARGS, `${a.name}: not a boolean: ${String(v)}`);
    } else if (a.type === 'enum') {
      const vals = a.values;
      if (typeof v === 'string' && Object.prototype.hasOwnProperty.call(vals, v)) out[i] = BigInt(vals[v]);
      else if ((typeof v === 'number' || typeof v === 'bigint' || (typeof v === 'string' && /^[0-9]+$/.test(v))) && Object.values(vals).includes(Number(v))) out[i] = BigInt(Number(v));
      else throw new IpwaError(E.INVALID_ARGS, `${a.name}: ${String(v)} is not one of ${Object.keys(vals).join(', ')}`);
    } else {
      throw new IpwaError(E.INVALID_ARGS, `${a.name}: unsupported type ${a.type}`);
    }
  });
  return out;
}

export function decodeResult(spec, raw) {
  if (typeof raw !== 'bigint') throw new IpwaError(E.PROTOCOL, `${spec.id}: run() returned ${typeof raw}, expected i64`);
  if (spec.returns.type === 'bool') {
    if (raw !== 0n && raw !== 1n) throw new IpwaError(E.PROTOCOL, `${spec.id}: bool function returned ${raw}`);
    return raw === 1n;
  }
  return raw;
}

export async function compileModule(spec, bytes, sha256Hex) {
  const actual = await sha256Hex(bytes);
  if (actual !== spec.sha256) {
    throw new IpwaError(E.HASH_MISMATCH, `${spec.id}: wasm sha256 ${actual} != manifest ${spec.sha256}`);
  }
  let module;
  try {
    module = await WebAssembly.compile(bytes);
  } catch (e) {
    throw new IpwaError(E.WASM_INSTANTIATE, `${spec.id}: compile failed: ${e.message}`);
  }
  const imports = WebAssembly.Module.imports(module);
  if (imports.length) {
    throw new IpwaError(E.WASM_INSTANTIATE, `${spec.id}: module requests ${imports.length} import(s) (${imports.slice(0, 3).map((i) => `${i.module}.${i.name}`).join(', ')}); v0.1 grants none`);
  }
  const exp = WebAssembly.Module.exports(module).find((x) => x.name === spec.export);
  if (!exp || exp.kind !== 'function') throw new IpwaError(E.WASM_INSTANTIATE, `${spec.id}: no exported function "${spec.export}"`);
  return module;
}

export async function instantiate(spec, module) {
  let instance;
  try {
    instance = await WebAssembly.instantiate(module, {});
  } catch (e) {
    throw new IpwaError(E.WASM_INSTANTIATE, `${spec.id}: instantiate failed: ${e.message}`);
  }
  const fn = instance.exports[spec.export];
  return (a, b, c) => fn(a, b, c);
}

/**
 * Run the provenance KATs against a run() function. A fresh instance per vector is
 * not needed for these leaf functions, but the caller may pass a factory to get one.
 */
export async function runKat(spec, prov, run) {
  const results = [];
  for (const k of prov.kat) {
    const args = coerceArgs(spec, spec.args.map((a, i) => k.args[i]));
    let got;
    let error = null;
    try {
      got = await run(args[0], args[1], args[2]);
    } catch (e) {
      error = String(e && e.message || e);
    }
    const ok = error === null && typeof got === 'bigint' && got === BigInt(k.expect);
    results.push({ args: k.args, expect: k.expect, got: error ? null : String(got), ok, tag: k.tag || null, error });
  }
  const failed = results.filter((r) => !r.ok);
  return { total: results.length, passed: results.length - failed.length, failed, results };
}

/** Status after runtime checks; never higher than what was actually checked here. */
export function effectiveStatus(declared, kat) {
  if (kat.total === 0) return declared === 'SEMANTICALLY_VERIFIED' ? 'INVOCABLE' : (['BLOCKED', 'FAILED'].includes(declared) ? declared : 'INVOCABLE');
  if (kat.failed.length) return 'FAILED';
  return 'SEMANTICALLY_VERIFIED';
}
