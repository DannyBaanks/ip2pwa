#!/usr/bin/env bash
# G07 — clasificación de las referencias indirectas de __swift5_typeref.
#
# Contadores completos, sin `grep -m` ni truncados: todo sale de la salida
# íntegra de `ip2pwa extrefs` y de `swift-demangle` (oráculo oficial).
set -uo pipefail
target=${1:?uso: extrefs_report.sh <ipa|app|macho>}
here=$(cd "$(dirname "$0")" && pwd)
bin=${IP2PWA_BIN:-$here/../zig-out/bin/ip2pwa}
dem=${SWIFT_DEMANGLE:-swift-demangle}

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
"$bin" extrefs "$target" >"$tmp/x.tsv"

echo "== fixups y slots =="
awk '/^# fixups:/ { sub(/^# /, ""); print "  " $0 }' "$tmp/x.tsv"

echo
echo "== estado de cada referencia indirecta =="
awk -F'\t' '$1 !~ /^#/ && NF >= 2 { c[$2]++ } END { for (k in c) printf "  %-20s %6d\n", k, c[k] }' "$tmp/x.tsv" | sort -k2 -nr

echo
echo "== simbolos externos: unicos y por modulo (demangler) =="
awk -F'\t' '$2 == "bind" { print $3 }' "$tmp/x.tsv" | sort -u >"$tmp/syms"
echo "  referencias con bind : $(awk -F'\t' '$2 == "bind"' "$tmp/x.tsv" | wc -l)"
echo "  simbolos unicos      : $(wc -l <"$tmp/syms")"
"$dem" <"$tmp/syms" >"$tmp/dem"
paste -d'\t' "$tmp/syms" "$tmp/dem" | awk -F'\t' '$1 == $2 { n++ } END { printf "  sin demanglear     : %d\n", n + 0 }'
sed -E 's/^(nominal type descriptor for |protocol descriptor for |opaque type descriptor for |type metadata accessor for )//' "$tmp/dem" |
  sed 's/^_//' | awk -F'[.(]' '{ print $1 }' | sort | uniq -c | sort -rn | sed 's/^/  /'

echo
echo "== referencias por nombre (slot -> texto manglado) =="
awk -F'\t' '$2 == "nombre_manglado" { n++ } END { printf "  %d\n", n + 0 }' "$tmp/x.tsv"
