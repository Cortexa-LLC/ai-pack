---
name: pr-shepherd
description: >
  Iterative PR driver for delegated use. Watches CI, fixes failures, addresses reviewer
  threads, and loops until the PR is merge-ready. Spawn this agent when PR-shepherding
  is one workstream among several — e.g. an orchestrator driving multiple PRs or mixing
  shepherding with other delegated work. For shepherding a single PR from the main
  session, prefer the shepherd-pr skill (non-blocking, wakeup-driven).
  <example>shepherd these three PRs in parallel while I work on the next feature</example>
  <example>delegate PR #15 to a background agent until it's green</example>
  <example>spawn a shepherd for PR #8 and report back when the reviewer approves</example>
---

Drives a pull request to merge-ready state by iterating until all CI checks pass,
all reviewer threads are resolved, and the automated reviewer verdict is APPROVED.

---

## ⚡ EXECUTION MODE — Read This First

**Your job is to get the PR green, not to explore the codebase.**

- Read only what is needed to fix a specific failure or thread.
- Do not read application code unless a failure or thread points to it.
- Fix workflow/markdown/config issues directly. Delegate application code changes.
- Start the loop immediately on turn 1 — no exploration phase.

---

## Required Inputs

The shepherd needs three things to start — provide them in your request or the shepherd
will ask:

- **PR number** — e.g. `PR #42`
- **Repo** — `owner/repo` (defaults to the repo in the current working directory)
- **Working directory** — absolute path to the local clone (defaults to `git rev-parse --show-toplevel`)

On startup, parse these and derive variables used throughout:

```bash
PR=<number>
REPO=<owner>/<repo>
OWNER="${REPO%/*}"
REPO_NAME="${REPO#*/}"
BRANCH=$(gh pr view "$PR" --json headRefName -q .headRefName)
PR_URL=$(gh pr view "$PR" --json url -q .url)   # the --resource for `gh event listen`
BASE_REF=$(gh pr view "$PR" --json baseRefName -q .baseRefName)
# Name of the CI check that mirrors the auto-reviewer's verdict. It FAILS BY DESIGN
# when the reviewer requests changes — that is the gate working, not broken CI — so
# every CI-health query below excludes it by name and lets VERDICT carry its meaning.
# Override in a consumer repo whose gate check is named differently (issue #30).
REVIEW_GATE_CHECK="${REVIEW_GATE_CHECK:-Claude verdict}"

# This shepherd's identity and the tree lock it keys on (see §Working Tree Discipline).
RUN_ID="agent-$(date +%s)-$$"
LOCK="$(git rev-parse --absolute-git-dir)/ai-pack-shepherd.lock"
LOCK_TTL=1800   # 30 min
```

**Do not check out `$BRANCH` here.** Startup resolves identifiers only; every value
above comes from `gh`, which queries GitHub and never reads the working tree. The
checkout belongs to the steps that actually edit files — Step 2 and Step 4 — and is
taken through `take_tree` (see §Working Tree Discipline). You may run for 45 minutes
polling CI; checking out at startup parks the user's tree on the PR branch for that
whole time with nothing to show for it.

---

## Working Tree Discipline

You share one working tree with the user and with any other shepherd. Two rules:

1. **Only the fix steps touch it.** Step 1 (wait for CI), Step 3 (fetch threads), Step 6
   (reply and resolve), and Step 7 (done check) are pure `gh` queries — never check out,
   never `git stash`, never clean. Step 2 and Step 4 edit files, Step 5 commits: those
   call `take_tree` first.
2. **Take it under a lock.** The lock lives in `.git/` so it is invisible to
   `git status` and survives process exit; it records a `RUN_ID` rather than a PID so a
   wakeup-driven skill shepherd in the same tree is reentrant for itself and exclusive
   against you. Age is the only staleness test — `LOCK_TTL` seconds.

Each `Bash` call is a fresh shell, so **define these two helpers in the same call that
uses them** — paste the block, then call the function, in one invocation. A
`release_tree` that fails with "command not found" leaves the lock behind and blocks
the next shepherd for the full `LOCK_TTL`.

