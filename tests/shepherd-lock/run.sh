#!/usr/bin/env bash
# Tree-lock test harness for the pr-shepherd skill and agent.
#
# Drives the SHIPPED shell snippets (see extract.sh) through every acquisition
# and release path, including the ones that are hard to reach in production:
# contention, stale takeover, a dirty tree, and a malformed lock file.
#
# Portable to Git Bash / MSYS2 on Windows as well as macOS and Linux. Tests
# that need a tool the host lacks are SKIPPED and counted, never silently
# dropped.
#
# Usage: bash tests/shepherd-lock/run.sh
# Exit:  0 all passed, 1 any failure.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d 2>/dev/null || mktemp -d -t shepherdlock)"
trap 'cd /; rm -rf "$WORK"' EXIT

pass=0; fail=0; skip=0
chk()  { if [ "$2" = "$3" ]; then echo "  PASS $1"; pass=$((pass+1)); else echo "  FAIL $1: got '$2' want '$3'"; fail=$((fail+1)); fi; }
skipt(){ echo "  SKIP $1 ($2)"; skip=$((skip+1)); }

# ---------------------------------------------------------------- environment
echo "=== Environment ==="
echo "  uname:        $(uname -s 2>/dev/null || echo unknown)"
echo "  bash:         ${BASH_VERSION:-<not bash>}"
echo "  git:          $(git --version 2>/dev/null | head -1)"
echo "  core.autocrlf: $(git -C "$ROOT" config core.autocrlf 2>/dev/null || echo '<unset>')"
printf '  echo escapes: '
if [ "$(echo 'a\0b' | tr -cd '\0' | wc -c | tr -d ' ')" != "0" ]; then
  echo "YES - plain echo interprets \\0 on this host (use printf '%s' for data)"
else
  echo "no - plain echo is literal here"
fi
echo "  absolute-git-dir: $(git -C "$ROOT" rev-parse --absolute-git-dir 2>/dev/null)"
echo

# ------------------------------------------------------------------- extract
echo "=== Extracting shipped snippets ==="
bash "$HERE/extract.sh" "$ROOT" "$WORK/lib" || { echo "extraction failed"; exit 1; }
echo

# ------------------------------------------------------------- fixture repo
REPO="$WORK/repo"
mkdir -p "$REPO"
(
  cd "$REPO"
  git init -q .
  git config user.email harness@example.invalid
  git config user.name harness
  git config commit.gpgsign false
  echo hi > f
  git add f
  git commit -qm init
  git branch -q pr-branch
  git symbolic-ref -q HEAD > /dev/null
) || { echo "fixture repo setup failed"; exit 1; }

BASE="$(cd "$REPO" && git rev-parse --abbrev-ref HEAD)"   # main or master
echo "fixture base branch: $BASE"
echo

reset_repo() {
  cd "$REPO"
  rm -f "$LOCK"
  git checkout -q "$BASE" 2>/dev/null
  git checkout -q -- . 2>/dev/null
  git clean -qfd 2>/dev/null
}

# ============================================================= SKILL SUITE
echo "=== Skill: Step 3a acquire / release ==="
cd "$REPO"
# shellcheck disable=SC1090
. "$WORK/lib/skill_lib.sh"
PR=42; BRANCH=pr-branch

echo "S1 no lock, clean tree -> acquires"
reset_repo; RUN_ID=runA; acquire_tree >/dev/null 2>&1; rc=$?
chk "rc" "$rc" "0"
chk "on branch" "$(git rev-parse --abbrev-ref HEAD)" "pr-branch"
chk "lock pr+run" "$(cut -d' ' -f1,2 < "$LOCK")" "42 runA"

echo "S2 our own lock (next wakeup) -> reentrant, timestamp refreshed"
reset_repo; printf '42 runA 100\n' > "$LOCK"; RUN_ID=runA
acquire_tree >/dev/null 2>&1; chk "rc" "$?" "0"
chk "refreshed" "$([ "$(cut -d' ' -f3 < "$LOCK")" -gt 100 ] && echo yes)" "yes"

echo "S3 other run, fresh lock -> backs off, tree untouched"
reset_repo; printf '99 runB %s\n' "$(date +%s)" > "$LOCK"; RUN_ID=runA
out="$(acquire_tree 2>&1)"; chk "rc" "$?" "1"
chk "backoff signalled" "$(printf '%s' "$out" | grep -c BACKOFF)" "1"
chk "branch unmoved" "$(git rev-parse --abbrev-ref HEAD)" "$BASE"
chk "lock preserved" "$(cut -d' ' -f2 < "$LOCK")" "runB"

echo "S4 other run, stale lock -> takes over"
reset_repo; printf '99 runB %s\n' "$(( $(date +%s) - 1801 ))" > "$LOCK"; RUN_ID=runA
acquire_tree >/dev/null 2>&1; chk "rc" "$?" "0"
chk "now ours" "$(cut -d' ' -f2 < "$LOCK")" "runA"

