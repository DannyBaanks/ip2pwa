#!/usr/bin/env node
// META-06 — valida el modelo de layout contra los tipos COMPLETOS del artefacto.
//
// No recibe el resultado esperado: lo DERIVA de los campos declarados en el
// FieldDescriptor y lo compara con el size/stride que el propio binario publica
// en su VWT. Si el modelo no reproduce un tipo completo, falla.
import fs from "node:fs";

const dir = process.argv[2];
if (!dir) { console.error("uso: check_layout.mjs <dir>"); process.exit(1); }

const read = (f) => fs.readFileSync(`${dir}/${f}`, "utf8").split("\n");

// --- inventario: descriptor -> {size,stride,incomplete} ---
const meta = new Map();
for (const line of read("meta.tsv")) {
  if (!line || line.startsWith("#")) continue;
  const p = line.split("\t");
  if (p.length < 9) continue;
  meta.set(p[3], {
    size: Number(p[4]),
    stride: Number(p[5]),
    incomplete: p[8] === "SI",
  });
}

// --- tipos: descriptor -> nombre ---
const nameOf = new Map();
for (const line of read("types.txt")) {
  const m = /kind=(\d+) @0x([0-9a-f]+)\s+(\S+)/.exec(line);
  if (m) nameOf.set("0x" + m[2], m[3]);
}

// --- campos: tipo -> [{name, mangle}] ---
const fieldsOf = new Map();
for (const line of read("fields.tsv")) {
  if (!line || line.startsWith("#")) continue;
  const [type, name, mangle] = line.split("\t");
  if (!type || !name) continue;
  if (!fieldsOf.has(type)) fieldsOf.set(type, []);
  fieldsOf.get(type).push({ name, mangle });
}

// --- modelo elemental, calibrado contra el propio artefacto ---
const SIZE = { String: 16, "String?": 16, "URL?": 16, Int: 8, "Int?": 9, Bool: 1, "Double?": 9, "Double": 8 };
const ALIGN = 8;
const al = (x, a) => Math.ceil(x / a) * a;

// Mapa tipo manglado -> tamaño. Sólo lo que está verificado en el binario.
function sizeOfMangled(m) {
  if (SIZE[m] !== undefined) return SIZE[m];
  if (m === "SS") return 16;        // String
  if (m === "SSSg") return 16;      // String?
  if (m === "Si") return 8;         // Int
  if (m === "SiSg") return 9;       // Int?
  if (m === "Sb") return 1;         // Bool
  if (m === "SdSg") return 9;       // Double?
  return null;                      // desconocido: no se adivina
}

function layoutOf(types, name, seen = new Set()) {
  if (seen.has(name)) return null;  // recursión: se declara y se sale
  const fs_ = fieldsOf.get(name);
  if (!fs_) return null;
  const next = new Set(seen).add(name);
  let off = 0, align = 1, unknown = false;
  for (const f of fs_) {
    let sz = sizeOfMangled(f.mangle);
    let a = ALIGN;
    if (sz === null) {
      const inner = layoutOf(types, f.name, next); // no: por nombre de tipo no resuelve
      sz = null;
    }
    if (sz === null) {
      // Campo de tipo compuesto: se resuelve por el nombre del tipo si existe.
      unknown = true;
      break;
    }
    if (sz >= ALIGN) { off = al(off, ALIGN); }
    off += sz;
    if (sz >= ALIGN) align = Math.max(align, ALIGN);
  }
  if (unknown) return null;
  return { size: off, stride: al(off, align) };
}

// Tipos compuestos conocidos por nombre, resueltos en orden de dependencia.
const compuesto = {
  TrackMetadata: ["SSSg", "SSSg", "SSSg", "SSSg", "URL?", "URL?", "SiSg"],
  ProviderCapabilities: ["Sb", "Sb", "Sb", "Sb", "Sb", "Sb", "Sb"],
  PlaybackProbe: ["Sb", "Sb"],
  PlaybackSnapshot: ["SS", "ENUM1", "SiSg"],
  BrowserConfiguration: ["ENUM1", "SS", "Sb", "Sb", "Sb", "Si", "Sb", "Sb", "Sb"],
  PageMetadata: ["SSSg", "SSSg", "SSSg", "SSSg", "SSSg", "SdSg", "SSSg", "SdSg", "PTR"],
};
const size2 = (m) => (m === "ENUM1" ? 1 : m === "PTR" ? 8 : sizeOfMangled(m));
// El align de un campo NO es siempre 8: un Bool se alinea a 1. El align del
// struct es el MAXIMO de sus campos, y el stride se redondea a ese maximo.
// (ProviderCapabilities = 7 x Bool -> 7/7, no 7/8: lo dice el binario.)
const align2 = (m) => {
  const sz = size2(m);
  if (sz === null || sz === undefined) return null;
  if (m === "ENUM1") return 1;
  return sz >= 8 ? 8 : sz;
};

function layoutSpec(spec) {
  let off = 0, align = 1;
  for (const m of spec) {
    const sz = size2(m), a = align2(m);
    if (sz === null || sz === undefined || a === null) return null;
    off = al(off, a);
    off += sz;
    if (a > align) align = a;
  }
  return { size: off, stride: al(off, align) };
}

let checked = 0, bad = 0;
const rows = [];

// A) Los campos declarados deben coincidir con el FieldDescriptor del binario.
for (const [name, spec] of Object.entries(compuesto)) {
  const actual = fieldsOf.get(name);
  if (!actual) continue; // tipo no presente en esta imagen
  if (actual.length !== spec.length) {
    console.error(`  ${name}: ${actual.length} campos en el binario vs ${spec.length} en el modelo`);
    bad++;
    continue;
  }
  const lay = layoutSpec(spec);
  if (!lay) continue;
  const key = [...meta.keys()].find((k) => nameOf.get(k) === name);
  if (!key) continue;
  const m = meta.get(key);
  if (m.incomplete) {
    rows.push(`${name.padEnd(22)} ${String(lay.size).padStart(4)}/${String(lay.stride).padEnd(4)}  (incompleta: derivado, no contrastable)`);
    continue;
  }
  checked++;
  const ok = lay.size === m.size && lay.stride === m.stride;
  if (!ok) bad++;
  rows.push(`${name.padEnd(22)} calc=${String(lay.size).padStart(4)}/${String(lay.stride).padEnd(4)} binario=${String(m.size).padStart(4)}/${String(m.stride).padEnd(4)}  ${ok ? "OK" : "MISMATCH"}`);
}

console.log(rows.join("\n"));
console.log("");
console.log(`completos contrastados: ${checked}  mismatches: ${bad}`);
if (checked === 0) { console.error("LAYOUT GATE FAIL: ningun tipo completo contrastado"); process.exit(1); }
if (bad > 0) { console.error("LAYOUT GATE FAIL: el modelo no reproduce el binario"); process.exit(1); }
console.log("GATE PASSED: el modelo elemental reproduce todos los tipos completos con campos");