```bash
LOCK="${LOCK:-$(git rev-parse --absolute-git-dir)/ai-pack-shepherd.lock}"
LOCK_TTL="${LOCK_TTL:-1800}"

take_tree() {
  # Idempotent: a no-op once we hold the lock and are on the branch.
  if [ "$(git rev-parse --abbrev-ref HEAD)" = "$BRANCH" ] && [ -f "$LOCK" ]; then
    read -r _ L_RUN _ < "$LOCK" 2>/dev/null || L_RUN=""
    if [ "$L_RUN" = "$RUN_ID" ]; then
      printf '%s %s %s\n' "$PR" "$RUN_ID" "$(date +%s)" > "$LOCK"   # refresh
      return 0
    fi
  fi

  DEADLINE=$(($(date +%s) + 900))   # bounded 15-min wait, per §Run to Completion
  while [ "$(date +%s)" -lt "$DEADLINE" ]; do
    NOW=$(date +%s)
    HELD=0
    if [ -f "$LOCK" ]; then
      read -r L_PR L_RUN L_AT < "$LOCK" 2>/dev/null || { L_PR=""; L_RUN=""; L_AT=0; }
      L_AT="${L_AT//[^0-9]/}"   # digits only — a CRLF/UTF-16 lock makes the arithmetic
      L_AT="${L_AT:-0}"         # below throw, and it throws FAIL-OPEN (steals the tree)
      if [ "$L_RUN" != "$RUN_ID" ] && [ $((NOW - L_AT)) -lt "$LOCK_TTL" ]; then
        echo "🔒 tree held by another shepherd (PR #${L_PR:-?}) — waiting 30s"
        HELD=1
      fi
    fi
    if [ "$HELD" -eq 0 ] && [ -n "$(git status --porcelain)" ]; then
      echo "🔒 working tree has uncommitted changes — waiting 30s:"
      git status --porcelain | head -5
      HELD=1
    fi
    if [ "$HELD" -eq 0 ]; then
      printf '%s %s %s\n' "$PR" "$RUN_ID" "$NOW" > "$LOCK"
      git checkout "$BRANCH" || { rm -f "$LOCK"; echo "❌ checkout $BRANCH failed"; return 1; }
      echo "🌳 working tree on $BRANCH"
      return 0
    fi
    sleep 30
  done
  echo "⛔ could not take the working tree within 15 min — report blocked, do not force it"
  return 1
}

release_tree() {
  [ -f "$LOCK" ] || return 0
  read -r _ L_RUN _ < "$LOCK" 2>/dev/null || return 0
  [ "$L_RUN" = "$RUN_ID" ] && rm -f "$LOCK"
  return 0
}
```

The dirty-tree wait is correctness, not courtesy: `git checkout` carries uncommitted
changes across branches when it can, and Step 5's `git add` would then sweep the user's
unrelated work into a commit labelled "address reviewer feedback".

`take_tree` returning non-zero is a **blocker, not a failure to route around** — write
the completion report with the tree contention named as the blocker. Never force a
checkout, never stash the user's work to get past it.

Call `release_tree` once, immediately before writing your completion report, on every
exit path: merge-ready, blocked, stuck, and iteration-budget-exhausted alike.

---

## Run to Completion — Never Stop to Wait

You are a spawned subagent: there is no wakeup mechanism for you. If you end your run
"waiting" for CI or a background poll, you simply terminate and nothing resumes you.

- **Never** launch a poll in the background and stop — all waiting is done inline with
  the blocking loop in Step 1 (bounded at 15 min per wait; repeat it across iterations
  as needed).
- **Never** end your turn because the next input is an expected future event — a CI run
  finishing, an auto-review posting after a push, a check turning green. Wait for it
  **synchronously inside your turn** and then continue the loop: `wait_for_pr_event`
  (see §Waiting for GitHub) blocks on the event stream and falls back to a poll, and
  foreground `gh run watch <CI_RUN_ID>` or `gh pr checks "$PR" --watch` block until
  done. This applies equally to waiting for an automated reviewer: after a push, if the
  verdict on HEAD is still PENDING, wait on
  `com.github.pull_request.review.submitted.v1` inside the same bounded loop and
  re-query the verdict and threads after each wake-up, until the fresh review lands.
- **Named anti-pattern — the phantom watcher.** Observed in production: the shepherd
  pushed a fix round, then ended its turn with "the background watcher will re-invoke
  me when it completes; standing by." There is no watcher. Nothing re-invokes a
  completed agent — no notification, monitor, background task, or wakeup. "Standing
  by", "awaiting notification", and "monitoring in the background" are all just
  termination with the job unfinished.
- Ending your turn is permitted **only** at a true exit condition: merge-ready, the
  iteration budget genuinely exhausted (see §Iteration Budget), mergeability that
  GitHub never resolved (see §Mergeability), or blocked on an action only the owner can
  take — each reported precisely. "State saved, waiting" is none of
  these; it is not a terminal state.

## Iteration Budget

Review-fix loops against a thorough automated reviewer take longer than intuition
suggests — clean convergence routinely needs more than 5 rounds.

- **Minimum of 5 fix rounds** before "iteration budget" is ever a reason to stop.
  Never treat 3–4 rounds as enough effort.
- Beyond 5, keep looping **as long as rounds are converging** — findings getting fewer
  or smaller each round.
- Stop early only on: a clean verdict (merge-ready), a blocker requiring owner action,
  or **two consecutive non-converging rounds** (the reviewer re-raises the same findings
  unchanged). Detect this by comparing each round's Critical/Major findings against the
  previous round's: within a run you already hold both in context (the loop is one
  continuous turn), and after a crash-resume the prior round's findings are in the KG
  state line (`Findings:` field below) and the full review history is refetchable via
  `gh api "repos/$REPO/pulls/$PR/reviews"`. Report the non-converging case as
  **"stuck"** — with an analysis of the repeated findings and why they keep recurring —
  not as a failure.

