#!/usr/bin/env bash
# Mergeability test harness for the pr-shepherd skill and agent (issue #51).
#
# Drives the SHIPPED mergeability logic -- the skill's Step 2 `case` and the agent's
# `can_merge` -- against a stubbed `gh`, for every value GitHub can return, including
# the two that used to be read as "fine": UNKNOWN and a failed fetch.
#
# The defect this guards: a conflicted PR looks healthy to the state machine (CI
# green, reviewer approving, no threads), so it fell through to the polling routes,
# burned the whole wait budget, and escalated as "CI or reviewer appears stuck".
#
# Portable to Git Bash / MSYS2 on Windows as well as macOS and Linux.
#
# Usage: bash tests/shepherd-conflict/run.sh
# Exit:  0 all passed, 1 any failure.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d 2>/dev/null || mktemp -d -t shepherdconflict)"
trap 'cd /; rm -rf "$WORK"' EXIT

SKILL="$ROOT/plugin/skills/shepherd-pr/SKILL.md"
AGENT="$ROOT/plugin/agents/pr-shepherd.md"
WORKFLOW="$ROOT/.claude/workflows/shepherd-pr.js"
DOCS="$ROOT/docs/SHEPHERDING.md"

pass=0; fail=0
chk() { if [ "$2" = "$3" ]; then echo "  PASS $1"; pass=$((pass+1)); else echo "  FAIL $1: got '$2' want '$3'"; fail=$((fail+1)); fi; }

echo "=== Environment ==="
echo "  uname: $(uname -s 2>/dev/null || echo unknown)"
echo "  bash:  ${BASH_VERSION:-<not bash>}"
echo

# ---------------------------------------------------------------- extraction
# Select by CONTENT, so prose edits do not break extraction and a retyped copy
# cannot pass while the shipped snippet is broken.
echo "=== Extracting shipped snippets ==="

# Skill: the Step 2 block that sets MERGEABLE / CONFLICTED / MERGE_UNKNOWN.
awk '
  /^```bash$/ { inb=1; buf=""; next }
  /^```$/     { if (inb && buf ~ /MERGE_UNKNOWN=0/ && buf ~ /CONFLICTING\) CONFLICTED=1/) printf "%s", buf; inb=0; next }
  inb         { buf = buf $0 "\n" }
' "$SKILL" > "$WORK/skill_raw.sh"
# The block is a fragment of a much larger Step 2; keep only the mergeability part
# and wrap it in a function so the tests can call it repeatedly.
{
  echo 'read_mergeability() {'
  sed -n '/^MERGE_UNKNOWN=0/,/^esac/p' "$WORK/skill_raw.sh"
  echo '}'
} > "$WORK/skill_lib.sh"

# Skill: the wait/fix escalation block, whose wording is what the user actually reads.
awk '
  /^```bash$/ { inb=1; buf=""; next }
  /^```$/     { if (inb && buf ~ /Max wait iterations/) printf "%s", buf; inb=0; next }
  inb         { buf = buf $0 "\n" }
' "$SKILL" > "$WORK/escalate_raw.sh"
{
  echo 'escalate() {'
  cat "$WORK/escalate_raw.sh"
  echo '}'
} > "$WORK/escalate_lib.sh"

# Agent: the can_merge helper.
awk '
  /^```bash$/ { inb=1; buf=""; next }
  /^```$/     { if (inb && buf ~ /can_merge\(\) \{/) printf "%s", buf; inb=0; next }
  inb         { buf = buf $0 "\n" }
' "$AGENT" > "$WORK/agent_lib.sh"

for f in skill_lib agent_lib escalate_lib; do
  if [ ! -s "$WORK/$f.sh" ]; then echo "  FAIL extraction: $f is empty"; exit 1; fi
  if ! bash -n "$WORK/$f.sh"; then echo "  FAIL extraction: $f does not parse"; exit 1; fi
done
grep -q 'MERGE_UNKNOWN=1' "$WORK/skill_lib.sh" || { echo "  FAIL skill snippet lost its UNKNOWN arm"; exit 1; }
grep -q 'can_merge() {'   "$WORK/agent_lib.sh" || { echo "  FAIL agent snippet missing can_merge"; exit 1; }
grep -q 'MAX_WAIT_ITER' "$WORK/escalate_lib.sh" || { echo "  FAIL escalation snippet lost its wait guard"; exit 1; }
echo "  skill: $(wc -l < "$WORK/skill_lib.sh" | tr -d ' ') lines   agent: $(wc -l < "$WORK/agent_lib.sh" | tr -d ' ') lines"
echo

# -------------------------------------------------------------------- stub gh
# $GH_MERGEABLE is what `gh pr view --json mergeable` answers; GH_FAIL=1 makes the
# call fail outright, as a network or auth error would.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_ARGV_LOG:-/dev/null}"
case "$*" in
  *"--json mergeable"*)
    [ "${GH_FAIL:-0}" = "1" ] && { echo "error connecting to api.github.com" >&2; exit 1; }
    printf '%s\n' "${GH_MERGEABLE:-}" ;;
  *) ;;
