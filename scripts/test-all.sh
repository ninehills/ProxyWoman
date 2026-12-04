#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
extra=("$@")
targets=$(sed -n 's/^ *name: "\([A-Za-z]*Tests\)",*$/\1/p' Package.swift)
[[ -n "$targets" ]] || { echo "no test targets" >&2; exit 1; }
log=$(mktemp "${TMPDIR:-/tmp}/pw-test.XXXXXX"); trap 'rm -f "$log"' EXIT
run_one() {
  swift test ${extra[@]+"${extra[@]}"} --filter "^$1\." >"$log" 2>&1 &
  local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do
    if ((w >= 180)); then
      pkill -P "$pid" 2>/dev/null; kill "$pid" 2>/dev/null; pkill -f "swiftpm-testing-helper.*--filter \^$1" 2>/dev/null
      wait "$pid" 2>/dev/null; return 2
    fi
    sleep 2; ((w += 2))
  done
  wait "$pid" 2>/dev/null; grep -q 'Test run with' "$log"
}
fail=0
for t in $targets; do
  run_one "$t" || { echo "$t: retrying"; run_one "$t"; }
  if s=$(grep -E 'Test run with' "$log"); then
    echo "$t: ${s#* }"
    if [[ "$s" == *failed* ]]; then cat "$log"; fail=1; fi
  else echo "$t: no result"; tail -40 "$log"; fail=1; fi
done
exit $fail
