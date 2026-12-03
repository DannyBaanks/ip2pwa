#!/usr/bin/env bash
# step.sh <title> <command...>: runs a build/test command, keeps the full log in
# $RUNNER_TEMP/logs, and surfaces compiler/test errors as GitHub annotations (Actions logs
# are not readable by every reviewer of this repo; annotations are).
set -uo pipefail
title="$1"; shift
mkdir -p "$RUNNER_TEMP/logs"
log="$RUNNER_TEMP/logs/$(echo "$title" | tr -c 'A-Za-z0-9' '_').log"
"$@" > "$log" 2>&1
rc=$?
errs=$(grep -E '(error:|: error |\*\* (BUILD|TEST) FAILED|Fatal error|failed \(|Test Case .* failed)' "$log" | grep -v '^warning' | awk '!seen[$0]++' | head -n 12)
if [ $rc -eq 0 ]; then
  summary=$(grep -E '(\*\* (BUILD|TEST) SUCCEEDED|Executed [0-9]+ test|Test Suite .* passed|Build complete|tests? passed)' "$log" | tail -n 3 | tr '\n' ' ' | cut -c1-900)
  echo "::notice title=$title::OK ${summary}"
else
  if [ -n "$errs" ]; then
    echo "$errs" | head -n 9 | while IFS= read -r l; do echo "::error title=$title::$(echo "${l}" | sed "s|$GITHUB_WORKSPACE/||g" | cut -c1-1500)"; done
  fi
  echo "::error title=$title exit $rc::$(tail -n 25 "$log" | sed "s|$GITHUB_WORKSPACE/||g" | tr '\n' ' ' | cut -c1-3000)"
fi
exit $rc
