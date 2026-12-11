#!/usr/bin/env bash
# Exit-path test harness for the deterministic shepherd loop (issue #49).
#
# Drives the SHIPPED loop in .claude/workflows/shepherd-pr.js -- read off disk and
# wrapped, never retyped -- against scripted round results, so every one of its six
# exits executes here. Before this harness exactly ONE exit (`merge-ready` at round
# 1) had ever run anywhere, and `node --check` cannot see control-flow bugs because
# it only parses.
#
# No network, no credentials, no dependencies beyond Node's stdlib. The driver holds
# the cases; this wrapper exists so the suite is invoked like its four siblings.
#
# Portable to Git Bash / MSYS2 on Windows as well as macOS and Linux.
#
# Usage: bash tests/shepherd-loop/run.sh
# Exit:  0 all passed, 1 any failure.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d 2>/dev/null || mktemp -d -t shepherdloop)"
trap 'cd /; rm -rf "$WORK"' EXIT

DRIVER="$HERE/driver.mjs"
WORKFLOW="$ROOT/.claude/workflows/shepherd-pr.js"

echo "=== Environment ==="
echo "  uname: $(uname -s 2>/dev/null || echo unknown)"
echo "  bash:  ${BASH_VERSION:-<not bash>}"
echo "  node:  $(node --version 2>/dev/null || echo '<not found>')"
echo

if ! command -v node > /dev/null 2>&1; then
  echo "  FAIL node is not on PATH"
  echo "============================================"
  echo "RESULT: 0 passed, 1 failed"
  echo "============================================"
  exit 1
fi
for f in "$DRIVER" "$WORKFLOW"; do
  if [ ! -s "$f" ]; then
    echo "  FAIL missing or empty: $f"
    echo "============================================"
    echo "RESULT: 0 passed, 1 failed"
    echo "============================================"
    exit 1
  fi
done

# The workflow is a function BODY -- top-level `return`, top-level `await`, and the
# injected `args`/`agent`/`log` globals -- so `node --check` on it bare fails with
# "Illegal return statement". That is expected, and why the driver wraps it instead
# of importing it. Only the driver itself is syntax-checkable.
echo "=== Loop exit paths ==="
node --check "$DRIVER" || {
  echo "  FAIL driver.mjs does not parse"
  echo "============================================"
  echo "RESULT: 0 passed, 1 failed"
  echo "============================================"
  exit 1
}

node "$DRIVER" > "$WORK/out.txt" 2>&1
rc=$?
cat "$WORK/out.txt"
echo

# The driver's last line is "TOTALS <pass> <fail>". awk, not grep -c: `grep -c` exits
# 1 on zero matches, which breaks an && chain, and the counts have to come from the
# driver rather than from counting PASS lines here.
pass=$(awk '$1 == "TOTALS" { p = $2; f = $3 } END { print (p == "" ? 0 : p) }' "$WORK/out.txt")
fail=$(awk '$1 == "TOTALS" { p = $2; f = $3 } END { print (p == "" ? 1 : f) }' "$WORK/out.txt")

# A driver that dies before printing TOTALS, or exits nonzero with a clean tally,
# must not be reported as a pass.
if [ "$rc" -ne 0 ] && [ "$fail" -eq 0 ]; then
  echo "  FAIL driver exited $rc without reporting a failure"
  fail=1
fi

echo "============================================"
echo "RESULT: $pass passed, $fail failed"
echo "============================================"
[ "$fail" -eq 0 ]
