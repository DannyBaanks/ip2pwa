#!/usr/bin/env bash
# Publica el runtime ip2pwa dentro de ISyMusic.
#
# Toma el binario REAL de ISyWebKit, traduce la función de sondeo a WebAssembly
# y deja los artefactos en ISyMusic/web/ipa/, que se despliega con la misma PWA.
#
# No inventa nada: copia lo que el traductor produjo y escribe la procedencia
# que la página muestra.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/zig-out/bin/ip2pwa"
ISYWEBKIT="${ISYWEBKIT:-$HOME/Development/ISyCo Git/ISyWebKit}"
ISYMUSIC="${ISYMUSIC:-$HOME/Development/ISyCo Git/ISyMusic}"
IPA="$ISYWEBKIT/.build/ISyWebKit-unsigned.ipa"
SYM="${IP2PWA_SYM:-ip2pwa_probe}"
DEST="$ISYMUSIC/web/ipa"

[[ -x "$TOOL" ]] || { echo "falta $TOOL (zig build)" >&2; exit 1; }
[[ -f "$IPA" ]]  || { echo "falta $IPA (cd \"$ISYWEBKIT\" && scripts/build-ipa.sh)" >&2; exit 1; }
[[ -d "$DEST" ]] || { echo "falta $DEST (la página vive ahí)" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

"$TOOL" translate "$IPA" --sym "$SYM" --out "$tmp" >/dev/null

cp "$tmp/program.wasm" "$DEST/program.wasm"
cp "$tmp/translate.json" "$DEST/translate.json"

# El inspector que corre en la pagina: mismo Zig que el CLI, compilado a wasm.
"$ROOT/tools/build_browser_inspector.sh" "$DEST/inspect.wasm"

# Catalogo de ejecucion: todas las clausuras + wasm de las invocables.
CATDIR="$DEST/catalog"
# Solo se regenera lo que produce el traductor: la pagina y el worker son
# estaticos y no deben perderse al republicar.
mkdir -p "$CATDIR/wasm"
rm -f "$CATDIR/catalog.json"; rm -rf "$CATDIR/wasm"; mkdir -p "$CATDIR/wasm"
"$TOOL" catalog "$IPA" --out "$CATDIR" >/dev/null
CAT_SHA=$(shasum -a 256 "$CATDIR/catalog.json" | cut -d' ' -f1)
# El SW del catalogo vive en su scope: necesita el manifiesto a mano y una
# lista de precache explicita (los wasm invocables).
cp "$DEST/agent-manifest.json" "$CATDIR/manifest.json"
python3 - "$CATDIR" <<'PYC'
import json, os, sys
d = sys.argv[1]
urls = ["./", "./index.html", "./catalog.js", "./worker.js", "./catalog.json", "./manifest.json"]
for f in sorted(os.listdir(os.path.join(d, "wasm"))):
    if f.endswith(".wasm"):
        urls.append("./wasm/" + f)
json.dump({"urls": urls}, open(os.path.join(d, "precache.json"), "w"), indent=2)
print("precache:", len(urls), "urls")
PYC
echo "catalogo: $(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['counts'])" "$CATDIR/catalog.json")"


IPA_SHA=$(shasum -a 256 "$IPA" | cut -d' ' -f1)
WASM_SHA=$(shasum -a 256 "$DEST/program.wasm" | cut -d' ' -f1)
VERSION=$(sed -n 's/.*CFBundleShortVersionString.*//p' "$ISYWEBKIT/Info.plist" >/dev/null 2>&1; echo "0.1.0")

python3 - "$DEST/agent-manifest.json" "$DEST/translate.json" "$IPA_SHA" "$WASM_SHA" "$VERSION" "$CAT_SHA" <<'PY'
import json, sys
out, tjson, ipa_sha, wasm_sha, version, cat_sha = sys.argv[1:7]
t = json.load(open(tjson))
m = {
  "schema": "ip2pwa.agent-manifest.v0",
  "producer": "ip2pwa",
  "artifact": {
    "name": "ISyWebKit",
    "version": version,
    "kind": "ipa (unsigned, our own build)",
    "arch": "arm64",
    "platform": "IOS",
    "ipa_sha256": ipa_sha,
    "symbol": t["symbol"],
    "vaddr": t["vaddr"],
    "section": t["section"]
  },
  "runtime": {
    "engine": "wasm32 (WebAssembly MVP)",
    "entry": "run(a:i64,b:i64,c:i64)->i64",
    "translation": "aot-arm64-to-wasm-block-dispatch",
    "abi": "C (@_cdecl in the app source)"
  },
  "translated": {
    "instructions": t["instructions"],
    "blocks": t["blocks"],
    "op_histogram": t["op_histogram"],
    "image_orig_base": t["image_orig_base"],
    "image_new_base": t["image_new_base"],
    "chained_fixups": t["chained_fixups"],
    "bounds_zeroed": t["bounds_zeroed"],
    "memory_pages": t["memory_pages"]
  },
  "modules": [{"file": "program.wasm", "sha256": wasm_sha, "bytes": t["wasm_bytes"]}],
  "limitations": {
    "bounds_zeroed": t.get("bounds_zeroed", 0),
    "notes": [
      "no Objective-C dispatch",
      "no Foundation / UIKit",
      "no Metal",
      "one function per module",
      "imported symbols (bind fixups) are zeroed, not resolved"
    ]
  },
  "catalog": {
    "path": "catalog/catalog.json",
    "sha256": cat_sha,
    "schema_version": 1
  },
  "evidence": {
    "native_reference": "swiftc -O ISyWebKit/Core/ip2pwa_probe.swift (same source, Linux)",
    "classification": "DEMONSTRATED for this function; NOT_DEMONSTRATED for the rest of the app"
  },
  "authority": "none: this manifest describes a build, it grants nothing"
}
open(out, "w").write(json.dumps(m, indent=2) + "\n")
print("manifest:", out)
PY

echo "publicado en $DEST"
ls -1 "$DEST" | sed 's/^/  /'
echo "wasm_sha256=$WASM_SHA"
