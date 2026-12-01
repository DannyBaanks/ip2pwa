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

// Registros tras la llamada: el modelo pasa los valores por el regfile en
// memoria, no por la pila wasm. `regbase` exporta su direccion base.
if (process.env.IP2PWA_REGS === "1" && typeof instance.exports.regbase === "function") {
  const base = instance.exports.regbase() >>> 0;
  const view = new DataView(instance.exports.memory.buffer);
  const regs = [0, 1, 2, 3].map((i) => view.getBigInt64(base + i * 8, true));
  console.log("regs " + regs.map((v, i) => `x${i}=${v}`).join(" "));
}
