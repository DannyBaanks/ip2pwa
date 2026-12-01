#!/usr/bin/env bash
# ip2pwa differential gate.
#
# For every input vector, four executions of the same compiled behaviour must
# agree:
#   1. native host build of the same source            (ground truth)
#   2. ARM64 interpreter over the Mach-O bytes, -O2    (oracle, Camino B)
#   3. ARM64 interpreter over the Mach-O bytes, -O0
#   4. translated WebAssembly in node, -O2 and -O0     (Camino A)
#
# Plus one negative control that MUST diverge: IP2PWA-002 translated without
# image relocation. If that control ever matches, relocation is not actually
# being exercised and the gate is lying.
set -uo pipefail

#
# Toolchain (IP2PWA_TOOLCHAIN):
#   swiftsdk  clang + ld64.lld del Swift SDK de Darwin (configuración original)
#   zig       `zig cc -target aarch64-ios` + tools/ci/libSystem.tbd; no necesita
#             SDK de Apple y es lo que usa CI
# Por defecto: swiftsdk si existe ld64.lld, si no zig.
#
# IP2PWA_CORPORA="001 002 ..." limita los corpus a ejecutar (por defecto todos).
# El control negativo se ejecuta sólo si 002 está incluido.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/zig-out/bin/ip2pwa"
LD="$HOME/.swiftpm/swift-sdks/darwin.artifactbundle/toolset/bin/ld64.lld"
OUT="${IP2PWA_OUT:-/tmp/opencode/ip2pwa-gate}"
CORPORA="${IP2PWA_CORPORA:-001 002 004 005 006}"

fail() { echo "GATE FAIL: $*" >&2; exit 1; }
[[ -x "$TOOL" ]] || fail "missing $TOOL (run: zig build)"
if [[ -z "${IP2PWA_TOOLCHAIN:-}" ]]; then
  if [[ -x "$LD" ]]; then IP2PWA_TOOLCHAIN=swiftsdk; else IP2PWA_TOOLCHAIN=zig; fi
fi
case "$IP2PWA_TOOLCHAIN" in
  swiftsdk) [[ -x "$LD" ]] || fail "missing ld64.lld at $LD" ;;
  zig) command -v zig >/dev/null || fail "IP2PWA_TOOLCHAIN=zig but zig is not in PATH" ;;
  *) fail "unknown IP2PWA_TOOLCHAIN=$IP2PWA_TOOLCHAIN" ;;
esac
# Compilador nativo para la referencia: $CC, cc, o zig cc.
if [[ -n "${CC:-}" ]]; then NATIVE_CC=($CC)
elif command -v cc >/dev/null; then NATIVE_CC=(cc)
else NATIVE_CC=(zig cc)
fi
echo "toolchain: $IP2PWA_TOOLCHAIN   native: ${NATIVE_CC[*]}   corpora: $CORPORA"
mkdir -p "$OUT"

want() { [[ " $CORPORA " == *" $1 "* ]]; }

build_corpus() {
  local dir="$1"
  local b="$dir/build"
  mkdir -p "$b"
  if [[ "$IP2PWA_TOOLCHAIN" == zig ]]; then
    # -nostdlib: no hay crt de iOS; -L encuentra el libSystem.tbd falso.
    # -O0 activa UBSan por defecto en zig cc, que añadiría imports: se apaga.
    local zf=(-target aarch64-ios.17.0 -nostdlib -L"$ROOT/tools/ci" -Wl,-e,_entry)
    zig cc "${zf[@]}" -O2 "$dir/f.c" -o "$b/f.macho" || fail "zig cc -O2 $dir"
    zig cc "${zf[@]}" -O0 -fno-sanitize=undefined "$dir/f.c" -o "$b/f0.macho" || fail "zig cc -O0 $dir"
  else
    clang -target arm64-apple-ios17.0 -O2 -c "$dir/f.c" -o "$b/f.o" || fail "clang -O2 $dir"
    "$LD" -arch arm64 -platform_version ios 17.0 17.0 -e _entry -o "$b/f.macho" "$b/f.o" 2>/dev/null
    clang -target arm64-apple-ios17.0 -O0 -c "$dir/f.c" -o "$b/f0.o" || fail "clang -O0 $dir"
    "$LD" -arch arm64 -platform_version ios 17.0 17.0 -e _entry -o "$b/f0.macho" "$b/f0.o" 2>/dev/null
  fi
  "${NATIVE_CC[@]}" -O2 "$dir/f.c" "$dir/ref_main.c" -o "$b/ref" || fail "native ref $dir"
  [[ -f "$b/f.macho" && -f "$b/f0.macho" ]] || fail "link produced no Mach-O for $dir"
}

MISMATCHES=0

