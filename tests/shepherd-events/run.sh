#!/usr/bin/env bash
# Event-wait test harness for the pr-shepherd agent.
#
# Drives the SHIPPED wait_for_pr_event helper (extracted from
# plugin/agents/pr-shepherd.md by content, not by line number) through every
# path, against a stubbed `gh` on PATH: a real event, a timeout, a disabled
# subscription, and a `gh` too old to know the command.
#
# The invariant under test is that the helper decides NOTHING: it returns 0 on
# every path, so correctness lives in the caller's unconditional state read.
#
# Portable to Git Bash / MSYS2 on Windows as well as macOS and Linux.
#
# Usage: bash tests/shepherd-events/run.sh
# Exit:  0 all passed, 1 any failure.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d 2>/dev/null || mktemp -d -t shepherdevents)"
trap 'cd /; rm -rf "$WORK"' EXIT

AGENT="$ROOT/plugin/agents/pr-shepherd.md"
SKILL="$ROOT/plugin/skills/shepherd-pr/SKILL.md"
WORKFLOW="$ROOT/.claude/workflows/shepherd-pr.js"

pass=0; fail=0
chk() { if [ "$2" = "$3" ]; then echo "  PASS $1"; pass=$((pass+1)); else echo "  FAIL $1: got '$2' want '$3'"; fail=$((fail+1)); fi; }

echo "=== Environment ==="
echo "  uname: $(uname -s 2>/dev/null || echo unknown)"
echo "  bash:  ${BASH_VERSION:-<not bash>}"
echo

# ---------------------------------------------------------------- extraction
# Select the fenced block BY CONTENT. A retyped copy of the helper could pass
# while the shipped one is broken, which is the whole point of extracting.
echo "=== Extracting the shipped helper ==="
awk '
  /^```bash$/ { inb=1; buf=""; next }
  /^```$/     { if (inb && buf ~ /wait_for_pr_event\(\) \{/) printf "%s", buf; inb=0; next }
  inb         { buf = buf $0 "\n" }
' "$AGENT" > "$WORK/wait_lib.sh"

if ! grep -q 'wait_for_pr_event() {' "$WORK/wait_lib.sh"; then
  echo "  FAIL extraction: no wait_for_pr_event block found in $AGENT"
  exit 1
fi
# A snippet that lost its timeout or its status-8 arm would pass the behavioural
# tests below against a stub while failing in production, so assert the shape.
for needle in '--timeout "$TMO"' '8)' 'POLL_SECS:-30' 'PR_URL:-'; do
  if ! grep -qF -- "$needle" "$WORK/wait_lib.sh"; then
    echo "  FAIL extraction: shipped helper is missing '$needle'"
    exit 1
  fi
done
echo "  extracted $(wc -l < "$WORK/wait_lib.sh" | tr -d ' ') lines"
echo

# -------------------------------------------------------------------- stub gh
# Modes are chosen by $GH_MODE. The stub records its argv so the test can assert
# what the helper actually asked GitHub for.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_ARGV_LOG:?}"
# NB: the availability probe is `gh event listen --help`, so the --help case has
# to be matched on the whole argv, not on $2.
case "$*" in
  "pr view"*)
    echo "https://github.com/o/r/pull/42"
    exit 0 ;;
  "event listen --help")
    [ "${GH_MODE}" = "unsupported" ] && exit 1
    exit 0 ;;
  "event listen"*)
    case "${GH_MODE}" in
      event)    exit 0 ;;   # an event arrived
      timeout)  exit 8 ;;   # --timeout elapsed
      disabled) echo "event subscriptions are not enabled" >&2; exit 4 ;;
      *) exit 0 ;;
    esac ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/gh"
PATH="$WORK/bin:$PATH"
export PATH

# shellcheck disable=SC1090
. "$WORK/wait_lib.sh"

PR_URL="https://github.com/o/r/pull/42"
POLL_SECS=3          # the shipped helper reads this; see elapsed_of on why not 1
export POLL_SECS

# `date +%s` truncates to whole seconds, so a call that straddles a second boundary
# reads as 1s elapsed having slept not at all. With POLL_SECS=1 that was
# indistinguishable from the fallback sleep, and "did not sleep" failed roughly once
# in eight runs. POLL_SECS=3 with a threshold of 2 leaves no ambiguous value: a
# no-sleep path reads 0 or 1, a sleeping path reads 2 or 3.
elapsed_of() {        # elapsed_of <cmd...> -> echoes whole seconds
  t0=$(date +%s); "$@" > "$WORK/out" 2>&1; rc=$?
  t1=$(date +%s); echo "$((t1 - t0)) $rc"
}

EV_CHECK=com.github.pull_request.check_suite.status.changed.v1
EV_REVIEW=com.github.pull_request.review.submitted.v1

echo "=== wait_for_pr_event: every path returns 0 and decides nothing ==="