echo "S5 same PR, different run -> backs off (two shepherds, one PR)"
reset_repo; printf '42 runB %s\n' "$(date +%s)" > "$LOCK"; RUN_ID=runA
acquire_tree >/dev/null 2>&1; chk "rc" "$?" "1"
chk "branch unmoved" "$(git rev-parse --abbrev-ref HEAD)" "$BASE"

echo "S6 dirty tracked file -> backs off, no lock written, work intact"
reset_repo; echo dirt >> f; RUN_ID=runA
acquire_tree >/dev/null 2>&1; chk "rc" "$?" "1"
chk "no lock" "$([ -f "$LOCK" ] || echo none)" "none"
chk "branch unmoved" "$(git rev-parse --abbrev-ref HEAD)" "$BASE"
chk "user work intact" "$(tail -1 f)" "dirt"

echo "S7 untracked file also counts as dirty"
reset_repo; echo x > newfile; RUN_ID=runA
acquire_tree >/dev/null 2>&1; chk "rc" "$?" "1"
chk "no lock" "$([ -f "$LOCK" ] || echo none)" "none"
# A stray `git clean` in a future edit would pass the rc check and still eat this file.
chk "untracked intact" "$([ -f newfile ] && echo yes)" "yes"

echo "S8 release: ours removed / not ours preserved / absent is a no-op"
reset_repo; printf '42 runA 100\n' > "$LOCK"; RUN_ID=runA; release_lock >/dev/null
chk "ours removed" "$([ -f "$LOCK" ] || echo gone)" "gone"
printf '42 runB 100\n' > "$LOCK"; RUN_ID=runA; release_lock >/dev/null; rc=$?
chk "rc" "$rc" "0"
chk "not ours preserved" "$(cut -d' ' -f2 < "$LOCK")" "runB"
rm -f "$LOCK"; RUN_ID=runA; release_lock >/dev/null; chk "absent rc" "$?" "0"

echo "S9 lock lives in .git, so it never shows up as a working-tree change"
reset_repo; printf '42 runA 100\n' > "$LOCK"
chk "status clean" "$(git status --porcelain | wc -l | tr -d ' ')" "0"
echo

# ========================================================= PLATFORM SUITE
echo "=== Platform: malformed / foreign-encoded lock files ==="
echo "P1 CRLF lock, FRESH -> must back off (regression: this once failed OPEN)"
reset_repo; printf '42 runB %s\r\n' "$(date +%s)" > "$LOCK"; RUN_ID=runA
out="$(acquire_tree 2>&1)"; rc=$?
chk "rc" "$rc" "1"
chk "no arithmetic error" "$(printf '%s' "$out" | grep -ci arithmetic)" "0"
chk "branch unmoved" "$(git rev-parse --abbrev-ref HEAD)" "$BASE"
chk "held lock preserved" "$(cut -d' ' -f2 < "$LOCK" | tr -d '\r')" "runB"

echo "P2 CRLF lock, STALE -> still takes over"
reset_repo; printf '42 runB %s\r\n' "$(( $(date +%s) - 1801 ))" > "$LOCK"; RUN_ID=runA
out="$(acquire_tree 2>&1)"; chk "rc" "$?" "0"
chk "no arithmetic error" "$(printf '%s' "$out" | grep -ci arithmetic)" "0"

echo "P3 garbage timestamp -> treated as stale, no crash"
reset_repo; printf '42 runB notanumber\n' > "$LOCK"; RUN_ID=runA
out="$(acquire_tree 2>&1)"; chk "rc" "$?" "0"
chk "no arithmetic error" "$(printf '%s' "$out" | grep -ci arithmetic)" "0"

echo "P4 header-only / truncated lock -> no crash"
reset_repo; printf 'garbage\n' > "$LOCK"; RUN_ID=runA
out="$(acquire_tree 2>&1)"; rc=$?
chk "rc in {0,1}" "$([ "$rc" -le 1 ] && echo ok)" "ok"
chk "no arithmetic error" "$(printf '%s' "$out" | grep -ci arithmetic)" "0"

echo "P5 UTF-16LE lock (a .NET/PowerShell writer in the chain) -> no crash"
reset_repo
if command -v iconv > /dev/null 2>&1; then
  printf '42 runB 1770000000\n' | iconv -f UTF-8 -t UTF-16LE > "$LOCK" 2>/dev/null
  out="$(acquire_tree 2>&1)"; rc=$?
  chk "rc in {0,1}" "$([ "$rc" -le 1 ] && echo ok)" "ok"
  chk "no arithmetic error" "$(printf '%s' "$out" | grep -ci arithmetic)" "0"
else
  skipt "P5 UTF-16LE lock" "iconv not available"
fi
echo

# ============================================================= AGENT SUITE
echo "=== Agent: take_tree / release_tree ==="
reset_repo
LOCK="$(git rev-parse --absolute-git-dir)/ai-pack-shepherd.lock"
# shellcheck disable=SC1090
. "$WORK/lib/agent_lib.sh"
PR=42; BRANCH=pr-branch
TEST_DEADLINE=2; TEST_SLEEP=1

