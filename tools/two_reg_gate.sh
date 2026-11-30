#!/usr/bin/env bash
# G09 — ABI-MULTI-01/02: retorno de dos registros ARM64 -> WASM.
#
# Fixture: corpus/007_two_reg_return. `ip2pwa_pair` NO se define en el
# artefacto; el traductor la satisface con el contrato declarado en
# contracts.zig (x0 = arg, x1 = 2*arg + 1). AAPCS64 devuelve un agregado de
# 16 bytes en x0/x1; la referencia nativa x86_64 lo hace en RAX:RDX.
#
# Compara tres ejecuciones independientes:
#   nativa (ground truth)  |  interprete ARM64  |  wasm traducido
# y verifica AMBOS registros, no solo x0.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/zig-out/bin/ip2pwa"
LD="${LD64:-$HOME/.swiftpm/swift-sdks/darwin.artifactbundle/toolset/bin/ld64.lld}"
SRC="$ROOT/corpus/007_two_reg_return"
OUT="${IP2PWA_OUT:-/tmp/opencode/ip2pwa-tworeg}"
mkdir -p "$OUT"

fail() { echo "TWO-REG FAIL: $*" >&2; exit 1; }
[[ -x "$TOOL" ]] || fail "missing $TOOL (zig build)"
[[ -x "$LD" ]]   || fail "missing $LD"

for opt in O2 O0; do
  clang -target arm64-apple-ios17.0 "-$opt" -c "$SRC/f.c" -o "$OUT/f.$opt.o" || fail "clang $opt"
  "$LD" -arch arm64 -platform_version ios 17.0 17.0 -dylib -undefined dynamic_lookup \
        -o "$OUT/f.$opt.macho" "$OUT/f.$opt.o" 2>/dev/null || fail "link $opt"
done
clang -O2 "$SRC/f.c" "$SRC/ref_main.c" -o "$OUT/ref" || fail "native ref"

regs_of() { sed -n 's/^regs x0=\([-0-9]*\) x1=\([-0-9]*\).*/\1 \2/p' | head -1; }
result_of() { sed -n 's/^interp result=\([-0-9]*\).*/\1/p' | head -1; }

MISMATCH=0
printf '%-6s %-8s %6s %10s %10s %10s %10s %s\n' opt case input native interp wasm-x0 wasm-x1 estado

check_case() {
  local opt="$1" sym="$2" idx="$3" x="$4" native="$5"
  local d="$OUT/$opt/$sym"
  "$TOOL" translate "$OUT/f.$opt.macho" --sym "$sym" --out "$d" >/dev/null 2>&1 \
    || { echo "translate $sym $opt FAILED"; MISMATCH=$((MISMATCH+1)); return; }
  local i2 wi0 wi1 st="ok"
  i2=$("$TOOL" interp "$OUT/f.$opt.macho" --sym "$sym" --args "$x,0,0" --regs | result_of)
  read -r wi0 wi1 < <(IP2PWA_REGS=1 node "$ROOT/tools/run_wasm.mjs" "$d/program.wasm" "$x" 0 0 2>/dev/null | regs_of)
  [[ "$i2" == "$native" && "$wi0" == "$native" ]] || { st="MISMATCH"; MISMATCH=$((MISMATCH+1)); }
  printf '%-6s %-8s %6s %10s %10s %10s %10s %s\n' "$opt" "$sym" "$x" "$native" "$i2" "$wi0" "$wi1" "$st"
}

check_regs() {
  local opt="$1" sym="$2" x="$3" e0="$4" e1="$5"
  local d="$OUT/$opt/$sym"
  "$TOOL" translate "$OUT/f.$opt.macho" --sym "$sym" --out "$d" >/dev/null 2>&1 \
    || { echo "translate $sym $opt FAILED"; MISMATCH=$((MISMATCH+1)); return; }
  local i0 i1 w0 w1 st="ok"
  read -r i0 i1 < <("$TOOL" interp "$OUT/f.$opt.macho" --sym "$sym" --args "$x,0,0" --regs | regs_of)
  read -r w0 w1 < <(IP2PWA_REGS=1 node "$ROOT/tools/run_wasm.mjs" "$d/program.wasm" "$x" 0 0 2>/dev/null | regs_of)
  [[ "$i0" == "$e0" && "$i1" == "$e1" && "$w0" == "$e0" && "$w1" == "$e1" ]] \
    || { st="MISMATCH"; MISMATCH=$((MISMATCH+1)); }
  printf '%-6s %-8s %6s %10s %10s %10s %10s %s\n' "$opt" "$sym" "$x" "$e0,$e1" "$i0,$i1" "$w0" "$w1" "$st"
}

# Valores nativos: "use local pair.a pair.b local.a local.b"
for x in 7 0 -3 1000003; do
  read -r n_use n_local n_pa n_pb n_la n_lb < <("$OUT/ref" "$x")
  for opt in O2 O0; do
    check_case "$opt" ip2pwa_pair_use  0 "$x" "$n_use"
    check_case "$opt" ip2pwa_pair_local 1 "$x" "$n_local"
    check_regs "$opt" ip2pwa_pair_pass  "$x" "$n_pa" "$n_pb"
    check_regs "$opt" ip2pwa_local_pass "$x" "$n_la" "$n_lb"
  done
done

# Control negativo: un externo SIN contrato no debe producir valores.
echo
echo "== control negativo: ip2pwa_undeclared (sin contrato) =="
"$TOOL" translate "$OUT/f.O2.macho" --sym ip2pwa_undeclared_use --out "$OUT/O2/undeclared" >/dev/null 2>&1
if IP2PWA_REGS=1 node "$ROOT/tools/run_wasm.mjs" "$OUT/O2/undeclared/program.wasm" 7 0 0 >/dev/null 2>&1; then
  echo "  FALLO: devolvio un valor sin contrato declarado"; MISMATCH=$((MISMATCH+1))
else
  echo "  ok: falla como debe (sin contrato no hay valores)"
fi

echo
if [[ $MISMATCH -eq 0 ]]; then
  echo "GATE PASSED: native == interp == wasm en x0 y x1; negativo falla"
else
  echo "GATE FAILED: $MISMATCH problema(s)"; exit 1
fi