run_corpus() {
  local name="$1" dir="$2" sym="$3" flags="${4:-}"
  shift 4
  local b="$dir/build"
  echo
  echo "== $name =="
  build_corpus "$dir"
  # shellcheck disable=SC2086
  "$TOOL" translate "$b/f.macho"  --sym "$sym" --out "$OUT/$name/o2" $flags || fail "translate O2 $name"
  # shellcheck disable=SC2086
  "$TOOL" translate "$b/f0.macho" --sym "$sym" --out "$OUT/$name/o0" $flags || fail "translate O0 $name"

  printf '%-30s %13s %13s %13s %13s\n' "input" "native" "interp-O2" "interp-O0" "wasm-O2/O0"
  printf '%s\n' "-------------------------------------------------------------------------------------"
  for v in "$@"; do
    set -- $v
    local nat i2 i0 w2 w0 st
    nat=$("$b/ref" "$1" "$2" "$3") || fail "native run $v"
    # shellcheck disable=SC2086
    i2=$("$TOOL" interp "$b/f.macho"  --sym "$sym" --args "$1,$2,$3" $flags | sed -n 's/.*result=\([-0-9]*\).*/\1/p')
    # shellcheck disable=SC2086
    i0=$("$TOOL" interp "$b/f0.macho" --sym "$sym" --args "$1,$2,$3" $flags | sed -n 's/.*result=\([-0-9]*\).*/\1/p')
    w2=$(node "$ROOT/tools/run_wasm.mjs" "$OUT/$name/o2/program.wasm" "$1" "$2" "$3" 2>&1)
    w0=$(node "$ROOT/tools/run_wasm.mjs" "$OUT/$name/o0/program.wasm" "$1" "$2" "$3" 2>&1)
    st="ok"
    if [[ "$nat" != "$i2" || "$nat" != "$i0" || "$nat" != "$w2" || "$nat" != "$w0" ]]; then
      st="MISMATCH"; MISMATCHES=$((MISMATCHES+1))
    fi
    printf '%-30s %13s %13s %13s %13s  %s\n' "$v" "$nat" "$i2" "$i0" "$w2/$w0" "$st"
  done
}

want 001 && run_corpus "IP2PWA-001 pure arithmetic" "$ROOT/corpus/001_pure_arithmetic" ip2pwa_calc "" \
  "7 11 13" \
  "0 0 0" \
  "-5 3 7" \
  "1 1 1" \
  "123456789 987654321 -42" \
  "-9223372036854775807 1 1" \
  "4294967296 65535 3" \
  "1000003 1000003 1000003" \
  "0 1 -3"

want 002 && run_corpus "IP2PWA-002 memory and state" "$ROOT/corpus/002_memory_state" ip2pwa_state "" \
  "2 0 0" \
  "0 0 0" \
  "1 0 0" \
  "3 0 0" \
  "-1 0 0" \
  "1000007 0 0"

want 004 && run_corpus "IP2PWA-004 multi-function" "$ROOT/corpus/004_multi_function" ip2pwa_chain "" \
  "7 11 0" \
  "5 9 0" \
  "0 0 0" \
  "-3 4 0" \
  "1000003 6 0" \
  "1 1 0"

want 005 && run_corpus "IP2PWA-005 indirect calls" "$ROOT/corpus/005_indirect_call" ip2pwa_indirect "--roots" \
  "7 1 0" \
  "7 0 0" \
  "7 2 0" \
  "9 2 0" \
  "-4 5 0" \
  "123456789 7 0"

want 006 && run_corpus "IP2PWA-006 atomics" "$ROOT/corpus/006_atomics" ip2pwa_atomic "" \
  "5 0 0" \
  "0 0 0" \
  "1 0 0" \
  "-7 0 0" \
  "1000003 0 0"

# ---- negative control: relocation must matter --------------------------------
if want 002; then
echo
echo "== negative control: IP2PWA-002 without image relocation =="
NEG="$OUT/neg002"
"$TOOL" translate "$ROOT/corpus/002_memory_state/build/f.macho" --sym ip2pwa_state \
  --out "$NEG" --no-relocate >/dev/null || fail "negative control translate"
neg=$(node "$ROOT/tools/run_wasm.mjs" "$NEG/program.wasm" 2 0 0 2>&1)
nat=$("$ROOT/corpus/002_memory_state/build/ref" 2 0 0)
if [[ "$neg" == "$nat" ]]; then
  echo "  no-relocate produced $neg == native $nat  -> CONTROL USELESS: relocation is not exercised"
  MISMATCHES=$((MISMATCHES+1))
else
  echo "  no-relocate = $neg   native = $nat   DIVERGENT as required"
fi
fi

echo
if [[ $MISMATCHES -eq 0 ]]; then
  echo "GATE PASSED: native == interpreter(O2,O0) == wasm(O2,O0) on every corpus; negative control diverges"
  exit 0
fi
echo "GATE FAILED: $MISMATCHES problem(s)" >&2
exit 1