esac
exit 0
STUB
chmod +x "$WORK/bin/gh"
PATH="$WORK/bin:$PATH"; export PATH

# shellcheck disable=SC1090
. "$WORK/skill_lib.sh"
# shellcheck disable=SC1090
. "$WORK/agent_lib.sh"
# shellcheck disable=SC1090
. "$WORK/escalate_lib.sh"
PR=42

echo "=== Skill Step 2: mergeable -> CONFLICTED / MERGE_UNKNOWN ==="

echo "C1 CONFLICTING -> conflicted, not unknown"
GH_MERGEABLE=CONFLICTING read_mergeability > /dev/null 2>&1
chk "CONFLICTED" "$CONFLICTED" "1"
chk "MERGE_UNKNOWN" "$MERGE_UNKNOWN" "0"

echo "C2 MERGEABLE -> clean"
GH_MERGEABLE=MERGEABLE read_mergeability > /dev/null 2>&1
chk "CONFLICTED" "$CONFLICTED" "0"
chk "MERGE_UNKNOWN" "$MERGE_UNKNOWN" "0"

echo "C3 UNKNOWN -> unknown, and NOT conflicted (async computation, not a conflict)"
GH_MERGEABLE=UNKNOWN read_mergeability > /dev/null 2>&1
chk "CONFLICTED" "$CONFLICTED" "0"
chk "MERGE_UNKNOWN" "$MERGE_UNKNOWN" "1"

echo "C4 empty answer -> unknown, never clean"
GH_MERGEABLE="" read_mergeability > /dev/null 2>&1
chk "MERGE_UNKNOWN" "$MERGE_UNKNOWN" "1"
chk "CONFLICTED" "$CONFLICTED" "0"

echo "C5 a value GitHub has not defined yet -> unknown, never clean"
GH_MERGEABLE=SOMETHING_NEW read_mergeability > /dev/null 2>&1
chk "MERGE_UNKNOWN" "$MERGE_UNKNOWN" "1"
chk "CONFLICTED" "$CONFLICTED" "0"

echo "C6 fetch fails (network/auth) -> unknown, never clean, and says so"
out="$(GH_FAIL=1 GH_MERGEABLE=MERGEABLE read_mergeability 2>&1)"
chk "MERGE_UNKNOWN" "$MERGE_UNKNOWN" "1"
chk "CONFLICTED" "$CONFLICTED" "0"
# -q, not -c against an exact count: the assertion is "it says unknown", and counting
# lines would start failing if the warning were ever reflowed onto two.
chk "warns" "$(printf '%s' "$out" | grep -qi 'unknown' && echo yes)" "yes"
echo

echo "=== Agent can_merge: three values, never a failure ==="
for pair in "CONFLICTING CONFLICTING" "MERGEABLE MERGEABLE" "UNKNOWN UNKNOWN" " UNKNOWN" "WEIRD UNKNOWN"; do
  val="${pair%% *}"; want="${pair##* }"
  got="$(GH_MERGEABLE="$val" can_merge 2>/dev/null)"; rc=$?
  chk "gh says '${val:-<empty>}' -> $want (rc $rc)" "$got|$rc" "$want|0"
done
got="$(GH_FAIL=1 can_merge 2>/dev/null)"; rc=$?
chk "fetch failure -> UNKNOWN, rc 0" "$got|$rc" "UNKNOWN|0"
echo

echo "=== Skill escalation wording: blame only what was actually observed ==="
# The escalation is the last thing the user reads, so its wording IS the behaviour.
# Driven in a subshell because the shipped block ends in `exit 1`.
esc() {   # esc <WAIT_ITER> <CONFLICTED> <MERGE_UNKNOWN> -> echoes the message
  ( ITER=0; MAX_ITER=10; MAX_WAIT_ITER=30; PR=42
    WAIT_ITER="$1"; CONFLICTED="$2"; MERGE_UNKNOWN="$3"
    escalate ) 2>&1
}