echo "A1 clean tree -> takes it"
reset_repo; RUN_ID=agA; take_tree >/dev/null 2>&1; chk "rc" "$?" "0"
chk "on branch" "$(git rev-parse --abbrev-ref HEAD)" "pr-branch"

echo "A2 idempotent re-call -> fast no-op, lock still ours"
RUN_ID=agA; out="$(take_tree 2>&1)"; chk "rc" "$?" "0"
chk "no second checkout" "$(printf '%s' "$out" | grep -c 'working tree on')" "0"
chk "still ours" "$(cut -d' ' -f2 < "$LOCK")" "agA"

echo "A3 held by another run -> bounded wait then BLOCKED, tree untouched"
reset_repo; printf '99 agB %s\n' "$(date +%s)" > "$LOCK"; RUN_ID=agA
out="$(take_tree 2>&1)"; chk "rc" "$?" "1"
chk "reports blocked" "$(printf '%s' "$out" | grep -c 'could not take')" "1"
chk "branch unmoved" "$(git rev-parse --abbrev-ref HEAD)" "$BASE"
chk "other lock intact" "$(cut -d' ' -f2 < "$LOCK")" "agB"

echo "A4 held but stale -> takes over"
reset_repo; printf '99 agB %s\n' "$(( $(date +%s) - 1801 ))" > "$LOCK"; RUN_ID=agA
take_tree >/dev/null 2>&1; chk "rc" "$?" "0"
chk "now ours" "$(cut -d' ' -f2 < "$LOCK")" "agA"

echo "A5 dirty tree -> BLOCKED, user work intact, no lock left behind"
reset_repo; echo dirt >> f; RUN_ID=agA
out="$(take_tree 2>&1)"; chk "rc" "$?" "1"
chk "branch unmoved" "$(git rev-parse --abbrev-ref HEAD)" "$BASE"
chk "user work intact" "$(tail -1 f)" "dirt"
chk "no lock" "$([ -f "$LOCK" ] || echo none)" "none"
# The guard prints the paths on each poll, so assert at-least-once, not exactly-once.
chk "names the paths" "$([ "$(printf '%s' "$out" | grep -c ' f$')" -ge 1 ] && echo yes)" "yes"

echo "A6 lock released mid-wait -> acquires on a later poll"
reset_repo; printf '99 agB %s\n' "$(date +%s)" > "$LOCK"; RUN_ID=agA
( sleep 1; rm -f "$LOCK" ) &
# Set it plainly rather than as `TEST_DEADLINE=8 take_tree`: a var assignment
# prefixed to a FUNCTION call persists after the call in bash but not in every
# shell, and this harness is meant to run under Git Bash too.
TEST_DEADLINE=8
take_tree >/dev/null 2>&1; rc=$?
wait 2>/dev/null
chk "rc" "$rc" "0"
chk "ours" "$(cut -d' ' -f2 < "$LOCK")" "agA"
TEST_DEADLINE=2

echo "A7 release_tree: ours / not ours / absent"
reset_repo; printf '42 agA 1\n' > "$LOCK"; RUN_ID=agA; release_tree
chk "ours removed" "$([ -f "$LOCK" ] || echo gone)" "gone"
printf '42 agB 1\n' > "$LOCK"; RUN_ID=agA; release_tree
chk "not ours kept" "$(cut -d' ' -f2 < "$LOCK")" "agB"
rm -f "$LOCK"; RUN_ID=agA; release_tree; chk "absent rc" "$?" "0"

echo "A8 cross-variant exclusion: a skill-format lock blocks the agent"
reset_repo; printf '42 1770000000-91234 %s\n' "$(date +%s)" > "$LOCK"; RUN_ID=agA
take_tree >/dev/null 2>&1; chk "agent blocked" "$?" "1"
echo

# ==================================================== SHIPPED-TEXT GUARDS
# The lock keys on $RUN_ID, so any other assignment to that name in the shipped
# instructions can strand the lock for a full TTL. Both files once carried a
# second, unrelated RUN_ID (a GitHub Actions run id) in the CI log-fetch snippet.
echo "=== Shipped text: the lock identity is never shadowed ==="
echo "G1 neither file reassigns RUN_ID from a gh command"
for f in plugin/agents/pr-shepherd.md plugin/skills/shepherd-pr/SKILL.md; do
  # Anchored so CI_RUN_ID, which legitimately holds a gh run id, does not match.
  chk "$f" "$(grep -cE '(^|[^A-Za-z0-9_])RUN_ID=\$\(gh ' "$ROOT/$f" | tr -d ' \r')" "0"
done
echo

# ------------------------------------------------------------------- result
echo "============================================"
echo "RESULT: $pass passed, $fail failed, $skip skipped"
echo "============================================"
[ "$fail" -eq 0 ]
