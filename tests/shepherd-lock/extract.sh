#!/usr/bin/env bash
# Extract the shepherd's tree-lock shell snippets from the SHIPPED markdown.
#
# The point of extracting rather than retyping: the tests then drive the exact
# text the plugin ships. A retyped copy can pass while the shipped snippet is
# broken, which is how this repo has been bitten before.
#
# Blocks are selected by CONTENT, not by heading or line number, so edits to
# surrounding prose do not break extraction.
#
# Usage: extract.sh <repo-root> <out-dir>
set -eu

ROOT="${1:?repo root required}"
OUT="${2:?output dir required}"
SKILL="$ROOT/plugin/skills/shepherd-pr/SKILL.md"
AGENT="$ROOT/plugin/agents/pr-shepherd.md"

for f in "$SKILL" "$AGENT"; do
  [ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }
done

mkdir -p "$OUT"
rm -f "$OUT"/block_*.sh

# Split every ```bash fenced block in a file out to its own numbered file.
split_blocks() {
  awk -v out="$2" -v tag="$3" '
    /^```bash$/ { inb=1; n++; next }
    /^```$/     { inb=0; next }
    inb         { print > (out "/block_" tag "_" n ".sh") }
  ' "$1"
}

split_blocks "$SKILL" "$OUT" skill
split_blocks "$AGENT" "$OUT" agent

# Pick a block by two required substrings (and an optional forbidden one).
pick() {
  dest="$1"; need1="$2"; need2="$3"; deny="${4:-}"
  found=""
  for b in "$OUT"/block_*.sh; do
    grep -qF "$need1" "$b" 2>/dev/null || continue
    grep -qF "$need2" "$b" 2>/dev/null || continue
    if [ -n "$deny" ] && grep -qF "$deny" "$b" 2>/dev/null; then continue; fi
    found="$b"; break
  done
  [ -n "$found" ] || { echo "could not locate block: $dest" >&2; exit 1; }
  cp "$found" "$OUT/$dest"
}

# Skill: the Route B acquisition (Step 3a) and the self-contained release.
pick acquire_raw.sh 'git status --porcelain' 'git checkout "$BRANCH"' 'take_tree()'
pick release_raw.sh 'released tree lock' 'rm -f "$LOCK"'
# Agent: the take_tree / release_tree helper pair.
pick agent_raw.sh 'take_tree()' 'release_tree()'

# Wrap the skill snippets as callable functions. `exit` becomes `return` so the
# backoff paths are reachable from a test instead of killing the harness.
{
  echo 'LOCK="$(git rev-parse --absolute-git-dir)/ai-pack-shepherd.lock"'
  echo 'LOCK_TTL=1800'
  echo 'release_lock() {'
  cat "$OUT/release_raw.sh"
  echo '  return 0'
  echo '}'
  echo 'acquire_tree() {'
  sed -e 's/^\(  *\)exit 0$/\1echo BACKOFF; return 1/' \
      -e 's/^\(  *\)exit 1$/\1echo CHECKOUT_FAIL; return 2/' \
      "$OUT/acquire_raw.sh"
  echo '  return 0'
  echo '}'
} > "$OUT/skill_lib.sh"

# Agent helpers: parameterise the bounded wait so the timeout path runs fast.
sed -e 's/+ 900))/+ ${TEST_DEADLINE:-900}))/' \
    -e 's/sleep 30/sleep ${TEST_SLEEP:-30}/' \
    "$OUT/agent_raw.sh" > "$OUT/agent_lib.sh"

# Fail loudly if a snippet lost its hardening rather than silently testing less.
grep -qF '[^0-9]' "$OUT/acquire_raw.sh" \
  || { echo "acquire block lost its digits-only timestamp guard" >&2; exit 1; }
grep -qF '[^0-9]' "$OUT/agent_raw.sh" \
  || { echo "agent block lost its digits-only timestamp guard" >&2; exit 1; }

echo "extracted: skill_lib.sh agent_lib.sh"
