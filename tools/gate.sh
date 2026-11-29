#!/usr/bin/env bash
# IP2PWA-001 differential gate.
#
# Three executions of the same compiled behaviour must agree for every input:
#   1. native host build of the same source            (ground truth)
#   2. ARM64 interpreter over the Mach-O bytes         (oracle, Camino B)
#   3. translated WebAssembly running in node          (Camino A)
#
# If any row diverges the script exits non-zero. Nothing is hardcoded: the
# expected values come from running the reference binary.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
C="$ROOT/corpus/001_pure_arithmetic"
B="$C/build"
TOOL="$ROOT/zig-out/bin/ip2pwa"
LD="$HOME/.swiftpm/swift-sdks/darwin.artifactbundle/toolset/bin/ld64.lld"
OUT="${IP2PWA_OUT:-/tmp/opencode/ip2pwa-gate}"

mkdir -p "$B" "$OUT"

fail() { echo "GATE FAIL: $*" >&2; exit 1; }

[[ -x "$TOOL" ]] || fail "missing $TOOL (run: zig build)"
[[ -x "$LD" ]]   || fail "missing ld64.lld at $LD"

echo "== build ARM64 iOS artifacts =="
clang -target arm64-apple-ios17.0 -O2 -c "$C/f.c" -o "$B/f.o"            || fail "clang -O2"
"$LD" -arch arm64 -platform_version ios 17.0 17.0 -e _entry -o "$B/f.macho" "$B/f.o" 2>/dev/null
clang -target arm64-apple-ios17.0 -O0 -c "$C/f.c" -o "$B/f0.o"           || fail "clang -O0"
"$LD" -arch arm64 -platform_version ios 17.0 17.0 -e _entry -o "$B/f0.macho" "$B/f0.o" 2>/dev/null
[[ -f "$B/f.macho" && -f "$B/f0.macho" ]] || fail "link produced no Mach-O"

echo "== build native reference =="
clang -O2 "$C/f.c" "$C/ref_main.c" -o "$B/ref" || fail "native reference build"

echo "== translate both artifacts =="
"$TOOL" translate "$B/f.macho"  --sym ip2pwa_calc --out "$OUT/o2" || fail "translate O2"
"$TOOL" translate "$B/f0.macho" --sym ip2pwa_calc --out "$OUT/o0" || fail "translate O0"

# Vectors chosen to cross both branches of the source (negative acc -> cneg,
# u > 0x123456789 -> xor, else -> add) and the extremes.
VECTORS=(
  "7 11 13"
  "0 0 0"
  "-5 3 7"
  "1 1 1"
  "123456789 987654321 -42"
  "-9223372036854775807 1 1"
  "4294967296 65535 3"
  "1000003 1000003 1000003"
)

printf '\n%-28s %12s %12s %12s %12s\n' "input (a,b,c)" "native" "interp-O2" "interp-O0" "wasm-O2/O0"
printf '%s\n' "----------------------------------------------------------------------------------------"
rc=0
for v in "${VECTORS[@]}"; do
  set -- $v
  nat=$("$B/ref" "$1" "$2" "$3")                                       || fail "native run $v"
  i2=$("$TOOL" interp "$B/f.macho"  --sym ip2pwa_calc --args "$1,$2,$3" | sed -n 's/.*result=\([-0-9]*\).*/\1/p')
  i0=$("$TOOL" interp "$B/f0.macho" --sym ip2pwa_calc --args "$1,$2,$3" | sed -n 's/.*result=\([-0-9]*\).*/\1/p')
  w2=$(node "$ROOT/tools/run_wasm.mjs" "$OUT/o2/program.wasm" "$1" "$2" "$3" 2>&1)
  w0=$(node "$ROOT/tools/run_wasm.mjs" "$OUT/o0/program.wasm" "$1" "$2" "$3" 2>&1)
  status="ok"
  if [[ "$nat" != "$i2" || "$nat" != "$i0" || "$nat" != "$w2" || "$nat" != "$w0" ]]; then
    status="MISMATCH"
    rc=1
  fi
  printf '%-28s %12s %12s %12s %12s  %s\n' "$v" "$nat" "$i2" "$i0" "$w2/$w0" "$status"
done

echo
if [[ $rc -eq 0 ]]; then
  echo "GATE PASSED: native == interpreter(O2,O0) == wasm(O2,O0) on ${#VECTORS[@]} vectors"
else
  echo "GATE FAILED" >&2
fi
exit $rc