echo "U1 wait budget exhausted with mergeability resolved -> CI/reviewer wording"
out=$(esc 30 0 0)
chk "says CI or reviewer" "$(printf '%s' "$out" | grep -c 'CI or reviewer appears stuck')" "1"
chk "does not mention mergeability" "$(printf '%s' "$out" | grep -ci 'mergeab')" "0"

echo "U2 wait budget exhausted while mergeable is UNKNOWN -> names mergeability instead"
out=$(esc 30 0 1)
chk "names the real condition" "$(printf '%s' "$out" | grep -ci 'never resolved mergeability')" "1"
chk "does not blame CI or reviewer" "$(printf '%s' "$out" | grep -c 'CI or reviewer appears stuck')" "0"
chk "still escalates to the user" "$(printf '%s' "$out" | grep -ci 'manually')" "1"

echo "U3 a conflict on the escalating pass still yields to Route I (no message at all)"
out=$(esc 30 1 0)
chk "silent, Route I reports it" "$(printf '%s' "$out" | grep -c 'Max wait iterations')" "0"

echo "U4 the fix budget is untouched by mergeability (MAX_ITER counts fix attempts)"
out=$( ( ITER=10; MAX_ITER=10; WAIT_ITER=0; MAX_WAIT_ITER=30; PR=42
         CONFLICTED=0; MERGE_UNKNOWN=1; escalate ) 2>&1 )
chk "fix escalation fires" "$(printf '%s' "$out" | grep -c 'Max fix iterations')" "1"
echo

echo "=== Workflow: an unresolved mergeable has its own bounded exit ==="

