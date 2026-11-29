#!/usr/bin/env node
// Minimal host for a translated ip2pwa module. No shims, no glue: the module's
// `run(a,b,c)` export is the translated function itself.
import fs from "node:fs";

const [, , wasmPath, ...rest] = process.argv;
if (!wasmPath) {
  console.error("usage: run_wasm.mjs <program.wasm> [a b c]");
  process.exit(2);
}

const bytes = fs.readFileSync(wasmPath);
let instance;
try {
  ({ instance } = await WebAssembly.instantiate(bytes, {}));
} catch (e) {
  console.error("WASM_VALIDATION_FAILED:", e.message);
  process.exit(3);
}

const args = [0n, 0n, 0n].map((d, i) => (rest[i] === undefined ? d : BigInt(rest[i])));
const result = instance.exports.run(args[0], args[1], args[2]);
console.log(result.toString());
