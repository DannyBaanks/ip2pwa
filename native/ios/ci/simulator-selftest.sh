#!/usr/bin/env bash
# simulator-selftest.sh <udid> <path/to/IPWAHost.app>
# Installs the Debug app in a booted iOS Simulator, launches it with -IPWASelfTest, waits for
# Documents/ipwa-selftest.json (written by App/SelfTest.swift) and turns it into annotations.
# Exit 1 if the self-test never finished or any REQUIRED check failed.
set -uo pipefail
udid="$1"; app="$2"; bundle=dev.ip2pwa.IPWAHost
out="$RUNNER_TEMP/selftest"; mkdir -p "$out"
xcrun simctl boot "$udid" 2>/dev/null || true
xcrun simctl bootstatus "$udid" -b > /dev/null
xcrun simctl install "$udid" "$app" || { echo "::error title=simulator::install failed"; exit 1; }
xcrun simctl launch "$udid" "$bundle" -IPWASelfTest > "$out/launch.txt" 2>&1 || { echo "::error title=simulator::launch failed: $(cat "$out/launch.txt")"; exit 1; }
data=$(xcrun simctl get_app_container "$udid" "$bundle" data)
json="$data/Documents/ipwa-selftest.json"
done=no
for i in $(seq 1 120); do
  if [ -f "$json" ] && python3 -c "import json,sys; sys.exit(0 if json.load(open('$json')).get('done') else 1)" 2>/dev/null; then done=yes; break; fi
  sleep 2
done
xcrun simctl io "$udid" screenshot "$out/screenshot.png" > /dev/null 2>&1 || true
[ -f "$json" ] && cp "$json" "$out/ipwa-selftest.json"
if [ "$done" != yes ]; then
  xcrun simctl spawn "$udid" log show --last 5m --style compact --predicate 'process == "IPWAHost"' > "$out/app.log" 2>&1 || true
  crash=$(ls -t ~/Library/Logs/DiagnosticReports/IPWAHost* 2>/dev/null | head -n 1)
  [ -n "$crash" ] && echo "::error title=self-test crash::$(head -c 2500 "$crash" | tr '\n' ' ')"
  echo "::error title=self-test did not finish::partial=$( [ -f "$json" ] && head -c 1500 "$json" | tr '\n' ' ') log=$(grep -E 'ipwa|IPWA|error|fault' "$out/app.log" | tail -n 15 | tr '\n' ' ' | cut -c1-2000)"
  exit 1
fi
python3 - "$json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
info = r.get("info", {})
checks = r["checks"]
def esc(s): return str(s).replace("%", "%25").replace("\r", "").replace("\n", "%0A")
print(f"::notice title=iOS self-test environment::{esc(json.dumps({k: info.get(k) for k in ('environment','systemVersion','model','userAgent','bootSeconds','pin','audioRoute','audioSampleRate','audioOutputChannels','webPlatform')}))}")
print(f"::notice title=iOS self-test host::{esc(json.dumps({'host': info.get('host'), 'capabilities': info.get('capabilities')}))}")
passed = [c for c in checks if c["ok"]]
lines = [("PASS " if c["ok"] else ("FAIL " if c["required"] else "WARN ")) + c["name"] + (f" — {c['detail']}" if c["detail"] else "") for c in checks]
# pass list in chunks (annotation count is limited per step)
chunk, chunks = "", []
for l in lines:
    l = l[:300]
    if len(chunk) + len(l) > 3500: chunks.append(chunk); chunk = ""
    chunk += l + "\n"
chunks.append(chunk)
for i, c in enumerate(chunks[:6]):
    print(f"::notice title=iOS self-test checks {i+1}/{len(chunks)}::{esc(c)}")
bad = [c for c in checks if not c["ok"] and c["required"]]
warn = [c for c in checks if not c["ok"] and not c["required"]]
for c in bad[:9]: print(f"::error title=iOS self-test FAIL::{esc(c['name'] + ' — ' + c['detail'])}")
for c in warn[:9]: print(f"::warning title=iOS self-test (observational)::{esc(c['name'] + ' — ' + c['detail'])}")
print(f"::notice title=iOS self-test result::{len(passed)}/{len(checks)} checks passed; required failures: {len(bad)}; observational failures: {len(warn)}")
sys.exit(1 if bad else 0)
PY
