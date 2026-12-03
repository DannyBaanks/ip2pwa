#!/usr/bin/env bash
# Build the IPWA host for a PHYSICAL iPhone from Linux with xtool + the Darwin SDK,
# bundle the verified ISyMusic.ipwa into it, and leave an unsigned IPA that iLoader signs.
#
# usage: native/ios/linux/build-ipa.sh [--pkg <ISyMusic.ipwa>] [out.ipa]
#
# It does NOT sign: signing is the user's Apple identity, done by iLoader
# (see docs/ipwa/SIGNING.md). Nothing is fetched from the network here.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"

pkg="${IPWA_PKG:-}"
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --pkg) pkg="$2"; shift 2 ;;
    *) out="$1"; shift ;;
  esac
done
[[ -n "$pkg" ]] || { echo "no package: pass --pkg <ISyMusic.ipwa> or set IPWA_PKG" >&2; exit 2; }
[[ -f "$pkg" ]] || { echo "package not found: $pkg" >&2; exit 2; }
out="${out:-$here/dist/IPWAHost-unsigned.ipa}"

echo "== package =="
node "$repo/tools/ipwa/ipwa.mjs" verify "$pkg"
rm -rf "$here/App/Resources/ISyMusic.ipwa.d"
mkdir -p "$here/App/Resources"
node "$repo/tools/ipwa/ipwa.mjs" extract "$pkg" "$here/App/Resources/ISyMusic.ipwa.d" | tee "$here/.extract.txt"

digest="$(grep -oE 'digest [0-9a-f]{64}' "$here/.extract.txt" | cut -d' ' -f2)"
[[ ${#digest} -eq 64 ]] || { echo "no digest from extract" >&2; exit 1; }

echo "== build (xtool) =="
export HOME="${HOME:-/home/danny}"
(cd "$here" && xtool dev build -c release --ipa)

built="$here/xtool/IPWAHost.ipa"
[[ -f "$built" ]] || { echo "xtool produced no IPA at $built" >&2; exit 1; }

echo "== assemble =="
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
unzip -q "$built" -d "$tmp"
app="$tmp/Payload/IPWAHost.app"

# xtool leaves $(...) variables unresolved; resolve them like ISyWebKit/iSyCodeMovil do,
# and pin the package digest. A build that ships without a pin would silently accept
# any package, so this is a hard failure if it cannot be set.
python3 -I - "$app/Info.plist" "$digest" <<'PY'
import plistlib, re, sys
path, digest = sys.argv[1], sys.argv[2]
info = plistlib.load(open(path, "rb"))
values = {"PRODUCT_BUNDLE_IDENTIFIER": "dev.ip2pwa.IPWAHost",
          "EXECUTABLE_NAME": "IPWAHost", "PRODUCT_NAME": "IPWAHost"}
def resolve(v):
    if isinstance(v, str):
        return re.sub(r"\$\((\w+)\)", lambda m: values[m.group(1)], v)
    if isinstance(v, list):
        return [resolve(x) for x in v]
    if isinstance(v, dict):
        return {k: resolve(x) for k, x in v.items()}
    return v
info = resolve(info)
left = [k for k, v in info.items() if isinstance(v, str) and "$(" in v]
if left:
    sys.exit(f"unresolved build settings: {left}")
info["MinimumOSVersion"] = "16.0"
info["IPWAExpectedDigest"] = digest
plistlib.dump(info, open(path, "wb"), fmt=plistlib.FMT_BINARY)
print("Info.plist:", info["CFBundleIdentifier"], info["CFBundleShortVersionString"],
      "min", info["MinimumOSVersion"], "pin", info["IPWAExpectedDigest"])
PY

# Folder reference, same layout XcodeGen's `type: folder` produces: <app>/ISyMusic.ipwa.d/
rm -rf "$app/ISyMusic.ipwa.d"
cp -a "$here/App/Resources/ISyMusic.ipwa.d" "$app/ISyMusic.ipwa.d"

mkdir -p "$(dirname "$out")"
rm -f "$out"
# Byte-reproducible container: fixed mtimes, no extra fields, sorted entry order.
# Without this, two builds of identical inputs produce different IPAs (zip stores mtimes).
epoch="${SOURCE_DATE_EPOCH:-315532800}" # 1980-01-01, the zip epoch
find "$tmp" -exec touch -h -d "@$epoch" {} +
(cd "$tmp" && find Payload -type f | LC_ALL=C sort | zip -q -X -0 "$out" -@)

echo "== binary =="
python3 -I - "$app/IPWAHost" <<'PY'
import struct, sys
d = open(sys.argv[1], "rb").read()
assert struct.unpack("<I", d[:4])[0] == 0xfeedfacf, "not a 64-bit Mach-O"
cpu, sub, ft = struct.unpack("<iiI", d[4:16])
assert cpu == 0x0100000C, f"cputype {cpu:#x} is not arm64"
off, ncmds, plat = 32, struct.unpack("<I", d[20:24])[0], None
for _ in range(ncmds):
    cmd, size = struct.unpack("<II", d[off:off+8])
    if cmd == 0x32:
        plat = struct.unpack("<I", d[off+8:off+12])[0]
    off += size
print(f"arm64 MH_EXECUTE, LC_BUILD_VERSION platform={plat} (2=iOS)")
assert plat == 2, f"platform {plat} is not iOS"
PY

echo "== ipa =="
echo "$out"
ls -l "$out"
sha256sum "$out"
echo "package sha256: $(sha256sum "$pkg" | cut -d' ' -f1)"
echo "package digest: $digest"