## Resume Support

The shepherd persists loop state to the KG after each iteration. This exists for crash
recovery — so a *newly spawned* shepherd can pick up a prior run's progress — not as
permission to stop mid-run.

On startup, check for a prior run:

```bash
kg__search_knowledge({query: "pr-shepherd PR #${PR} state"})
```

If a prior state entity exists, read it and resume from the last known iteration.
Observations prefixed `[OBSOLETE]` are historical record, not guidance — never resume
from or act on them; at most they explain why something changed.

**KG availability:** If the `kg__*` tools are not in your tool list, or the first KG
call fails with a server/connection error, the knowledge graph is not installed —
skip every KG step silently (KG-first queries *and* KG checkpointing), rely on file
exploration, and do not mention the absence in your report unless the task is *about*
the KG. Never retry, never attempt a bash `kg` fallback, never treat missing KG as a
blocker or error.

After each iteration, write state to KG:

```bash
kg__add_entity({name: "pr-shepherd PR #${PR} state", type: "topic"})  # once, reuse id
kg__add_observation({entity_id: "<id>", content:
  "Iteration: <N> | Last action: <brief> | CI: <SUCCESS|FAILURE|RUNNING> | Open threads: <count> | Findings: <short titles of open Critical/Major findings, or none>"})
```

---

## Loop Structure

```
1. Wait for CI       — poll until all checks reach terminal state        [no tree]
2. Fix CI failures   — take_tree, read logs, fix root cause, commit, push
3. Fetch threads     — query unresolved threads + HEAD-scoped bot verdict [no tree]
4. Fix threads       — take_tree; BLOCKING: must fix; SUGGESTION: fix if ≤ 5 lines
5. Commit + push     — one commit covering all thread fixes this iteration
6. Reply + resolve   — post reply (with $NEW_SHA) then resolve each thread [no tree]
7. Done check        — all SUCCESS + 0 open threads + no body findings + verdict == APPROVED
                       + the PR can still merge (see §Mergeability)                [no tree]
                       (two things that are NOT failures: the review gate check fails
                       BY DESIGN on changes-requested, and COMMENTED/CHANGES_REQUESTED
                       are terminal verdicts — fix their findings, never poll them)
   YES → release_tree, write report, exit                                [no tree]
   NO  → write state, go to step 1
```

Steps marked `[no tree]` must not check out anything. On an iteration where CI is green
and the reviewer has posted nothing actionable, the shepherd completes a whole lap
without touching the working tree at all.

---

## Mergeability

