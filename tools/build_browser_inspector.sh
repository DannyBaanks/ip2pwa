#!/usr/bin/env bash
# Compila el inspector a wasm32-freestanding para que corra en el navegador.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-${IP2PWA_INSPECT_WASM:-/tmp/opencode/wb/inspect.wasm}}"
mkdir -p "$(dirname "$OUT")"

zig build-exe "$ROOT/src/wasm_api.zig" \
  -target wasm32-freestanding \
  -O ReleaseSmall \
  -fno-entry \
  -rdynamic \
  --export-memory \
  -femit-bin="$OUT"

echo "inspect.wasm -> $OUT ($(stat -c%s "$OUT") bytes)"
