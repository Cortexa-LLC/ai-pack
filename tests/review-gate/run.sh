#!/usr/bin/env bash
# Tests for the "Claude verdict" gate in .github/workflows/claude-pr-review.yml.
#
# The gate is the only required check that can stop a merge on review findings, and
# it was fail-open in a specific way: the review prompt mapped a Major finding to the
# `comment` verdict, and the gate only failed on CHANGES_REQUESTED. So a review could
# list a Major issue while every check stayed green -- observed on PR #55 -- which also
# contradicted plugin/agents/reviewer.md, whose "Verdict rules" say Major blocks.
#
# This harness extracts the SHIPPED gate script out of the workflow YAML (by content,
# with awk -- no YAML library needed) and runs it against a stubbed `gh`, so the thing
# under test is the script CI actually runs.
#
# Usage: bash tests/review-gate/run.sh
# Exit:  0 all passed, 1 any failure.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d 2>/dev/null || mktemp -d -t reviewgate)"
trap 'cd /; rm -rf "$WORK"' EXIT

WF="$ROOT/.github/workflows/claude-pr-review.yml"
REVIEWER="$ROOT/plugin/agents/reviewer.md"

pass=0; fail=0
chk() { if [ "$2" = "$3" ]; then echo "  PASS $1"; pass=$((pass+1)); else echo "  FAIL $1: got '$2' want '$3'"; fail=$((fail+1)); fi; }

echo "=== Environment ==="
echo "  uname: $(uname -s 2>/dev/null || echo unknown)"
echo "  bash:  ${BASH_VERSION:-<not bash>}"
echo "  awk:   $(awk --version 2>/dev/null | head -1 || echo 'BSD awk (no --version)')"
echo

# ---------------------------------------------------------------- extraction
# Find the verdict step by its name, then its `run: |` block, then dedent the block.
echo "=== Extracting the shipped gate script ==="
awk '
  /^[[:space:]]*-[[:space:]]*name:[[:space:]]*Enforce review verdict/ { instep=1; next }
  instep && /^[[:space:]]*run:[[:space:]]*\|/ {
    match($0, /^[[:space:]]*/); indent = RLENGTH + 2; inrun = 1; next
  }
  inrun {
    if ($0 ~ /^[[:space:]]*$/) { print ""; next }
    match($0, /^[[:space:]]*/)
    if (RLENGTH < indent) { exit }
    print substr($0, indent + 1)
  }
' "$WF" > "$WORK/verdict.sh"

# -E, not BRE `\|`: alternation via `\|` is a GNU extension that a strict BSD grep
# reads as a literal pipe, which would make this check fail for the wrong reason.
if ! grep -qE 'Enforce|STATE=|PAYLOAD=' "$WORK/verdict.sh"; then
  echo "  FAIL extraction: the verdict step was not found in $WF"; exit 1
fi
bash -n "$WORK/verdict.sh" || { echo "  FAIL extraction: the shipped gate script does not parse"; exit 1; }
# Shape checks: a gate that lost any of these would pass the behavioural cases below
# for the wrong reason.
for needle in 'CHANGES_REQUESTED' 'Critical|Major' 'exit 1'; do
  grep -qE -- "$needle" "$WORK/verdict.sh" || { echo "  FAIL extraction: gate script is missing '$needle'"; exit 1; }
done
echo "  extracted $(wc -l < "$WORK/verdict.sh" | tr -d ' ') lines"
echo

# ----------------------------------------------------------------- fixtures
mkdir -p "$WORK/bodies"
cat > "$WORK/bodies/major.md" <<'EOF'
## Critical Issues
_None._

## Major Issues

**`plugin/agents/pr-shepherd.md:624` — CONFLICTING can be masked**

Some explanation of the finding.

## Minor Issues
- a nit
EOF
cat > "$WORK/bodies/critical.md" <<'EOF'
## Critical Issues

**`a.sh:1` — command injection**

## Major Issues
_None._
EOF
cat > "$WORK/bodies/clean.md" <<'EOF'
## Critical Issues
_None._

## Major Issues
_None._

