#!/usr/bin/env bash
# Translate the IP2PWA-001 artifact and assemble the distributable PWA.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
C="$ROOT/corpus/001_pure_arithmetic"
TOOL="$ROOT/zig-out/bin/ip2pwa"
LD="$HOME/.swiftpm/swift-sdks/darwin.artifactbundle/toolset/bin/ld64.lld"
DIST="$ROOT/dist"

mkdir -p "$C/build" "$DIST"
[[ -f "$C/build/f.o" ]] || clang -target arm64-apple-ios17.0 -O2 -c "$C/f.c" -o "$C/build/f.o"
[[ -f "$C/build/f.macho" ]] || "$LD" -arch arm64 -platform_version ios 17.0 17.0 -e _entry -o "$C/build/f.macho" "$C/build/f.o" 2>/dev/null

"$TOOL" translate "$C/build/f.macho" --sym ip2pwa_calc --out "$DIST"
ART=$(shasum -a 256 "$C/build/f.macho" | cut -d' ' -f1)
WASM=$(shasum -a 256 "$DIST/program.wasm" | cut -d' ' -f1)

python3 - "$DIST/agent-manifest.json" "$ART" "$WASM" <<'PY'
import json, sys
out, art, wasm = sys.argv[1], sys.argv[2], sys.argv[3]
m = {
  "schema": "ip2pwa.agent-manifest.v0",
  "artifact": {
    "kind": "macho",
    "name": "IP2PWA-001 pure arithmetic",
    "arch": "arm64",
    "platform": "IOS",
    "minos": "17.0",
    "sha256": art,
    "symbol": "_ip2pwa_calc"
  },
  "runtime": {
    "engine": "wasm32 (WebAssembly MVP)",
    "entry": "run(a:i64,b:i64,c:i64)->i64",
    "translation": "aot-arm64-to-wasm-block-dispatch",
    "shims": []
  },
  "translated_modules": [{"module": "program.wasm", "sha256": wasm}],
  "capabilities_implemented": [
    "integer arithmetic (64/32-bit, wrapping)",
    "NZCV flags, conditional select/negate",
    "branches (b, b.cond, cbz/cbnz, tbz/tbnz)",
    "stack load/store (8/4-bit widths)",
    "unsigned multiply high (umulh)",
    "division with ARM divide-by-zero semantics"
  ],
  "limitations": [
    "no Objective-C dispatch",
    "no Foundation/UIKit",
    "no Metal/CoreGraphics",
    "single function per module",
    "no heap, no dynamic linking"
  ],
  "evidence": {
    "gate": "tools/gate.sh",
    "classification": "DEMONSTRATED",
    "note": "native == interpreter == wasm on 8 vectors, O0 and O2 artifacts"
  },
  "authority": "none: this manifest describes the build, it does not grant permissions"
}
open(out, "w").write(json.dumps(m, indent=2) + "\n")
PY

echo "PWA ready in $DIST"
ls -1 "$DIST"
