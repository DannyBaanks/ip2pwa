#!/usr/bin/env bash
# TYPE-ID-02 / G04 — oráculo independiente para la identidad de tipos.
#
# Tres fuentes independientes:
#   A. grafo de context descriptors reconstruido por ip2pwa (parent chain).
#   B. símbolos `$s…Mn` de la tabla de símbolos del propio artefacto.
#   C. demangler oficial de Swift (swift-demangle) aplicado a B.
#
# A se compara con la normalización de C. Una discrepancia es un fallo duro.
# Los símbolos NO son la fuente de la identidad: sólo la comprobación.
set -euo pipefail

ipa=${1:?uso: typeid_oracle.sh <ipa|app|macho>}
here=$(cd "$(dirname "$0")" && pwd)
bin=${IP2PWA_BIN:-$here/../zig-out/bin/ip2pwa}
dem=${SWIFT_DEMANGLE:-swift-demangle}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

"$bin" typeid "$ipa" >"$tmp/typeid.tsv"
awk -F'\t' '$1 !~ /^#/ && NF >= 6 { print $5 }' "$tmp/typeid.tsv" >"$tmp/syms"
"$dem" <"$tmp/syms" >"$tmp/dem"

python3 - "$tmp/typeid.tsv" "$tmp/dem" <<'PY'
import re, sys

rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1]) if not l.startswith("#") and l.strip()]
dem = [l.rstrip("\n") for l in open(sys.argv[2])]
assert len(rows) == len(dem), f"filas={len(rows)} demangleados={len(dem)}"

PREFIX = "nominal type descriptor for "

def norm(text):
    """Normaliza el texto del demangler al formato del grafo.
    Un contexto anónimo aparece como '(Name in _HASH)': se convierte en
    '<anonymous>.Name', que es exactamente lo que el grafo produce sin inventar.
    Devuelve None si el demangler no pudo con el símbolo."""
    s = text.strip()
    if not s.startswith(PREFIX):
        return None
    s = s[len(PREFIX):]
    s = re.sub(r"\(([^()]+) in _[0-9A-Fa-f0-9]+\)", r"<anonymous>.\1", s)
    return s

ok = mismatch = undem = nosym = 0
bad = []
for (addr, kind, status, depth, sym, ident), d in zip(rows, dem):
    if sym == "-":
        nosym += 1
        continue
    got = norm(d)
    if got is None:
        undem += 1
        continue
    if got == ident:
        ok += 1
    else:
        mismatch += 1
        bad.append((addr, ident, got, sym))

print(f"descriptores con simbolo : {ok + mismatch + undem + nosym}")
print(f"  identidad == demangle   : {ok}")
print(f"  DISCREPANCIA            : {mismatch}")
print(f"  no demangleable         : {undem}")
print(f"  sin simbolo             : {nosym}")
for addr, ident, got, sym in bad[:10]:
    print(f"  ! {addr} grafo={ident!r} demangler={got!r} {sym}")
sys.exit(1 if mismatch else 0)
PY
