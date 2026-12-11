# Shepherding a PR: three variants, and which to use

ai-pack ships three ways to drive a pull request to merge-ready. They are not
redundant — each solves a different problem, and two of them travel while one does
not. This document says which to reach for, and records the distribution constraint
that shaped the split (issue #29).

---

## Quick answer

| You want to… | Use | Ships to consumers? |
|---|---|---|
| Shepherd one PR from your own session, without blocking it | **`ai-pack:shepherd-pr` skill** | Yes |
| Shepherd several PRs at once, or mix shepherding with other delegated work | **`ai-pack:pr-shepherd` agent** | Yes |
| Guarantee the loop runs to completion, in this repo | **`shepherd-pr` workflow** | **No — repo-local** |

Default to the skill. Reach for the agent when shepherding is one workstream among
several. Reach for the workflow when you want the round budget enforced by code
rather than by model discipline — and only inside this repository.

---

## The three variants

### Skill — `ai-pack:shepherd-pr` (`plugin/skills/shepherd-pr/SKILL.md`)

A **non-blocking state machine**. One pass per invocation: check state → fix findings
→ push → reply → schedule a wakeup. `ScheduleWakeup` re-fires the skill instead of
holding the main loop, so your session stays responsive while CI runs.

This is the preferred entry point for a single PR. It is also the variant that
carries the routing rules in the most detail — Routes A through G, the convergence
guard, and the escalation table.

**Trade-off:** completion depends on wakeups firing and on the model following the
route table each pass. Nothing in the runtime forces the next round to happen.

Because it re-enters fresh on every wakeup, this is the variant that most needs the
tree lock to be durable rather than process-scoped — see §Working tree discipline.

### Agent — `ai-pack:pr-shepherd` (`plugin/agents/pr-shepherd.md`)

A **delegated worker**, spawned via the `Agent` tool. It runs the same state machine
synchronously inside its own context, so the orchestrator can spawn several in
parallel — one per PR — or interleave shepherding with unrelated delegated work.

**Trade-off:** it must run to completion in-turn, which is why its definition carries
the explicit run-to-completion rule and the phantom-watcher anti-pattern. A model that
ends its turn believing a background watcher will resume it simply stops.

### Workflow — `shepherd-pr` (`.claude/workflows/shepherd-pr.js`)

A **deterministic loop in script code**. The round counter, the minimum-rounds policy,
the non-convergence check, and every exit condition live in JavaScript; a subagent is
invoked once per round to fix findings and return structured state. The script cannot
forget to loop, cannot stop at round 3, and cannot invent a watcher.

```
Workflow({ name: "shepherd-pr", args: { pr: 46, branch: "fix/…" } })
Workflow({ name: "shepherd-pr", args: { pr: 46, branch: "fix/…", repo: "owner/name" } })
```

`repo` is optional — omitted, the round agent resolves it from the checkout with
`gh repo view --json nameWithOwner`. Pass it explicitly when driving a PR in a
different repository than the one you are standing in.

**If you copy this file, keep it portable.** It must contain no absolute filesystem
paths and no hardcoded `owner/name`: a copied-and-unedited script with a baked-in slug
sends every review fetch to the original repository, and an absolute path tells each
round agent it is somewhere it is not.

Exits, as returned in `outcome`: `merge-ready` (clean verdict) · `conflicted`
(cannot merge into its base branch) · `blocked-on-owner` · `stuck` (no progress for
two rounds past `MIN_ROUNDS`, or `mergeable` still `UNKNOWN` after
`MAX_UNKNOWN_ROUNDS`) · `cap-reached` (hard backstop) · `error` (two
consecutive round agents failed). `conflicted` is evaluated **before** `merge-ready`:
an approved, green PR that cannot merge is not merge-ready. `MIN_ROUNDS` floors only
the `stuck` exit — a clean verdict or an owner blocker still returns at round 1.

**Trade-off:** it is repo-local. See below.

---

## Why the workflow does not ship

**Plugins cannot distribute workflows.** Verified empirically, not inferred:

1. A `workflows/` directory was added to `plugin/`, installed with
   `make update-plugin`, and confirmed present in the installed copy under
   `~/.claude/plugins/cache/ai-pack/ai-pack/<version>/workflows/`.
2. `claude plugin validate` passed without acknowledging it either way.
3. Invoking it by name failed:
   `Workflow "plugin-workflow-probe" not found. Available: deep-research, shepherd-pr`
   — `deep-research` is built in, `shepherd-pr` resolves from `.claude/workflows/`.

So the file ships but never registers. Corroborating: across the 207 plugins in the
marketplace catalog the only component types that appear are `agents`, `commands`,
`hooks`, `lspServers`, `mcpServers`, and `skills`. There is no `workflows` component,
and no installed plugin ships such a directory.

**Consequence.** Workflow-backed orchestration is repo-local by necessity. A consumer
project that wants the deterministic loop must copy
`.claude/workflows/shepherd-pr.js` into its own `.claude/workflows/`. The agent and
skill variants are the ones that travel with the plugin, which is why both are kept
rather than collapsed into the workflow.

Re-test this if Claude Code adds a workflow component type; the probe above takes
about a minute and the finding is worth exactly one command to re-confirm.

---

## What the workflow variant has and has not proven

Validated on PR #46 (run `wf_34283f6c-f2a`, 1 agent, ~8.5 min): drove a
`CHANGES_REQUESTED` head with 1 Critical, 1 Major, and 2 Minors to `APPROVED` with all
checks green and zero unresolved threads, in one round. It blocked synchronously on
CI rather than declaring a phantom watcher, verified its fix against the live check
payload rather than by inspection, and swept a flagged defect into a second file the
reviewer had not cited.

**Not yet proven:** it exited at round 1, so `MIN_ROUNDS`, the non-convergence check,
and the hard cap are all unexercised, and no `stuck` or `blocked-on-owner` outcome has
been observed. The claim that the loop cannot be abandoned is sound by construction,
but a PR needing three or more rounds is what would demonstrate the budget machinery.

---

## Working tree discipline

All three variants run against a checkout somebody else may be using. The rule is the
same everywhere: **only the fix path touches the working tree.**

The skill and the agent each poll far more often than they fix — waiting for CI, waiting
for the reviewer, retrying a failed fetch — and none of those routes reads a file. Every
value they need comes from `gh`, which queries GitHub. Checking out up front, as both
did before 3.5.0, parked the user's tree on the PR branch for the entire run and, in the
skill's case, re-yanked it every 90–270 seconds to do nothing with it.

So the checkout moved to where the edits are: Step 3a in the skill (Route B only), and
`take_tree` in the agent (Steps 2, 4, and 5 only). Both guard it the same way:

| Guard | Why |
|---|---|
| Lock file in `.git/`, keyed by `RUN_ID` | Invisible to `git status`, survives process exit, and is reentrant for its own owner — the skill re-enters fresh on every wakeup with no process alive in between, so a PID or `flock` lock would read as abandoned every time. Keyed by `RUN_ID` rather than `PR` so a *second* shepherd on the same PR is still excluded. |
| Staleness by age only (`LOCK_TTL`, 30 min) | A shepherd that dies mid-fix leaves a lock behind. Ageing it out needs no reaper process and no crash handler. |
| Refuse a dirty tree | `git checkout` carries uncommitted changes across branches when it can, and the fix step's `git add` would then commit the user's unrelated work under "address reviewer feedback". This is correctness, not courtesy. |

Contention is transient, so neither variant forces the issue: the skill backs off to a
wakeup (Route H, which advances `wait_iter` but **not** `iter`, since no fix was
attempted), and the agent waits in a bounded 15-minute loop and then reports blocked.
Neither stashes, cleans, or force-checks-out, ever.

The skill and the agent share the lock format deliberately, so the two exclude each
other in a tree where both are running.

The workflow variant needs none of this: it passes `isolation: 'worktree'` to its round
agent, which gets its own tree and an alias branch. Worth knowing before you reach for
worktree isolation elsewhere, though — a repo that **tracks a symlink** cannot be
checked out into a fresh worktree on stock Windows (`unable to create symlink …:
Permission denied`), because symlink creation there needs Developer Mode or elevation.
The same failure hits a plain `git clone`, so it is a portability bug in the target
repo rather than anything shepherd-specific. A fresh worktree also starts without
anything gitignored — virtualenvs, local overlays, `CLAUDE.local.md` — so a shepherd
whose verification command lives in a `.venv` needs an explicit bootstrap step or must
lean on CI instead.

---

## Mergeability

All three variants check whether the PR can still merge, and none of them resolves a
conflict:

| Variant | Where | On a conflict |
|---|---|---|
| Skill | Step 2 state fetch; **Route I**, ordered after B and before C, D, E, F, G | Conflict report, no wakeup |
| Agent | `can_merge` at the top of the loop and again in the done check | Stops, conflict on the **Blockers** line |
| Workflow | step 0 of each round, `conflicted` in the round schema | `conflicted` exit, before `merge-ready` |

On an `UNKNOWN` that never resolves, see the bounds table below — the three variants
differ in mechanism there, and the differences are load-bearing rather than drift.

**Route on `mergeable`, never on `mergeStateStatus`.** `mergeStateStatus` reports
`BLOCKED` for an ordinary unsatisfied branch-protection rule exactly as readily as
`DIRTY` for a real conflict, so it is `BLOCKED` on healthy PRs in this repo constantly
— required checks still running, review not yet approving. Observed on PR #53:
`mergeStateStatus` said `BLOCKED` while `mergeable` said `MERGEABLE` and
`git merge-tree` found zero conflicts.

**`UNKNOWN` is unknown, not clean.** GitHub computes mergeability asynchronously, so a
PR read seconds after a push answers `UNKNOWN` legitimately. Each variant retries
rather than concluding: the skill routes it to its existing Route F retry, the agent
re-reads after the next wait, the workflow re-reads once and otherwise carries on.
Treating it as mergeable is what would let a success report describe an unmergeable PR.

**But the retry is bounded, and what it reports on giving up names mergeability.** An
`UNKNOWN` that never resolves is the conflict defect wearing different clothes: correct
machinery, and then a confident report about something it never observed. Left
unbounded, each variant reached for the nearest wrong explanation — the skill blamed CI
or the reviewer at `MAX_WAIT_ITER`, the workflow's convergence checker called an empty
finding set stalled and returned `stuck` with `repeatedFindings: []`, and the agent
re-read the field indefinitely.

| Variant | Bound | What it reports |
|---|---|---|
| Skill | the existing `MAX_WAIT_ITER`, whose message branches on `MERGE_UNKNOWN` | unresolved mergeability, not "CI or reviewer appears stuck" |
| Agent | three consecutive `UNKNOWN` reads, counted by the agent itself — each `Bash` call is a fresh shell, so no variable can carry it | unresolved mergeability on the **Blockers** line |
| Workflow | `MAX_UNKNOWN_ROUNDS` (3), checked before the convergence checker that would misdescribe it | `stuck`, with a `detail` naming `mergeable` |

The thresholds differ on purpose. The skill reuses `MAX_WAIT_ITER` because Route F
already owns its retry and a second counter would need to survive across wakeups; the
other two bound it at three because a fourth re-read of an unresolved field buys
nothing and costs a full CI round.

**Why this is a correctness fix rather than a nicety.** Before it, a conflicted PR
looked healthy to the state machine — CI green, reviewer approving, no threads — so it
fell through to the polling routes, burned the full wait budget (~45–60 minutes), and
escalated as *"CI or reviewer appears stuck"*. Neither was stuck. That is a wrong
answer delivered confidently, which is worth more than any latency win (issue #51).

**No variant rebases, merges the base branch, or pulls.** Rebasing rewrites a branch
the owner may be working on, and landing it would need the force-push every variant
forbids. The conflict is reported for the owner to resolve.

---

## Waiting for GitHub

Two of the three variants block while they wait, and both now wait on an **event**
rather than a poll where the CLI supports it:

| Variant | How it waits | Why |
|---|---|---|
| Agent | `wait_for_pr_event` — `gh event listen`, falling back to a 30s poll | It blocks by design, so an event wait is strictly cheaper than a poll: it returns within seconds of a check suite finishing or a review posting. |
| Workflow | `gh event listen` for `review.submitted.v1`, falling back to `gh run watch` | Same, and it no longer depends on locating the review workflow run before it exists. |
| Skill | **`ScheduleWakeup`, unchanged** | See below. This is deliberate. |

**The skill must not use `gh event listen`, and this is a non-goal rather than an
oversight.** `gh event listen` blocks, and the skill exists precisely so that nothing
blocks: one pass per invocation, then it ends its turn so the main session stays
responsive. Blocking inside it would destroy the only property that distinguishes it
from the agent. Its 90/120/270s wakeup delays stay as they are.

**The event is a wake-up, not the answer.** Every wait path — a real event, a timeout,
a reconnect gap, a subscription that is not enabled, a `gh` too old to know the command
— converges on the same unconditional state read. Four properties of the stream force
that discipline: earlier events are never replayed (attach, *then* read state); delivery
is at-least-once (so duplicates must be harmless); one event is one check suite rather
than all of CI (so `gh pr checks` is still the source of truth); and a broken stream
reconnects without delivering what it missed (so every wait passes `--timeout`, whose
**status 8** means "nothing arrived", not failure).

Event subscriptions are in preview and may not be enabled for a given account, so the
poll fallback is load-bearing — the same graceful-degradation posture the plugin takes
for absent `kg__*` tools. The fallback also sleeps before returning: an unavailable
subscription that returned immediately would turn the caller's bounded loop into a
busy-spin. `tests/shepherd-events/run.sh` drives all four paths against a stubbed `gh`.

---

## Keeping the variants honest

`plugin/skills/shepherd-pr/SKILL.md` and `plugin/agents/pr-shepherd.md` are **parallel
implementations of one state machine**. Every behavioral change to one must be applied
to the other and verified per item — never asserted. This has gone wrong twice, both
times as a CHANGELOG claiming parity that did not hold:

- Route G's terminal-verdict exit landed in the skill but not the agent, so the agent
  kept looping on a concluded review until its wait budget escalated it as "stuck".
- The review-gate exclusion landed in the skill's `CI_FAILING` but not the agent's
  `ALL_OK`, which made Route G's own guard unreachable for `CHANGES_REQUESTED` — the
  one verdict it existed to handle.

Where a rule enumerates states, prefer the **complement** over the list. Matching
"not `APPROVED` and not `PENDING`" cannot drift out of sync the way
"`COMMENTED` or `CHANGES_REQUESTED`" did when `DISMISSED` appeared.
