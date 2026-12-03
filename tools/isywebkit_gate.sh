#!/usr/bin/env bash
# Gate del sondeo compilado dentro de la app real.
#
# Compara tres ejecuciones del MISMO código:
#   1. swiftc -O sobre ISyWebKit/Core/ip2pwa_probe.swift   (referencia nativa)
#   2. intérprete ARM64 sobre el binario de la app (arm64/iOS)
#   3. wasm traducido de ese binario, en node
#
# No hay números escritos a mano: la referencia se compila y se ejecuta.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/zig-out/bin/ip2pwa"
ISYWEBKIT="${ISYWEBKIT:-$HOME/Development/ISyCo Git/ISyWebKit}"
IPA="${IPA:-$ISYWEBKIT/.build/ISyWebKit-unsigned.ipa}"
SRC="$ISYWEBKIT/Core/ip2pwa_probe.swift"
C="$ROOT/corpus/003_isywebkit_probe"
OUT="${IP2PWA_OUT:-/tmp/opencode/ip2pwa-gate}/isywebkit"
SYM="${IP2PWA_SYM:-ip2pwa_probe}"

fail() { echo "GATE FAIL: $*" >&2; exit 1; }

[[ -x "$TOOL" ]] || fail "missing $TOOL (zig build)"
[[ -f "$IPA" ]]  || fail "missing $IPA (cd \"$ISYWEBKIT\" && scripts/build-ipa.sh)"
[[ -f "$SRC" ]]  || fail "missing $SRC"

mkdir -p "$C/build" "$OUT"

echo "== artefacto =="
if command -v sha256sum >/dev/null; then sha=$(sha256sum "$IPA" | cut -d' ' -f1); else sha=$(shasum -a 256 "$IPA" | cut -d' ' -f1); fi
echo "  $IPA"
echo "  sha256 $sha"

echo "== referencia nativa (misma fuente, Linux) =="
if [[ ! -x "$C/build/ref" || "$SRC" -nt "$C/build/ref" || "$C/main.swift" -nt "$C/build/ref" ]]; then
  swiftc -O "$SRC" "$C/main.swift" -o "$C/build/ref" || fail "swiftc referencia"
fi

echo "== traduccion del binario de la app =="
"$TOOL" translate "$IPA" --sym "$SYM" --out "$OUT" || fail "translate"
"$TOOL" image "$IPA" > "$OUT/image.txt" 2>&1 || true

printf '\n%-24s %13s %13s %13s\n' "input" "native-swift" "interp" "wasm"
printf '%s\n' "------------------------------------------------------------"
rc=0
# Los dos últimos llegan a `acc < 0` (el `cneg` del binario). Ninguno de los
# seis primeros pasa por esa rama, y por eso el bug de csneg en wasm (N6 en
# docs/AUDIT-2026-12-01.md) no se vio aquí: con "0 1 -3" el wasm anterior daba
# 78625 en vez de 860740.
VECTORS=("7 11 13" "0 0 0" "-5 3 7" "1 1 1" "123456789 987654321 -42" "4294967296 65535 3"
         "0 1 -3" "-3447570584521229372 -2436469898645588932 976888125603")
for v in "${VECTORS[@]}"; do
  set -- $v
  n=$("$C/build/ref" "$1" "$2" "$3") || fail "native $v"
  i=$("$TOOL" interp "$IPA" --sym "$SYM" --args "$1,$2,$3" | sed -n 's/.*result=\([-0-9]*\).*/\1/p')
  w=$(node "$ROOT/tools/run_wasm.mjs" "$OUT/program.wasm" "$1" "$2" "$3" 2>&1)
  st="ok"
  [[ "$n" == "$i" && "$n" == "$w" ]] || { st="MISMATCH"; rc=1; }
  printf '%-24s %13s %13s %13s  %s\n' "$v" "$n" "$i" "$w" "$st"
done

# ---- segundo sondeo (prueba diferencial independiente) ----------------------
echo
echo "== ip2pwa_fold =="
if [[ ! -x "$C/build/ref_fold" || "$SRC" -nt "$C/build/ref_fold" ]]; then
  swiftc -O "$SRC" "$ROOT/corpus/003_isywebkit_probe/foldref/main.swift" -o "$C/build/ref_fold" || fail "swiftc fold ref"
fi
"$TOOL" translate "$IPA" --sym ip2pwa_fold --out "$OUT/fold" || fail "translate fold"
printf '%-24s %13s %13s %13s\n' "input" "native-swift" "interp" "wasm"
for v in "7 11" "0 0" "-5 3" "1000003 6"; do
  set -- $v
  n=$("$C/build/ref_fold" "$1" "$2") || fail "native fold $v"
  i=$("$TOOL" interp "$IPA" --sym ip2pwa_fold --args "$1,$2" | sed -n 's/.*result=\([-0-9]*\).*/\1/p')
  w=$(node "$ROOT/tools/run_wasm.mjs" "$OUT/fold/program.wasm" "$1" "$2" 0 2>&1)
  st="ok"; [[ "$n" == "$i" && "$n" == "$w" ]] || { st="MISMATCH"; rc=1; }
  printf '%-24s %13s %13s %13s  %s\n' "$v" "$n" "$i" "$w" "$st"
done

echo
if [[ $rc -eq 0 ]]; then
  echo "GATE PASSED: native(Swift) == interp(app binary) == wasm(app binary) on ${#VECTORS[@]} vectors"
else
  echo "GATE FAILED" >&2
fi
exit $rc