## Minor Issues
- a nit
EOF
# The shape that produced a FALSE POSITIVE in an earlier draft: an approving review
# that writes "None." and then explains why. PR #50's real review looked like this.
cat > "$WORK/bodies/none-plus-prose.md" <<'EOF'
## Major Issues

None.

The previously-flagged `RUN_ID` naming collision is correctly resolved and enforced by
test G1. The CRLF fail-open regression is covered by tests P1-P2, with **bold** used
mid-sentence here deliberately.

---

## Minor Issues
- a nit
EOF
cat > "$WORK/bodies/freeform.md" <<'EOF'
Looks good to me. Nothing worth raising.
EOF
cat > "$WORK/bodies/bulleted-major.md" <<'EOF'
## Major Issues
- **`x.md:4` — a finding written as a bullet**
EOF
# The format plugin/agents/reviewer.md actually SPECIFIES: `- [file:line] Issue — Fix`,
# a plain bullet with no bold anywhere. A backstop that keyed on `**` alone missed it
# entirely, so a review written exactly as documented could carry Major findings with
# a non-blocking verdict and still pass the gate.
cat > "$WORK/bodies/plain-bullet-major.md" <<'EOF'
## Critical Issues
_None._

## Major Issues
- [x.md:4] — bullet without bold
EOF
# Guard for the bracket form's false-positive edge: prose that OPENS with a markdown
# link is not a finding. A link carries no file:line citation, which is what the
# gate's second test requires.
cat > "$WORK/bodies/none-plus-link.md" <<'EOF'
## Major Issues

None.

