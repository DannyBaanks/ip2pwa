#!/usr/bin/env node
// Corre el inspector compilado a wasm fuera del navegador, para compararlo con
// el CLI sobre los mismos artefactos. Mismo módulo, misma entrada, mismo JSON.
import fs from "node:fs";

const [, , wasmPath, artifactPath] = process.argv;
if (!wasmPath || !artifactPath) {
  console.error("usage: run_inspect_wasm.mjs <inspect.wasm> <artifact>");
  process.exit(2);
}

const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), {});
const e = instance.exports;
const file = new Uint8Array(fs.readFileSync(artifactPath));

// Reserve both buffers before taking any view: a later memory.grow detaches
// existing ArrayBuffer views.
const srcPtr = e.ip2pwa_alloc(file.length);
const outCap = 128 * 1024;
const outPtr = e.ip2pwa_alloc(outCap);
if (!srcPtr || !outPtr) {
  console.error("ALLOC_FAILED");
  process.exit(3);
}

new Uint8Array(e.memory.buffer).set(file, srcPtr);
const n = e.ip2pwa_inspect(srcPtr, file.length, outPtr, outCap);
if (!n) {
  console.error("INSPECT_FAILED");
  process.exit(4);
}
process.stdout.write(Buffer.from(new Uint8Array(e.memory.buffer).slice(outPtr, outPtr + n)).toString());
process.stdout.write("\n");