echo "U5 the exit exists and is bounded by a named constant"
chk "MAX_UNKNOWN_ROUNDS defined" "$(grep -c 'const MAX_UNKNOWN_ROUNDS' "$WORKFLOW")" "1"
chk "the counter gates the exit" \
  "$([ "$(grep -c 'unknownRounds >= MAX_UNKNOWN_ROUNDS' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"
chk "the counter resets on a resolved read" \
  "$([ "$(grep -c 'else unknownRounds = 0' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"
chk "the detail names mergeability, not findings" \
  "$([ "$(grep -c 'never resolved mergeability' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"

echo "U6 it is evaluated BEFORE the convergence checker, which would misdescribe it"
chk "unknown exit precedes convergence" "$(awk '
  /unknownRounds >= MAX_UNKNOWN_ROUNDS/ { u=NR }
  /Convergence: identical/              { c=NR }
  END { print (u && c && u < c) ? "yes" : "no" }
' "$WORKFLOW")" "yes"

echo "U7 an empty blocking-finding set is never counted as findings re-raised"
chk "the increment is guarded" \
  "$([ "$(grep -c 'sameTitles && notFewer && hadFindings' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"
chk "hadFindings reads both rounds" "$(awk '
  /const hadFindings/ { print (/prev.critical/ && /r.criticalCount/) ? "yes" : "no" }
' "$WORKFLOW")" "yes"
echo

echo "=== Agent: the same bound, carried the only way a prompt can carry it ==="
chk "names a consecutive-read bound" \
  "$([ "$(grep -ci 'three consecutive UNKNOWN' "$AGENT")" -ge 1 ] && echo yes)" "yes"
chk "forbids blaming CI or the reviewer" \
  "$([ "$(grep -c 'do not report it as CI or the reviewer being stuck' "$AGENT")" -ge 1 ] && echo yes)" "yes"
chk "says why no shell variable can hold it" \
  "$([ "$(grep -c 'fresh shell' "$AGENT")" -ge 1 ] && echo yes)" "yes"
chk "it is a listed exit condition" \
  "$([ "$(grep -c 'mergeability that' "$AGENT")" -ge 1 ] && echo yes)" "yes"
echo

echo "=== Shipped text: routing, ordering, and the no-rebase rule ==="

echo "T1 nothing routes on mergeStateStatus (it says BLOCKED on healthy PRs)"
for f in "$SKILL" "$AGENT" "$WORKFLOW"; do
  # Prose may NAME the field to warn about it; what must not appear is a test of it.
  n=$(grep -cE 'mergeStateStatus[^a-zA-Z]*(==|=|!=|\)|\]|then)' "$f" || true)
  chk "$(basename "$f")" "$(printf '%s' "$n" | tr -d ' \r')" "0"
done

echo "T2 the done/success paths require mergeability"
chk "skill Route A guards on CONFLICTED" \
  "$([ "$(grep -c 'CONFLICTED == 0 AND MERGE_UNKNOWN == 0' "$SKILL")" -ge 2 ] && echo yes)" "yes"
chk "agent done check requires MERGEABLE" \
  "$([ "$(grep -c 'MERGE_STATE" = "MERGEABLE"' "$AGENT")" -ge 1 ] && echo yes)" "yes"
chk "workflow exits conflicted before merge-ready" \
  "$(awk '/outcome: .conflicted./{c=NR} /outcome: .merge-ready./{m=NR} END{print (c>0 && c<m) ? "yes" : "no"}' "$WORKFLOW")" "yes"
# UNKNOWN mergeability must gate merge-ready in the workflow too, not only in the
# skill's Route A. The variants are independent state machines: the skill's guard is
# no safety net for the workflow, so a clean verdict plus unresolved mergeability
# would otherwise be reported as merge-ready.
chk "workflow round schema carries mergeUnknown" \
  "$([ "$(grep -c 'mergeUnknown' "$WORKFLOW")" -ge 3 ] && echo yes)" "yes"
chk "workflow merge-ready requires resolved mergeability" \
  "$([ "$(grep -cF 'r.verdictClean && !r.mergeUnknown' "$WORKFLOW")" -ge 1 ] && echo yes)" "yes"

echo "T2b a mid-loop conflict EXITS, it is not just announced"
# The defect this catches (found in review, not by this harness): the done check had a
# comment saying "report blocked and STOP" over code that fell through, so a conflict
# landing mid-loop reached the terminal-verdict guard -- which did not test
# MERGE_STATE -- and the agent exited blaming the reviewer.
chk "done check exits on CONFLICTING" "$(awk '
  /MERGE_STATE=\$\(can_merge\)/ { seen=1 }
  seen && /MERGE_STATE" = "CONFLICTING"/ { armed=1 }
  armed && /exit 0/ { print "yes"; exit }
  seen && /VERDICT" != "APPROVED"/ { exit }     # reached the verdict guard first
' "$AGENT")" "yes"
# The guard spans several continued lines with MERGE_STATE above VERDICT, so look in a
# small window before the verdict test rather than at a single line.
chk "terminal-verdict guard also tests MERGE_STATE" \
  "$([ "$(grep -B3 'VERDICT" != "APPROVED"' "$AGENT" | grep -c 'MERGE_STATE" = "MERGEABLE"')" -ge 1 ] && echo yes)" "yes"
chk "skill wait escalation yields to a conflict" \
  "$([ "$(grep -c 'WAIT_ITER" -ge "$MAX_WAIT_ITER" ] && \[ "$CONFLICTED" -eq 0' "$SKILL")" -ge 1 ] && echo yes)" "yes"

echo "T3 no variant resolves the conflict itself"
for f in "$SKILL" "$AGENT" "$WORKFLOW"; do
  chk "$(basename "$f") forbids it" \
    "$([ "$(grep -ciE 'never (resolve a merge conflict|rebase)|do NOT rebase' "$f")" -ge 1 ] && echo yes)" "yes"
done

echo "T4 the conflict exit is terminal (no wakeup) in the skill"
chk "Route I says no wakeup" \
  "$([ "$(grep -c 'print CONFLICT REPORT, stop (no ScheduleWakeup)' "$SKILL")" -ge 1 ] && echo yes)" "yes"

echo "T5 docs list the new exit and the UNKNOWN rule"
chk "SHEPHERDING.md has a Mergeability section" "$(grep -c '^## Mergeability' "$DOCS")" "1"
# -F, not an escaped backtick: GNU grep reads \` as the start-of-buffer anchor (a GNU
# extension), so '\`conflicted\`' matches nothing on Linux while matching a literal
# backtick on BSD/macOS grep. This test passed locally and failed in CI for exactly
# that reason.
chk "lists the conflicted outcome" "$([ "$(grep -cF '`conflicted`' "$DOCS")" -ge 1 ] && echo yes)" "yes"
chk "states UNKNOWN is not clean" "$([ "$(grep -ci 'UNKNOWN. is unknown, not clean' "$DOCS")" -ge 1 ] && echo yes)" "yes"
echo

echo "============================================"
echo "RESULT: $pass passed, $fail failed"
echo "============================================"
[ "$fail" -eq 0 ]