echo "E1 an event arrives -> returns 0 immediately, no fallback sleep"
read -r secs rc <<< "$(GH_MODE=event GH_ARGV_LOG="$WORK/log1" elapsed_of wait_for_pr_event "$EV_CHECK" 5m)"
chk "rc" "$rc" "0"
chk "did not sleep" "$([ "$secs" -lt 2 ] && echo yes)" "yes"
chk "reports the event" "$(grep -c 'event:' "$WORK/out")" "1"

echo "E2 timeout (status 8) -> returns 0, says nothing arrived, no sleep"
read -r secs rc <<< "$(GH_MODE=timeout GH_ARGV_LOG="$WORK/log2" elapsed_of wait_for_pr_event "$EV_REVIEW" 15m)"
chk "rc" "$rc" "0"
chk "did not sleep" "$([ "$secs" -lt 2 ] && echo yes)" "yes"
# -E, not BRE: `\|` is GNU-only alternation, so on BSD/macOS grep this searched for a
# LITERAL "fail|error" and the assert-zero passed vacuously. Portable alternation
# needs -E.
chk "not reported as failure" "$(grep -ciE 'fail|error' "$WORK/out")" "0"
chk "says no event" "$(grep -c 'no event' "$WORK/out")" "1"

echo "E3 subscription disabled -> returns 0 AND sleeps (busy-spin guard)"
read -r secs rc <<< "$(GH_MODE=disabled GH_ARGV_LOG="$WORK/log3" elapsed_of wait_for_pr_event "$EV_CHECK" 5m)"
chk "rc" "$rc" "0"
chk "slept instead of spinning" "$([ "$secs" -ge 2 ] && echo yes)" "yes"
chk "says it fell back" "$(grep -ci 'falling back' "$WORK/out")" "1"

echo "E4 gh too old to know the command -> returns 0, plain poll, never calls listen"
read -r secs rc <<< "$(GH_MODE=unsupported GH_ARGV_LOG="$WORK/log4" elapsed_of wait_for_pr_event "$EV_CHECK" 5m)"
chk "rc" "$rc" "0"
chk "slept" "$([ "$secs" -ge 2 ] && echo yes)" "yes"
# The availability probe is expected; what must NOT happen is an actual wait.
chk "probed availability" "$(grep -c -- 'event listen --help' "$WORK/log4")" "1"
chk "no wait attempted" "$(grep -c -- 'event listen --resource' "$WORK/log4")" "0"

echo "E5 the request carries a resource and a bounded timeout"
GH_MODE=event GH_ARGV_LOG="$WORK/log5" wait_for_pr_event "$EV_REVIEW" 15m > /dev/null 2>&1
chk "passes --resource \$PR_URL" "$(grep -c -- "--resource $PR_URL" "$WORK/log5")" "1"
chk "passes the event type" "$(grep -c -- "--event $EV_REVIEW" "$WORK/log5")" "1"
chk "passes --timeout" "$(grep -c -- '--timeout 15m' "$WORK/log5")" "1"

echo "E6 PR_URL unset in a fresh shell -> re-derived, not silently dropped"
unset PR_URL
GH_MODE=event GH_ARGV_LOG="$WORK/log6" PR=42 wait_for_pr_event "$EV_CHECK" 5m > /dev/null 2>&1
chk "derived it from gh" "$(grep -c -- 'pr view 42 --json url' "$WORK/log6")" "1"
chk "resource is not empty" "$(grep -c -- '--resource https://' "$WORK/log6")" "1"
chk "no empty --resource" "$(grep -c -- '--resource --event' "$WORK/log6")" "0"
PR_URL="https://github.com/o/r/pull/42"
echo

# ------------------------------------------------------------- shipped text
echo "=== Shipped text: scope and fallbacks ==="

echo "T1 the skill does NOT block on events (stated non-goal: it uses ScheduleWakeup)"
chk "no gh event listen in the skill" "$(grep -c 'gh event listen' "$SKILL" | tr -d ' \r')" "0"
chk "skill still schedules wakeups" "$([ "$(grep -c 'ScheduleWakeup' "$SKILL")" -ge 1 ] && echo yes)" "yes"

echo "T2 the agent waits on both event types it has routes for"
for ev in "$EV_CHECK" "$EV_REVIEW"; do
  chk "agent waits on ${ev##*.pull_request.}" "$([ "$(grep -cF "$ev" "$AGENT")" -ge 1 ] && echo yes)" "yes"
done

echo "T3 the workflow prefers events and keeps a fallback"
chk "workflow uses gh event listen" "$([ "$(grep -c 'gh event listen' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"
chk "workflow keeps gh run watch fallback" "$([ "$(grep -c 'gh run watch' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"
chk "workflow names status 8" "$([ "$(grep -c 'exit 8' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"

echo "T4 the docs record the skill non-goal, so it is not 'fixed' later"
chk "SHEPHERDING.md explains it" \
  "$([ "$(grep -c 'non-goal' "$ROOT/docs/SHEPHERDING.md")" -ge 1 ] && echo yes)" "yes"
echo

echo "============================================"
echo "RESULT: $pass passed, $fail failed"
echo "============================================"
[ "$fail" -eq 0 ]