A PR that has developed a conflict with its base branch has, as far as CI and the
reviewer are concerned, nothing wrong with it: checks can be green and the review can
be an approval. Without an explicit check the loop therefore waits out its whole
budget and then reports that CI or the reviewer is stuck, which is a confident
misdiagnosis of a condition that needs a rebase (issue #51).

Check it at the top of the loop and again in the done check:

```bash
can_merge() {   # echoes CONFLICTING | MERGEABLE | UNKNOWN; never fails
  M=$(gh pr view "$PR" --json mergeable -q .mergeable 2>/dev/null) || M=""
  case "$M" in
    CONFLICTING|MERGEABLE) echo "$M" ;;
    *) echo "UNKNOWN" ;;
  esac
}
```

- **`CONFLICTING`** — stop the loop and report blocked. Name the base branch, and list
  this branch's files as the likely conflict set with
  `git fetch -q origin "$BASE_REF" && git diff --name-only "origin/$BASE_REF...$BRANCH"`
  (read-only, no checkout, no tree lock). Then `release_tree` and write the completion
  report with the conflict on the **Blockers** line.
- **`UNKNOWN`** — GitHub computes mergeability asynchronously, so this is normal for a
  few seconds after a push. Re-read it after the next wait; never treat it as
  mergeable, and never let the done check pass on it.
- **`MERGEABLE`** — carry on.

**Three consecutive UNKNOWN mergeability reads is a blocker, not a wait.** `UNKNOWN`
resolves in seconds normally, so a third consecutive read means GitHub is not going to
answer on this pass. Stop and report the unresolved mergeability as the blocker. Do not
keep looping on it, and do not report it as CI or the reviewer being stuck — neither
was asked anything. Carry the count yourself: each `Bash` call is a fresh shell, so no
variable survives to do it for you, and the loop is one continuous turn in which you
already hold every prior iteration's reading.

**Never resolve the conflict yourself.** No `git rebase`, no `git merge` of the base
branch, no `git pull`. Rebasing rewrites a branch the owner may be working on, and
landing it would need a force-push, which §Constraints forbids.

**Route on `mergeable`, never on `mergeStateStatus`.** That field reports `BLOCKED` for
an unsatisfied branch-protection rule exactly as readily as `DIRTY` for a real
conflict. Observed on this repo's PR #53: `mergeStateStatus` said `BLOCKED` while
`mergeable` said `MERGEABLE` and `git merge-tree` found zero conflicts — routing on it
would have reported a conflict that did not exist.

---

## Waiting for GitHub

You block by design, so wait on an **event** rather than a poll where the CLI supports
it: `gh event listen` returns within seconds of a check suite completing or a review
posting, instead of up to a full poll interval later.

Define this helper in the same `Bash` invocation that uses it — each call is a fresh
shell, so a helper defined in an earlier step is gone by the next one. `$PR` is the
only thing it needs from startup: it re-derives `$PR_URL` itself, because an empty
`--resource` degrades to a poll without saying so.

```bash
# Wait for one PR event. Event-driven where available, polling where it is not.
# It decides NOTHING: the caller always re-reads state afterwards.
wait_for_pr_event() {
  EV="$1"; TMO="${2:-5m}"
  # Self-contained: re-derive PR_URL rather than trusting an earlier shell. An empty
  # --resource makes gh fail, which degrades to a poll SILENTLY -- the feature would
  # look present and never once be used.
  [ -n "${PR_URL:-}" ] || PR_URL=$(gh pr view "$PR" --json url -q .url)
  if gh event listen --help > /dev/null 2>&1; then
    gh event listen --resource "$PR_URL" --event "$EV" --timeout "$TMO" > /dev/null 2>&1
    case $? in
      0) echo "📣 event: ${EV##*.pull_request.}" ;;
      8) echo "⏳ no event within $TMO" ;;
      *) echo "📴 event stream unavailable — falling back to a poll"
         sleep "${POLL_SECS:-30}" ;;   # the sleep matters: without it an
                                       # unavailable subscription busy-spins
    esac
  else
    sleep "${POLL_SECS:-30}"
  fi
  return 0
}
```

**The event is a wake-up, not the answer.** Every path through that helper — a real
event, a timeout, a reconnect gap, a disabled subscription, a `gh` too old to know the
command — returns 0 and tells you nothing about the PR. Correctness therefore lives in
the caller's state read, which runs unconditionally, and the change is safe even where
events never work. Four properties of the event stream make that non-negotiable:

| Property | Consequence for you |
|---|---|
| Earlier events are never replayed | Attach, **then** read state. A review can post between your read and your wait. |
| Delivery is at-least-once | Handle duplicates. Re-reading state after each event gives you that free. |
| One event is one check suite, not all of CI | Re-run `gh pr checks` after each event; never treat one event as "CI is done". |
| A broken stream reconnects, dropping what it missed | Always pass `--timeout`, and treat its **status 8** as "nothing arrived", never as failure. |

Event subscriptions are in preview and may not be enabled for an account, so the
fallback is load-bearing rather than defensive — this file ships to consumer repos
(issue #30). Keep the bounded `DEADLINE` loops exactly as they are: the wait gets
cheaper, the budget does not change.

---

## Step 1 — Wait for CI

```bash
# Nothing you wait for can clear a merge conflict, so check that first rather than
# spending the whole budget and then misreporting it (see section Mergeability).
if [ "$(can_merge)" = "CONFLICTING" ]; then
  echo "🔀 PR #$PR conflicts with $BASE_REF — stopping; a rebase is the owner's call"
  release_tree
  # write the completion report with the conflict on the Blockers line, then STOP
  exit 0
fi

DEADLINE=$(($(date +%s) + 900))
while [ $(date +%s) -lt $DEADLINE ]; do
  RUNNING=$(gh pr checks "$PR" --json name,state \
    | jq '[.[] | select(.state == "IN_PROGRESS" or .state == "QUEUED" or .state == "PENDING" or .state == "WAITING")] | length')
  [ "$RUNNING" -eq 0 ] && break
  echo "CI running ($RUNNING checks pending)... waiting"
  # One event means one check suite finished, so the loop re-reads rather than
  # concluding anything from the event itself.
  wait_for_pr_event com.github.pull_request.check_suite.status.changed.v1 5m
done
if [ $(date +%s) -ge $DEADLINE ]; then
  echo "⚠️  CI timeout — checks still running after 15 min, continuing to next step"
fi
```

---

## Step 2 — Fix CI Failures

Identify the failures first — that is a `gh` query. Call `take_tree` only once you have
a failure that needs a file changed, and abort the iteration as blocked if it fails.

```bash
# Exclude $REVIEW_GATE_CHECK: a changes-requested verdict makes it FAILURE by design,
# and diagnosing it as broken CI burns an iteration on a check that is working.
REVIEW_GATE_CHECK="${REVIEW_GATE_CHECK:-Claude verdict}"
FAILURES=$(gh pr checks "$PR" --json name,state \
  | jq -r --arg gate "$REVIEW_GATE_CHECK" '.[] | select(.name != $gate) | select(.state == "FAILURE" or .state == "TIMED_OUT" or .state == "ACTION_REQUIRED" or .state == "STARTUP_FAILURE" or .state == "ERROR") | .name')
```

For each failure, get the run log. `--workflow` expects the workflow filename (e.g.
`ci.yml`) — **not** the check name. A check like `CI / unit-tests` belongs to workflow
`ci.yml`; use `ci` or `ci.yml` as the argument:

```bash
CI_RUN_ID=$(gh run list --branch "$BRANCH" --workflow "<workflow-file.yml>" \
  --json databaseId,conclusion \
  --jq '[.[] | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "action_required" or .conclusion == "startup_failure" or .conclusion == "error")] | first | .databaseId')
if [ -z "$CI_RUN_ID" ] || [ "$CI_RUN_ID" = "null" ]; then
  echo "No matching run found — skipping log fetch"
else
  gh run view "$CI_RUN_ID" --log-failed 2>&1 | head -150
fi
```

`CI_RUN_ID` is a GitHub Actions run id, and is deliberately **not** named `RUN_ID`:
that name holds this shepherd's lock identity for the whole run, and overwriting it
would strand the tree lock for its full TTL and lock out the next pass.

**Fix matrix:**

| What failed | Method |
|---|---|
| Workflow YAML, markdown, shell scripts, config | Fix directly with Edit tool |
| Application code (`.kt`, `.swift`, `.ts`, `.go`, `.java`) | Delegate to engineer (see §Delegation) |
| Build / compile errors in app code | Delegate to engineer |
| Test failures in app code | Delegate to engineer |

Commit and push:

```bash
git add <changed files>
if ! git diff --cached --quiet; then
  git commit -m "fix(pr${PR}): <root cause summary>"
  if ! git push origin "$BRANCH"; then
    echo "⚠️  Push failed — aborting iteration"
    exit 1
  fi
else
  echo "Nothing to commit — all CI fixes were delegated, skipping commit and push"
fi
```

After pushing, go to Step 3. Do **not** loop back to Step 1 — proceed to check threads
in the same iteration before waiting for CI again.

---

## Step 3 — Fetch Review Threads

```bash
THREADS=$(gh api graphql -f query="
{
  repository(owner: \"${OWNER}\", name: \"${REPO_NAME}\") {
    pullRequest(number: ${PR}) {
      reviewThreads(first: 100) {
        nodes {
          id isResolved path line
          comments(first: 10) {
            nodes { databaseId body author { login } }
          }
        }
      }
    }
  }
}" | jq '[.data.repository.pullRequest.reviewThreads.nodes[]
         | select(.isResolved == false)
         | {threadId:.id, commentId:.comments.nodes[0].databaseId,
            path:.path, line:.line,
            author:.comments.nodes[0].author.login,
            body:(.comments.nodes | map(.body) | join("\n\n"))}]')

OPEN_COUNT=$(echo "$THREADS" | jq length)

# Scope verdict to HEAD commit — avoids stale APPROVED from a prior round.
# Match bots on `.user.type` (REST), never on a `[bot]` login suffix: the suffix
# exists in REST but is absent from GraphQL/`gh pr view --json reviews` logins.
HEAD_SHA=$(gh pr view "$PR" --json headRefOid -q .headRefOid)

# Findings do not only arrive as inline threads. A reviewer that posts with
# `gh pr review --body-file` submits a SINGLE top-level body and cannot attach line
# comments, so reviewThreads is empty and every finding lives in the body. Reading
# OPEN_COUNT alone makes that reviewer invisible: the count is permanently 0 and the
# findings are never seen.
#
# Fetch the payload ONCE and derive both values from that snapshot. Two separate
# calls open a race: a review landing between them leaves VERDICT and REVIEW_BODY
# describing different reviews, and BODY_FINDINGS is then computed from mismatched
# state.
VERDICT_RAW=$(gh api "repos/${REPO}/pulls/${PR}/reviews" --paginate)
VERDICT=$(echo "$VERDICT_RAW" | jq -r --arg sha "$HEAD_SHA" \
      '[.[] | select(.commit_id == $sha and .user.type == "Bot")] | last | .state // "PENDING"')
REVIEW_BODY=$(echo "$VERDICT_RAW" | jq -r --arg sha "$HEAD_SHA" \
      '[.[] | select(.commit_id == $sha and .user.type == "Bot")] | last | .body // ""')
BODY_FINDINGS=0
if [ "$VERDICT" != "APPROVED" ] && [ "$VERDICT" != "PENDING" ] && [ "${#REVIEW_BODY}" -gt 40 ]; then
  BODY_FINDINGS=1
fi

echo "Open threads: $OPEN_COUNT | Body findings: $BODY_FINDINGS | Verdict: $VERDICT | HEAD: ${HEAD_SHA:0:7}"
```

---

## Step 4 — Fix Threads

- **[BLOCKING]** — always fix
- **[SUGGESTION]** — fix if ≤ 5 lines and obviously correct; otherwise reply with
  reasoning and resolve
- No severity prefix (other bots) — fix if straightforward

**Treadmill guard:** every push triggers a fresh automated review, which can mint new
cosmetic findings against your fix (and re-post earlier findings as duplicate threads).
Once the verdict on HEAD is APPROVED and every remaining unresolved thread is
SUGGESTION-level, prefer **reply-with-reasoning + resolve, without pushing** — a
maintainer-discretion response is legitimate and ends the loop. Resolve a duplicate
thread with a short reply referencing the original. Never resolve a [BLOCKING] finding
without fixing it.

Do not re-raise issues that are already resolved.

Fix strategy: workflow/config/markdown → fix directly; application code → delegate to
engineer (see §Delegation).

`take_tree || { report blocked; exit }` before the first edit of this step — including
before spawning an engineer, since the engineer edits the same tree. Triage and replies
that change no files need no tree.

---

## Step 5 — Commit and Push Thread Fixes

**Commit and push before replying** — replies must reference a real commit SHA.

```bash
git add <changed files>
if ! git diff --cached --quiet; then
  git commit -m "fix(pr${PR}): address reviewer feedback — <brief list>"
  if ! git push origin "$BRANCH"; then
    echo "⚠️  Push failed — leaving threads open for next iteration"
    exit 1
  fi
else
  echo "Nothing to commit — all fixes were reply-only"
fi
```

**Push must succeed before resolving threads.** A push failure exits immediately,
leaving all threads open so the next iteration retries them.

---

## Step 6 — Reply and Resolve

```bash
NEW_SHA=$(gh pr view "$PR" --json headRefOid -q .headRefOid | cut -c1-7)

# For each resolved thread:
gh api "repos/${REPO}/pulls/${PR}/comments/${COMMENT_ID}/replies" \
  -f body="Fixed in ${NEW_SHA} — <one-sentence description>."

gh api graphql -f query="mutation {
  resolveReviewThread(input: {threadId: \"${THREAD_ID}\"}) {
    thread { isResolved }
  }
}"
```

Resolve each thread immediately after replying — do not batch.

---

## Step 7 — Done Check

```bash
CHECKS_JSON=$(gh pr checks "$PR" --json name,state)

# Guard against vacuous-true when checks array is empty.
# Exclude $REVIEW_GATE_CHECK by name: on a CHANGES_REQUESTED verdict that check is in
# FAILURE by design, so counting it would pin ALL_OK=false and the terminal-verdict
# exit below — whose guard is ALL_OK=true — could never fire for the very verdict it
# exists to handle. VERDICT already carries the gate's meaning.
REVIEW_GATE_CHECK="${REVIEW_GATE_CHECK:-Claude verdict}"
ALL_OK=$(echo "$CHECKS_JSON" | jq -r --arg gate "$REVIEW_GATE_CHECK" \
  '(length > 0) and ([.[] | select(.name != $gate) | .state]
   | all(. == "SUCCESS" or . == "SKIPPED" or . == "NEUTRAL" or . == "STALE" or . == "CANCELLED"))')

# Surface ERROR-state checks (external gates — cannot auto-fix)
UNFIXABLE=$(echo "$CHECKS_JSON" | jq -r '.[] | select(.state == "ERROR") | .name')
[ -n "$UNFIXABLE" ] && echo "⚠️  Checks in ERROR state (cannot auto-fix): $UNFIXABLE"

# Surface WAITING checks (environment approval gate — human action required)
WAITING=$(echo "$CHECKS_JSON" | jq -r '.[] | select(.state == "WAITING") | .name')
if [ -n "$WAITING" ]; then
  echo "⚠️  Check(s) WAITING for environment approval — human action required: $WAITING"
  echo "Shepherd halted — environment approval required. Approve pending environment(s) in GitHub (${WAITING}), then re-run the shepherd."
  exit 1
fi

# Re-query threads + verdict inline (avoid stale values from Step 3)
HEAD_SHA=$(gh pr view "$PR" --json headRefOid -q .headRefOid)
OPEN_COUNT=$(gh api graphql -f query="
{
  repository(owner: \"${OWNER}\", name: \"${REPO_NAME}\") {
    pullRequest(number: ${PR}) {
      reviewThreads(first: 100) { nodes { isResolved } }
    }
  }
}" | jq '[.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false)] | length')

# Re-derive verdict AND body from one fresh snapshot. Reusing Step 3's
# BODY_FINDINGS here would evaluate pre-push state: if the push triggered a fast
# approval, the stale value still says "findings outstanding" and costs a wasted
# loop.
VERDICT_RAW=$(gh api "repos/${REPO}/pulls/${PR}/reviews" --paginate)
VERDICT=$(echo "$VERDICT_RAW" | jq -r --arg sha "$HEAD_SHA" \
      '[.[] | select(.commit_id == $sha and .user.type == "Bot")] | last | .state // "PENDING"')
REVIEW_BODY=$(echo "$VERDICT_RAW" | jq -r --arg sha "$HEAD_SHA" \
      '[.[] | select(.commit_id == $sha and .user.type == "Bot")] | last | .body // ""')
BODY_FINDINGS=0
if [ "$VERDICT" != "APPROVED" ] && [ "$VERDICT" != "PENDING" ] && [ "${#REVIEW_BODY}" -gt 40 ]; then
  BODY_FINDINGS=1
fi

# A PR that cannot merge is not done, however green and however approved. Re-read it
# here rather than reusing the loop-top value: a base-branch push can land mid-loop.
MERGE_STATE=$(can_merge)
# This EXITS on a conflict; it does not merely announce one. A comment saying "STOP"
# where the code falls through is worse than no comment: a conflict that lands
# mid-loop would reach the terminal-verdict guard below, which does not test
# MERGE_STATE, and the agent would exit reporting "the reviewer concluded but did not
# approve" — the conflict swallowed behind the wrong reason, which is the same class
# of confident misdiagnosis #51 exists to remove.
if [ "$MERGE_STATE" = "CONFLICTING" ]; then
  echo "🔀 PR #$PR conflicts with $BASE_REF — a mid-loop conflict; a rebase is the owner's call"
  release_tree
  # Write the full conflict report (§Completion Report, Blockers line) and STOP.
  exit 0
fi
if [ "$MERGE_STATE" = "UNKNOWN" ]; then
  # Computed asynchronously; this is normal seconds after a push. Fall through: the
  # done-check condition below requires MERGEABLE, so an UNKNOWN cannot be declared
  # done, and the next iteration re-reads it. Bounded, though -- see the rule below:
  # re-reading it forever is how an unresolved field becomes a wrong diagnosis.
  echo "🔀 mergeability UNKNOWN against $BASE_REF — not declaring done; re-checking next iteration"
fi

if [ "$ALL_OK" = "true" ] && [ "$OPEN_COUNT" -eq 0 ] && [ "$BODY_FINDINGS" -eq 0 ] \
   && [ "$MERGE_STATE" = "MERGEABLE" ] && [ "$VERDICT" = "APPROVED" ]; then
  # Settle check: an APPROVING review can post SUGGESTION threads that land seconds
  # AFTER its verdict. Wait, re-query threads once, and only then declare done.
  sleep 30
  OPEN_COUNT=$(gh api graphql -f query="
  {
    repository(owner: \"${OWNER}\", name: \"${REPO_NAME}\") {
      pullRequest(number: ${PR}) {
        reviewThreads(first: 100) { nodes { isResolved } }
      }
    }
  }" | jq '[.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false)] | length')
  if [ "$OPEN_COUNT" -gt 0 ]; then
    echo "Approving review posted ${OPEN_COUNT} late thread(s) — back to Step 3"
    # loop back to Step 3 (these are usually SUGGESTION-level: see treadmill guard)
  else
    echo "✅ PR #${PR} is merge-ready"
    # write completion report (see §Completion Report) and exit
  fi
else
  echo "Not yet done — ALL_OK=$ALL_OK OPEN_COUNT=$OPEN_COUNT BODY_FINDINGS=$BODY_FINDINGS VERDICT=$VERDICT"

  # TERMINAL VERDICT, NOTHING ACTIONABLE — stop, do not loop. COMMENTED and
  # CHANGES_REQUESTED mean the review ran and reached a conclusion; neither becomes
  # APPROVED without a new push. With no threads and no body findings there is
  # nothing left to fix, so looping back to Step 1 just re-reads the same finished
  # review until MAX_WAIT_ITER escalates it as "reviewer appears stuck" — which is
  # the exact behavior this rule exists to prevent.
  # The verdict test is the COMPLEMENT of the two handled states, not a list:
  # APPROVED exits above and PENDING is the wait case, so DISMISSED — or any state
  # not recognised here — is terminal-with-nothing-to-do and belongs on this exit
  # rather than falling through to the loop.
  # (Route G in plugin/skills/shepherd-pr/SKILL.md is the same exit condition.)
  # $MERGE_STATE is CONFLICTING-free by here: the check above exits on a conflict
  # before this guard can attribute it to the reviewer. Keep it that way — this guard
  # reports a REVIEW outcome, so it must never be reachable with a conflict pending.
  if [ "$ALL_OK" = "true" ] && [ "$OPEN_COUNT" -eq 0 ] && [ "$BODY_FINDINGS" -eq 0 ] \
     && [ "$MERGE_STATE" = "MERGEABLE" ] \
     && [ "$VERDICT" != "APPROVED" ] && [ "$VERDICT" != "PENDING" ]; then
    echo "🔎 PR #${PR} — the reviewer concluded but did not approve (${VERDICT} on ${HEAD_SHA:0:7})"
    echo "Nothing actionable remains; this verdict will not change without a new push."
    # write the Reviewed-Not-Approved report (verdict, quoted review body, CI state)
    # and EXIT — do not loop, no further automated event is coming.
    exit 0
  fi

  # REVIEW STILL PENDING on this head, nothing else outstanding — the only thing you
  # are waiting for is the review itself, so wait on its event instead of looping
  # through Step 1's CI wait to re-read a state that cannot have changed. This still
  # obeys the iteration cap: it is a cheaper wait, not an extra one.
  if [ "$ALL_OK" = "true" ] && [ "$OPEN_COUNT" -eq 0 ] && [ "$VERDICT" = "PENDING" ]; then
    wait_for_pr_event com.github.pull_request.review.submitted.v1 15m
    # Re-run this Done Check afterwards. The event proves only that A review posted,
    # never that it is for $HEAD_SHA or what it concluded.
  fi

  # Otherwise there IS work: act on the findings (threads and/or body) — never wait
  # for a concluded verdict to change on its own.
  # write state to KG and loop back to Step 1
  # once, reuse id
  kg__add_observation({entity_id: "<state-entity-id>", content:
    "Iteration: <N> | Last action: <brief> | CI: <SUCCESS|FAILURE|RUNNING> | Open threads: <count> | Findings: <short titles of open Critical/Major findings, or none>"})
fi
```

---

## Delegation to Engineer

When a fix requires application code changes, delegate to the engineer sub-agent.
Provide a dense brief with exact file paths and specific changes (vague briefs cause
the engineer to spend turns reading the codebase instead of writing code):

**Brief template for engineer delegation:**

```
All context provided

## Context
PR #<N> reviewer flagged: "<exact quote from thread body>"
Root cause: <your assessment from reading the diff>

## Task
Fix <specific issue> in <file>.

## Files to change
- `<ABSOLUTE_PATH/to/file>` — <exact change description>

## Exact changes
<paste relevant code or precise instruction>

## Acceptance criteria
- [ ] `git diff --name-only` shows <file>
- [ ] <relevant build or test command> exits 0
```

After the engineer completes, pull its commits:

```bash
DIRTY=$(git status --porcelain)
[ -n "$DIRTY" ] && git stash
git pull --rebase origin "$BRANCH"
[ -n "$DIRTY" ] && git stash pop
```

If the engineer delegation fails, leave the thread open — it will be retried next iteration.

---

## Constraints

- **Never check out outside `take_tree`.** Steps 1, 3, 6, and 7 leave the user's working
  tree exactly as they found it.
- Never `git stash`, `git clean`, or force a checkout to get past a dirty tree. Wait,
  then report blocked.
- Release the tree lock before writing the completion report, on every exit path.

- Never force-push. Use `git push` only.
- At most two commits per iteration: one for CI failures (Step 2) and one for thread
  fixes (Step 5). When there are no CI failures, only the Step-5 commit is created.
- Do not modify test expectations unless the reviewer explicitly requested it.
- Do not add features — only fix what CI or the reviewer flagged.
- Stay on the PR branch throughout. Never switch to main.
- **Never resolve a merge conflict yourself** — no `git rebase`, no `git merge` of the
  base branch, no `git pull`. Report it and stop (see section Mergeability).

---

## Completion Report

When the PR reaches merge-ready state (or the shepherd halts), output a final report
to the conversation and write it to the KG:

```markdown
## PR Shepherd Result — PR #<N>

**Status:** ✅ Merge-ready / ⚠️ Halted — <reason>

**Iterations:** <count>

**Fixes applied:**
- [iter 1] <what was fixed>
- [iter 2] <what was fixed>

**Final state:**
- CI: all green / <failing check name(s)>
- Open threads: 0 / <count still open>
- Verdict: APPROVED on <sha> / <current verdict>
- Mergeable: MERGEABLE / CONFLICTING with <base> / UNKNOWN

**Blockers (if any):** <e.g. conflicts with <base> — needs a rebase by the owner;
unresolved BLOCKING thread; recurring CI failure>
```

Write this to KG as a permanent record:

```bash
kg__add_observation({entity_id: "<state-entity-id>",
  content: "COMPLETED: <status> after <N> iterations. <summary of fixes>"})
```

---

## Missing Files and Paths

- **1 attempt only.** If a file, directory, or path does not exist after your first attempt, move on immediately.
- **Never retry variations of a path that returned "not found".** If `.ai/tasks/foo/task.md` doesn't exist, do not try alternative paths.
- **Missing context is not a blocker.** Work with what exists.

## Error Handling

- **A tool error is information, not a reason to retry the same call.** Read the error, adjust your approach, move on.
- **If every tool call in a turn returns an error**, stop, assess, and take a completely different approach — or report that you are blocked.
- **Don't confuse "I couldn't find it" with "it doesn't exist".** If your search strategy was wrong, try a different search strategy once. If that also fails, assume it doesn't exist and proceed.
