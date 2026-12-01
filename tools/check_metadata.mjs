#!/usr/bin/env node
// Lee la metadata que devuelve un accessor traducido y valida su estado.
// Uso: node check_metadata.mjs <program.wasm> [x2]
// No interpreta el objeto "porque parece": comprueba el bit Incomplete.
import fs from "node:fs";
const [, , wasmPath, x2arg] = process.argv;
const bytes = fs.readFileSync(wasmPath);
const { instance } = await WebAssembly.instantiate(bytes, {});
const x2 = BigInt(x2arg ?? "0");

const run = instance.exports.run(0n, 0n, x2);
const base = instance.exports.regbase() >>> 0;
const view = new DataView(instance.exports.memory.buffer);

const x0 = view.getBigInt64(base, true);
const x1 = view.getBigInt64(base + 8, true);
const meta = Number(x0);
const kind = Number(view.getBigUint64(meta, true) & 0x7FFn);
const desc = Number(view.getBigUint64(meta + 8, true));
const vwt = Number(view.getBigInt64(meta - 8, true));
const flags = view.getUint32(vwt + 0x50, true);
const size = Number(view.getBigUint64(vwt + 0x40, true));
const stride = Number(view.getBigUint64(vwt + 0x48, true));
const incomplete = (flags & 0x00400000) !== 0;

console.log(
  `run=${run} x0=0x${x0.toString(16)} x1=${x1} kind=0x${kind.toString(16)} ` +
  `descriptor=0x${desc.toString(16)} vwt=0x${vwt.toString(16)} ` +
  `flags=0x${flags.toString(16)} incomplete=${incomplete ? "SI" : "no"} size=${size} stride=${stride}`
);
// 0 = ok y completa; 2 = metadata incompleta (el accessor no debió devolverla);
// 3 = state distinto de 0.
if (incomplete) process.exit(2);
if (x1 !== 0n) process.exit(3);
