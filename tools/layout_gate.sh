#!/usr/bin/env bash
# META-06 — gate de layout derivado.
#
# Dos mitades, ambas falsables:
#  A) El FieldDescriptor NO contiene offsets. Se comprueba que la ABI del
#     record es de 12 bytes y que sus tres campos son relativos a identidad
#     (tipo y nombre), no a posicion.
#  B) El modelo elemental derivado (String=16, String?=16, URL?=16, Int=8,
#     Int?=9, Bool=1, Double?=9, align 8) reproduce los size/stride de TODOS
#     los tipos COMPLETOS con campos del artefacto.
#
# El punto B es el que da derecho a etiquetar TrackMetadata como INFERRED.
# Si algun tipo completo no cuadra, el gate falla y la etiqueta no se sostiene.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/zig-out/bin/ip2pwa"
TARGET=${1:?uso: layout_gate.sh <ipa|app|macho>}
OUT="${IP2PWA_OUT:-/tmp/opencode/ip2pwa-layout}"
mkdir -p "$OUT"
fail() { echo "LAYOUT GATE FAIL: $*" >&2; exit 1; }

"$TOOL" meta  "$TARGET" >"$OUT/meta.tsv"  || fail "meta"
"$TOOL" types "$TARGET" >"$OUT/types.txt" || fail "types"
"$TOOL" fields "$TARGET" >"$OUT/fields.tsv" || fail "fields"

node "$ROOT/tools/check_layout.mjs" "$OUT" || exit 1
