#!/usr/bin/env node
// Ejecuta los módulos de `zig build isa` y compara x0 con la referencia ARMv8
// escrita a mano en tools/gen_isa_cases.py. Sale con 1 ante cualquier fallo:
// módulo inválido, trap o valor distinto.
import fs from "node:fs";
import path from "node:path";

const dir = process.argv[2] || "zig-out/isa";
const cases = JSON.parse(fs.readFileSync(path.join(dir, "cases.json"), "utf8"));
let fails = 0;
for (const c of cases) {
  let got;
  if (!c.file) {
    got = `emit error: ${c.error}`;
  } else {
    try {
      const bytes = fs.readFileSync(path.join(dir, c.file));
      const { instance } = await WebAssembly.instantiate(bytes, {});
      const a = c.args.map((x) => BigInt.asIntN(64, BigInt(x)));
      got = BigInt.asUintN(64, instance.exports.run(a[0], a[1], a[2]));
    } catch (e) {
      got = `${e.constructor.name}: ${e.message}`;
    }
  }
  const ok = typeof got === "bigint" && got === BigInt(c.expect);
  if (!ok) {
    fails++;
    const g = typeof got === "bigint" ? "0x" + got.toString(16) : got;
    console.log(`ISA FAIL ${c.name} [${c.asm}]: wasm=${g} esperado 0x${BigInt(c.expect).toString(16)}`);
  }
}
console.log(`isa wasm: ${cases.length - fails}/${cases.length} ok`);
process.exit(fails ? 1 : 0);
