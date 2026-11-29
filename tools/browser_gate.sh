#!/usr/bin/env bash
# Compuerta diferencial: el inspector del navegador (wasm) contra el CLI.
#
# Mismo artefacto, misma pregunta. Si los dos no coinciden en veredicto,
# importaciones, clases ObjC y plataforma, uno de los dos está mintiendo.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/zig-out/bin/ip2pwa"
WASM="${IP2PWA_INSPECT_WASM:-/tmp/opencode/wb/inspect.wasm}"
OUT="${IP2PWA_OUT:-/tmp/opencode/ip2pwa-gate}/browser"

fail() { echo "BROWSER GATE FAIL: $*" >&2; exit 1; }
[[ -x "$TOOL" ]] || fail "missing $TOOL"
[[ -f "$WASM" ]] || fail "missing $WASM (tools/build_browser_inspector.sh)"

mkdir -p "$OUT"
rc=0

echo "artefacto                     verdict(cli)                 verdict(wasm)                imports  match"
echo "----------------------------------------------------------------------------------------------"

for ipa in "$@"; do
  [[ -f "$ipa" ]] || { echo "  (falta $ipa)"; continue; }
  name="$(basename "$ipa")"
  dir="$OUT/$name"
  rm -rf "$dir"; mkdir -p "$dir"

  "$TOOL" inspect "$ipa" --out "$dir" >/dev/null 2>&1 || { echo "  CLI falló en $name"; rc=1; continue; }
  node "$ROOT/tools/run_inspect_wasm.mjs" "$WASM" "$ipa" > "$dir/wasm.json" 2>/dev/null || { echo "  wasm falló en $name"; rc=1; continue; }

  python3 - "$dir" "$name" <<'PY' || rc=1
import json, sys
d, name = sys.argv[1], sys.argv[2]
cli_compat = json.load(open(f"{d}/compatibility.json"))
cli_sym    = json.load(open(f"{d}/symbols.json"))
cli_macho  = json.load(open(f"{d}/macho.json"))
was        = json.load(open(f"{d}/wasm.json"))

if not was.get("ok"):
    print(f"{name:28} wasm devolvió error: {was.get('error')}")
    sys.exit(1)

pairs = {
    "verdict":     (cli_compat["verdict"],            was["verdict"]),
    "imports":     (cli_sym["external_imports"],      was["imports"]),
    "objc":        (cli_sym["objc_classes"],          was["objc_classes"]),
    "swift":       (cli_sym["swift_symbols"],         was["swift_symbols"]),
    "platform":    (cli_macho["platform"],            was["platform"]),
    "cryptid":     ((cli_macho.get("encryption") or {}).get("cryptid", 0), was["cryptid"]),
}
bad = {k: v for k, v in pairs.items() if v[0] != v[1]}
status = "ok" if not bad else "MISMATCH " + json.dumps(bad)
print(f"{name:28} {pairs['verdict'][0]:28} {pairs['verdict'][1]:28} {pairs['imports'][1]:>7}  {status}")
sys.exit(0 if not bad else 1)
PY
  [[ $? -eq 0 ]] || rc=1
done

echo
if [[ $rc -eq 0 ]]; then
  echo "BROWSER GATE PASSED: CLI == inspector wasm en todos los artefactos"
else
  echo "BROWSER GATE FAILED" >&2
fi
exit $rc