[The design note](https://example.invalid/x) explains why the asymmetry is deliberate.

## Minor Issues
- a nit
EOF
# Same shape, but the link's bracket text itself contains a colon. An earlier draft
# keyed on "a colon inside the brackets" and would have counted this as a finding.
cat > "$WORK/bodies/none-plus-colon-link.md" <<'EOF'
## Major Issues

_None._

[Section: mergeability](https://example.invalid/d) covers the asymmetry in full.

## Minor Issues
- a nit
EOF
# The REAL false positive, from this PR's own run 48685933338: an APPROVING review
# whose Major section says "_None._" and then recaps the now-fixed issues as BOLDED
# PROSE. Each recap names a file but no line number. A gate that counted any `**`
# line red-gated this clean PR, which is why a file:line citation is required.
cat > "$WORK/bodies/none-plus-bold-recap.md" <<'EOF'
## Critical Issues

_None._

## Major Issues

_None._ Both previously-raised Major issues are now fixed:

**Previously blocked (now fixed): `plugin/agents/pr-shepherd.md` — mid-loop conflict masked by terminal-verdict guard.** The done-check now calls `can_merge()` and exits on `CONFLICTING`.

**Previously blocked (now fixed): `claude-pr-review.yml` — gate backstop missed `[file:line]` finding format.** The awk pattern now accepts both forms.

## Minor Issues
- a nit
EOF
# A URL with an explicit port carries a colon-digit of its own, so the file:line test
# has to ignore URLs. `https://host.corp.com:8443/x` is not a citation.
cat > "$WORK/bodies/none-plus-port-url.md" <<'EOF'
## Major Issues

_None._

[The tracker](https://tracker.example.invalid:8443/browse/PROJ-42) has the follow-up.
EOF

# Verbatim shape from run 48697508829: an approving review whose Major section
# declares _None._ and then recaps a FIXED gate bug by quoting the very host:port
# that bug was about. The quoted citation is a real citation -- it was lifted from
# the finding -- so no formatting test can tell it from a live one. Only the marker
# can, which is why the marker is now a contract in the prompt.
cat > "$WORK/bodies/none-plus-quoted-citation.md" <<'EOF'
## Critical Issues

_None._

## Major Issues

_None._

All three previously-raised blockers from the prior rounds are verified fixed:

**Previously blocked (now fixed): URL-with-port false positive in awk backstop.** The gate now strips all `scheme://…` URLs from the line before the `[^[:space:]]:[0-9]` citation test, defeating `host.corp.com:8443`. G6e exercises this exact fixture.

## Minor Issues
- a nit
EOF

# The hole the marker contract deliberately opens, pinned so it stays visible: a
# section that declares _None._ and then lists a real finding anyway. That body
# contradicts itself, and the verdict mapping is still the primary gate.
cat > "$WORK/bodies/none-then-real-finding.md" <<'EOF'
## Major Issues

_None._

**`plugin/agents/pr-shepherd.md:624` — CONFLICTING can be masked**
EOF

# A section that says None without the underscores, which the bot also emits.
cat > "$WORK/bodies/bare-none-plus-recap.md" <<'EOF'
## Major Issues

None.

**Fixed:** the earlier finding at `tests/review-gate/run.sh:117` is resolved.
EOF

# A finding written as its own SUB-HEADING of the severity section, titled with a
# backticked file:line. Two real bodies in this repo's review history (PR #48) use
# exactly this shape. The old gate missed them twice over: the first `###` closed the
# section, and the title opens with a backtick rather than `**` or `[`.
cat > "$WORK/bodies/subheading-major.md" <<'EOF'
## Critical Issues
_None._

## Major Issues
### `.claude/workflows/shepherd-pr.js:107` — Order-sensitive title join defeats stuck detection

The join is order-sensitive, so two rounds raising the same findings in a
different order compare unequal.
EOF

# plugin/agents/reviewer.md's AUDIT MODE mandates `### Reproduced` / `### Read-only`
# tiers, which puts every audit finding one level BELOW them. The section has to stay
# open across both the tier heading and the finding under it.
cat > "$WORK/bodies/audit-tier-major.md" <<'EOF'
## Major Issues

### Reproduced (demonstrated by execution)

- **`src/app.py:88`** — the retry loop never terminates
EOF

# The no-line-number trade, applied to a sub-heading title. This is the real
# `pr27` body's shape: a file is named, no line is. It falls through to the verdict
# mapping, exactly as a bulleted finding without a line number does.
cat > "$WORK/bodies/subheading-no-line.md" <<'EOF'
## Critical Issues
### [SECURITY] Unrestricted `Bash` tool grants arbitrary shell execution
**`.github/workflows/claude-pr-review.yml` — `claude -p` invocation**

The tool list carries no pattern restriction.
EOF

# A tier heading on its own must not populate an empty section: no opener, no
# citation, no finding.
cat > "$WORK/bodies/empty-audit-tiers.md" <<'EOF'
## Critical Issues
_None._

### Reproduced (demonstrated by execution)

### Read-only (not executed)

## Minor Issues
- [x.md:4] — a nit
EOF

# Headings written with NO space after the hashes. The gate has always opened a
# section on `##Critical Issues`, so it must also close one on `##Minor Issues` --
# when only the opening rule tolerated the missing space, the Critical section ran on
# past every heading and the nit below read as a blocking finding.
cat > "$WORK/bodies/nospace-headings-nit.md" <<'EOF'
##Critical Issues
Nothing worth raising in this diff.

##Minor Issues
- [x.md:4] a nit, not blocking
EOF

# The same inconsistency in the other direction: a finding titled as a no-space
# sub-heading was never tested, because the sub-heading rule required the space too.
cat > "$WORK/bodies/nospace-subheading-major.md" <<'EOF'
##Critical Issues
_None._

##Major Issues
###`app/api.py:12` unchecked index
EOF

# The line shapes that must NOT read as headings, or they would end a section early
# and hide every finding below them. A review of this repo quotes both.
cat > "$WORK/bodies/hash-number-and-shebang.md" <<'EOF'
## Critical Issues
#46 is where this pattern came from, and
#!/usr/bin/env bash is how the script opens.
- [x.md:4] real finding below both
EOF

# ------------------------------------------------------------------ stub gh
# Needs python3 only to JSON-encode a review body for the stub below. Present on
# ubuntu-latest and macOS, which are the only platforms this harness runs on.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Emits the GraphQL shape the gate queries. $GH_STATE and $GH_BODY_FILE drive it, and
# $GH_FAIL=1 makes every attempt fail, to exercise the fail-closed path.
[ "${GH_FAIL:-0}" = "1" ] && { echo "api error" >&2; exit 1; }
BODY=$(python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read()))' < "${GH_BODY_FILE:-/dev/null}")
cat <<JSON
{"data":{"repository":{"pullRequest":{"reviews":{"nodes":[
 {"state":"COMMENTED","body":"an older review on an older head","commit":{"oid":"oldsha"}},
 {"state":"${GH_STATE}","body":${BODY},"commit":{"oid":"abc123"}}
]}}}}}
JSON
STUB
chmod +x "$WORK/bin/gh"
PATH="$WORK/bin:$PATH"; export PATH

export REPO=o/r PR_NUMBER=55 HEAD_SHA=abc123 HAS_TOKEN=true REVIEW_RESULT=success IS_FORK_OR_DRAFT=false

# gate <state> <body-file> -> echoes the exit code; stdout+stderr land in $WORK/out
gate() {
  GH_STATE="$1" GH_BODY_FILE="${2:-/dev/null}" bash "$WORK/verdict.sh" > "$WORK/out" 2>&1
  echo $?
}

echo "=== Findings must block, whatever verdict the model emitted ==="

echo "G1 Major finding + comment verdict (the PR #55 case) -> gate FAILS"
rc=$(gate COMMENTED "$WORK/bodies/major.md")
chk "exit" "$rc" "1"
chk "names the mismatch" "$(grep -c 'Blocking findings with a non-blocking verdict' "$WORK/out")" "1"

echo "G2 Major finding + approve verdict (model ignored the mapping) -> gate FAILS"
chk "exit" "$(gate APPROVED "$WORK/bodies/major.md")" "1"

echo "G3 Critical finding + approve verdict -> gate FAILS"
chk "exit" "$(gate APPROVED "$WORK/bodies/critical.md")" "1"

echo "G4 a finding written as a bullet still counts -> gate FAILS"
chk "exit" "$(gate APPROVED "$WORK/bodies/bulleted-major.md")" "1"

echo "G4b a finding in reviewer.md's documented plain-bullet format -> gate FAILS"
# `- [file:line] Issue — Fix` carries no bold, so a `**`-only backstop let the
# documented format through. This is the regression guard for that hole.
rc=$(gate APPROVED "$WORK/bodies/plain-bullet-major.md")
chk "exit" "$rc" "1"
chk "names the mismatch" "$(grep -c 'Blocking findings with a non-blocking verdict' "$WORK/out")" "1"
echo

echo "=== Clean reviews must NOT be red-gated ==="

echo "G5 approve with every section None -> gate passes"
chk "exit" "$(gate APPROVED "$WORK/bodies/clean.md")" "0"

echo "G6 approve that writes None and then explains why -> gate passes"
# Prose inside a findings section is not a finding. Counting it would red-gate a clean
# PR; this is the exact false positive an earlier draft of the gate produced.
rc=$(gate APPROVED "$WORK/bodies/none-plus-prose.md")
chk "exit" "$rc" "0"
chk "no blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6b approve whose prose opens with a markdown link -> gate passes"
# A line starting `[text](url)` is prose, not a `[file:line]` finding; the gate's
# colon requirement is what keeps these apart.
rc=$(gate APPROVED "$WORK/bodies/none-plus-link.md")
chk "exit" "$rc" "0"
chk "no blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6c approve whose prose link has a colon inside the brackets -> gate passes"
rc=$(gate APPROVED "$WORK/bodies/none-plus-colon-link.md")
chk "exit" "$rc" "0"
chk "no blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6d approve that recaps fixed issues as bolded prose -> gate passes"
# Regression guard for run 48685933338, where this exact body red-gated an approved,
# otherwise-green PR. A recap names a file but no line; a finding names both.
rc=$(gate APPROVED "$WORK/bodies/none-plus-bold-recap.md")
chk "exit" "$rc" "0"
chk "no blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6e approve whose prose link has a URL PORT -> gate passes"
# `:8443` is a port, not a line number. Raised in review against the commit that
# introduced the file:line test; the suggested narrowing to `[^/][^[:space:]]:[0-9]`
# does not fix it (the character before `m:8443` is `o`), so the gate strips URLs off
# the line before looking for a citation.
rc=$(gate APPROVED "$WORK/bodies/none-plus-port-url.md")
chk "exit" "$rc" "0"
chk "no blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6f approve that recaps a fixed issue by QUOTING its citation -> gate passes"
# Regression guard for run 48697508829, which red-gated this PR at 14/15 green. The
# recap quotes `host.corp.com:8443`; every formatting test calls that a citation,
# because it is one. The section's _None._ marker is the only thing that separates a
# quoted citation from a raised one.
rc=$(gate APPROVED "$WORK/bodies/none-plus-quoted-citation.md")
chk "exit" "$rc" "0"
chk "no blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6f2 the marker needs no underscores, and may carry prose on its own line"
rc=$(gate APPROVED "$WORK/bodies/bare-none-plus-recap.md")
chk "exit" "$rc" "0"
chk "no blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6g DECLARED HOLE: _None._ followed by a real finding is NOT caught here"
# Pinned on purpose rather than left to be discovered. A body that declares a section
# empty and then fills it contradicts itself; the Critical/Major -> request-changes
# mapping is the primary gate, and this backstop only covers that mapping being
# ignored. If this assertion ever flips, the marker short-circuit was removed and the
# G6f class of false positive is back.
rc=$(gate APPROVED "$WORK/bodies/none-then-real-finding.md")
chk "exit" "$rc" "0"
chk "gate stayed quiet" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G6h a findings section with NO marker still blocks (the marker is required)"
# The contract cuts both ways: no marker means the section is declaring content, so
# the citation test applies as before. This is G2 re-read as a marker test.
rc=$(gate APPROVED "$WORK/bodies/major.md")
chk "exit" "$rc" "1"
chk "blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "1"

echo "G6i prompt and reviewer.md both require the marker, so the gate can rely on it"
chk "prompt mandates _None._" \
  "$([ "$(grep -cF 'must open with `_None._` as' "$WF")" -ge 1 ] && echo yes)" "yes"
chk "prompt says commentary goes after it" \
  "$([ "$(grep -c 'Write any commentary AFTER that marker' "$WF")" -ge 1 ] && echo yes)" "yes"
# Same parity discipline as G13: the CI prompt and the shipped agent must not
# diverge, or a consumer's reviewer writes bodies this gate misreads.
chk "reviewer.md requires it too" \
  "$([ "$(grep -cF 'opens with `_None._` on its own first line' "$REVIEWER")" -ge 1 ] && echo yes)" "yes"
echo

echo "G7 free-form approval with no section headings -> gate passes"
chk "exit" "$(gate APPROVED "$WORK/bodies/freeform.md")" "0"

echo "G8 comment verdict with nothing structured -> gate passes"
chk "exit" "$(gate COMMENTED "$WORK/bodies/freeform.md")" "0"
echo

echo "=== Pre-existing gate behaviour is unchanged ==="

echo "G9 CHANGES_REQUESTED still fails, with its own message"
rc=$(gate CHANGES_REQUESTED "$WORK/bodies/major.md")
chk "exit" "$rc" "1"
chk "attributed to the reviewer" "$(grep -c 'Reviewer requested changes' "$WORK/out")" "1"

echo "G10 no review on this head, but one was expected -> fails closed"
rc=$(gate NONE "$WORK/bodies/clean.md")
chk "exit" "$rc" "1"
chk "says none was posted" "$(grep -c 'No review posted' "$WORK/out")" "1"

echo "G11 API unreachable -> fails closed, not blind"
GH_FAIL=1 GH_STATE=APPROVED GH_BODY_FILE="$WORK/bodies/clean.md" \
  bash "$WORK/verdict.sh" > "$WORK/out" 2>&1
chk "exit" "$?" "1"
chk "says it cannot determine" "$(grep -c 'Cannot determine review state' "$WORK/out")" "1"

echo "G12 fork or draft PR -> passes trivially, no review expected"
IS_FORK_OR_DRAFT=true bash "$WORK/verdict.sh" > "$WORK/out" 2>&1
chk "exit" "$?" "0"
echo

echo "=== A severity section extends through its sub-headings ==="

echo "G14 a finding written as a backtick-titled sub-heading -> gate FAILS"
# Both of the old gate's reasons for missing this are covered: the section must
# survive the `###`, and the title's backtick opener must count.
rc=$(gate APPROVED "$WORK/bodies/subheading-major.md")
chk "exit" "$rc" "1"
chk "blocking error" "$(grep -c 'Blocking findings' "$WORK/out")" "1"

echo "G14b a finding under an AUDIT MODE tier sub-heading -> gate FAILS"
# The finding is a normal bullet; what was broken is the section ending at the tier
# heading above it, two lines earlier.
chk "exit" "$(gate APPROVED "$WORK/bodies/audit-tier-major.md")" "1"

echo "G14c DECLARED HOLE: a sub-heading finding naming a file but no line is NOT caught"
# Same trade as a bulleted finding without a line number: a recap names a file, a
# finding names both, and red-gating a clean PR is the more expensive error. The real
# body this mirrors still blocks via its other section; the verdict mapping remains
# the primary gate. If this flips, the citation test was loosened.
rc=$(gate APPROVED "$WORK/bodies/subheading-no-line.md")
chk "exit" "$rc" "0"
chk "gate stayed quiet" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G14d a heading at the section's own level still ENDS it"
# The regression guard for the extent rule: `## Minor Issues` must still close
# `## Critical Issues`, or every nit below it would read as a blocking finding.
rc=$(gate APPROVED "$WORK/bodies/empty-audit-tiers.md")
chk "exit" "$rc" "0"
chk "gate stayed quiet" "$(grep -c 'Blocking findings' "$WORK/out")" "0"
echo

echo "=== A heading is recognised the same way everywhere ==="

echo "G15 no-space headings: a nit under ##Minor Issues does NOT block"
# The fail-CLOSED this pins: the gate opens a section on `##Critical Issues`, so a
# close rule that demanded the space left the section open across every later heading
# and red-gated a clean PR on its nits.
rc=$(gate APPROVED "$WORK/bodies/nospace-headings-nit.md")
chk "exit" "$rc" "0"
chk "gate stayed quiet" "$(grep -c 'Blocking findings' "$WORK/out")" "0"

echo "G15b no-space headings: a sub-heading finding still COUNTS -> gate FAILS"
# The fail-OPEN in the same inconsistency, caught by the same one-spelling fix.
chk "exit" "$(gate APPROVED "$WORK/bodies/nospace-subheading-major.md")" "1"

echo "G15c a line opening with #46 or #! is not a heading and does not end a section"
# Regression guard for the heading test itself: loosening it to accept any `#` run
# would make either line close the Critical section and hide the finding below.
chk "exit" "$(gate APPROVED "$WORK/bodies/hash-number-and-shebang.md")" "1"
echo

echo "=== The prompt mapping matches plugin/agents/reviewer.md ==="

echo "G13 both say a Major finding blocks"
chk "reviewer.md: Major only -> REQUEST CHANGES" \
  "$([ "$(grep -ci 'Major only.*REQUEST CHANGES' "$REVIEWER")" -ge 1 ] && echo yes)" "yes"
chk "workflow maps Major to request-changes" \
  "$([ "$(grep -c 'any Major finding (no Critical)        -> request-changes' "$WF")" -ge 1 ] && echo yes)" "yes"
# The divergence that caused this: the workflow prompt said `comment` while
# reviewer.md said REQUEST CHANGES, and nothing compared the two.
chk "workflow no longer maps Major to comment" \
  "$(grep -c 'any Major finding (no Critical)        -> comment' "$WF")" "0"
echo

echo "============================================"
echo "RESULT: $pass passed, $fail failed"
echo "============================================"
[ "$fail" -eq 0 ]
