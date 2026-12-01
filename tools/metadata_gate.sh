#!/usr/bin/env bash
# META-05 / G08 — gate de metadata: completa vs incompleta.
#
# Regla: una metadata con el bit `Incomplete` (VWT flags & 0x00400000,
# MetadataValues.h:167) NO puede devolverse como State=Complete. El shim la
# omite y el accessor falla (unreachable) en vez de inventar un layout.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/zig-out/bin/ip2pwa"
TARGET=${1:?uso: metadata_gate.sh <ipa|app|macho>}
OUT="${IP2PWA_OUT:-/tmp/opencode/ip2pwa-meta}"
mkdir -p "$OUT"
fail() { echo "META GATE FAIL: $*" >&2; exit 1; }
MISMATCH=0
note() { printf '%-34s %s\n' "$1" "$2"; }

# 1) Tabla: ContentView completa (size 16) / TrackMetadata incompleta.
"$TOOL" meta "$TARGET" >"$OUT/meta.tsv" || fail "meta"
cv=$(awk -F'\t' '$1=="0x100041c70"' "$OUT/meta.tsv")
tm=$(awk -F'\t' '$1=="0x100042388"' "$OUT/meta.tsv")
[[ -n "$cv" && -n "$tm" ]] || fail "faltan los descriptores esperados"
echo "$cv" | awk -F'\t' '{ if ($9!="no") exit 1; if ($5!=16 || $6!=16) exit 1 }' || fail "ContentView no es completa 16/16"
echo "$tm" | awk -F'\t' '{ if ($9!="SI") exit 1 }' || fail "TrackMetadata no esta marcada Incomplete"
note "ContentView completa 16/16" "ok"
note "TrackMetadata marcada Incomplete" "ok"

# 2) ContentView: ejecuta y devuelve metadata completa.
"$TOOL" translate "$TARGET" --sym '$s9ISyWebKit11ContentViewVMa' --out "$OUT/cv" >/dev/null 2>&1 \
  || fail "translate ContentView"
node "$ROOT/tools/check_metadata.mjs" "$OUT/cv/program.wasm" 0 >"$OUT/cv.txt" 2>&1
cvrc=$?
cat "$OUT/cv.txt"
[[ $cvrc -eq 0 ]] || { note "ContentView ejecuta" "FALLO rc=$cvrc"; MISMATCH=$((MISMATCH+1)); }
[[ $cvrc -eq 0 ]] && note "ContentView ejecuta (completa)" "ok"

# 3) TrackMetadata: debe fallar (no puede devolver Complete).
"$TOOL" translate "$TARGET" --sym '$s13ISyWebKitCore13TrackMetadataVMa' --out "$OUT/tm" >/dev/null 2>&1 \
  || fail "translate TrackMetadata"
if node "$ROOT/tools/run_wasm.mjs" "$OUT/tm/program.wasm" 0 0 275336 >/dev/null 2>&1; then
  note "TrackMetadata (incompleta) falla" "FALLO: devolvio un valor"
  MISMATCH=$((MISMATCH+1))
else
  note "TrackMetadata (incompleta) falla" "ok"
fi

# 4) Control: sin tabla (--no-meta) el mismo tipo completo tampoco resuelve
#    por el shim; pero ContentView no depende de el. Se usa ProviderSnapshot.
"$TOOL" translate "$TARGET" --sym '$s13ISyWebKitCore16ProviderSnapshotVMaTm' --no-meta --out "$OUT/ps_nometa" >/dev/null 2>&1 \
  || fail "translate ProviderSnapshot --no-meta"
if node "$ROOT/tools/run_wasm.mjs" "$OUT/ps_nometa/program.wasm" 0 0 274296 >/dev/null 2>&1; then
  note "sin tabla -> falla" "FALLO: devolvio un valor"
  MISMATCH=$((MISMATCH+1))
else
  note "sin tabla -> falla" "ok"
fi

echo
if [[ $MISMATCH -eq 0 ]]; then echo "GATE PASSED: solo metadata completa se devuelve; incompleta falla"
else echo "GATE FAILED: $MISMATCH problema(s)"; exit 1; fi
