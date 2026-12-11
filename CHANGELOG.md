# Changelog

All notable changes to ai-pack are documented in this file. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/).

The plugin manifest (`plugin/.claude-plugin/plugin.json`) is the single source of
truth for the current version. The `VERSION` file is a one-line mirror of it, and
CI (`release-consistency`) fails if they disagree or if this file lacks an entry
for the manifest version.

## [3.7.0] — 2026-12-10

### Fixed

- **A flaky timing assertion in the event-wait harness.** `date +%s` truncates, so a
  non-sleeping path that straddled a second boundary read as 1s elapsed and failed
  "did not sleep" against `POLL_SECS=1` — reproduced once in eight local runs. The
  poll is now 3s with a threshold of 2, which leaves no ambiguous value.
- **The review gate's findings backstop read a quoted citation as a live one.** An
  approving review that declares a severity section `_None._` and then recaps a fixed
  issue has to quote that issue's `file:line`, and no formatting rule can tell a
  quoted citation from a raised one — it is the same citation. Observed on PR #55's
  own run 48697508829, which red-gated the PR at 14 of 15 checks green. A severity
  section now opens with `_None._` when it has no findings, in both the CI prompt and
  `plugin/agents/reviewer.md`, and the gate stops reading a section that declares
  itself empty.
- **An unresolved `mergeable` made every variant reach for the wrong explanation.**
  `UNKNOWN` was retried without bound, and what each variant said on giving up named
  something it had never observed: the skill blamed CI or the reviewer at
  `MAX_WAIT_ITER`, the workflow's convergence checker counted an empty finding set as
  stalled and returned `stuck` with `repeatedFindings: []`, and the agent re-read the
  field indefinitely. The retry is now bounded in all three, and each reports the
  unresolved mergeability itself. Same defect shape as the conflict route below —
  correct machinery, confident wrong report.
- **A mid-loop conflict was swallowed behind the wrong reason in the agent.** The done
  check announced a conflict in a comment that said "STOP" over code that fell
  through, so a conflict arriving between the loop-top check and the done check
  reached the terminal-verdict guard — which did not test mergeability — and the agent
  exited reporting "the reviewer concluded but did not approve". It now exits on
  `CONFLICTING`, and that guard tests mergeability too.
- **A conflict on the final wait pass no longer escalates as "stuck" in the skill.**
  `MAX_WAIT_ITER` was evaluated before Route I, so a conflict developing on that pass
  reported the very misdiagnosis Route I exists to remove. The wait escalation now
  yields to a conflict.
- **A conflicted PR was misreported as "CI or reviewer appears stuck."** No variant
  checked whether the PR could still merge, so a PR that developed a conflict with its
  base branch looked healthy to the state machine — CI green, reviewer approving, no
  open threads. It fell through to the polling routes, burned the full wait budget
  (~45–60 minutes of wakeups), and then escalated with a confident diagnosis of
  something that was never wrong. A rebase was needed, and nothing said so. (#51)

### Added

- **Skill: Route I**, ordered after Route B and before C, D, E, F and G. A conflict
  does not excuse ignoring reviewer findings already on the table, but nothing the
  shepherd waits for can clear one. It reports the conflict with the base branch name
  and the likely conflict set, and schedules **no** wakeup.
- **Agent: a `can_merge` helper**, called at the top of the loop and again in the done
  check, with the conflict reported on the completion report's **Blockers** line.
- **Workflow: a `conflicted` outcome**, evaluated *before* `merge-ready`, plus
  `conflicted` in the round schema.
- `tests/shepherd-conflict/run.sh` — 35 assertions, run in CI. It extracts the skill's
  Step 2 `case` and the agent's `can_merge` by content and drives them against a
  stubbed `gh` for every answer GitHub can give, including the two that used to read as
  fine: `UNKNOWN` and a failed fetch.

- **The review gate now fails on Critical or Major findings, whatever verdict the
  model emitted.** The review prompt mapped a Major finding to the `comment` verdict
  and the gate only failed on `CHANGES_REQUESTED`, so a review could list a Major
  issue while every check stayed green and nothing stopped a merge — observed on
  PR #55. That also contradicted `plugin/agents/reviewer.md`, whose "Verdict rules"
  have always said a Major finding blocks. The prompt now matches it, and the gate
  enforces it from the posted review body as a backstop, since the verdict line is
  model output. It counts only structured finding headers, so an approving review
  that writes "None." and then explains why is not red-gated.
- `tests/review-gate/run.sh` — 20 assertions, run in CI. It extracts the shipped gate
  script out of the workflow YAML with awk and runs it against a stubbed `gh`, so the
  thing under test is what CI runs: findings block on any verdict, clean reviews do
  not, and the pre-existing fail-closed paths (`CHANGES_REQUESTED`, no review posted,
  API unreachable, fork or draft) are unchanged.

### Changed

- **`UNKNOWN` mergeability is treated as unknown, never as clean.** GitHub computes
  mergeability asynchronously, so a PR read seconds after a push legitimately answers
  `UNKNOWN`. The skill routes it to its existing Route F retry; the agent re-reads
  after the next wait; the workflow re-reads once. Treating it as mergeable is what
  would let a success report describe an unmergeable PR.
- **Nothing routes on `mergeStateStatus`, and a test enforces that.** It reports
  `BLOCKED` for an ordinary unsatisfied branch-protection rule as readily as `DIRTY`
  for a real conflict. Observed on PR #53: `mergeStateStatus` said `BLOCKED` while
  `mergeable` said `MERGEABLE` and `git merge-tree` found zero conflicts.
- No variant rebases, merges the base branch, or pulls: that rewrites a branch the
  owner may be working on, and landing it would need the force-push all three forbid.

## [3.6.0] — 2026-12-10

### Changed

- **The shepherd agent and workflow now wait on GitHub events instead of polling.**
  `gh event listen` returns within seconds of a check suite completing or a review
  posting, where the agent's CI loop previously slept 30s between reads and the
  workflow had to locate the auto-review's workflow run before it could block on it.
  The agent gains a `wait_for_pr_event` helper (§Waiting for GitHub); the workflow
  prefers `review.submitted.v1` and keeps `gh run watch` as its fallback.
- **The skill deliberately keeps `ScheduleWakeup`.** `gh event listen` blocks, and the
  skill exists so that nothing blocks: one pass per invocation, then it ends its turn.
  This is recorded as a non-goal in `docs/SHEPHERDING.md`, and a test asserts the skill
  contains no `gh event listen`, so it is not "fixed" by a later pass.

### Added

- `tests/shepherd-events/run.sh` — 28 assertions. It extracts the shipped
  `wait_for_pr_event` helper by content and drives all four wait paths against a
  stubbed `gh`: an event, a timeout (status 8), a disabled preview subscription, and a
  `gh` too old to know the command. Every path must return 0, because the event is a
  wake-up and never the answer; the two fallback paths must also sleep, since an
  unavailable subscription that returned immediately would turn the caller's bounded
  loop into a busy-spin. It also asserts the helper re-derives `PR_URL` itself, since
  an empty `--resource` would degrade to a poll silently and the feature would look
  present without ever being used.

## [3.5.0] — 2026-12-09

### Fixed

- **The shepherd hijacked the user's working tree on every polling pass** (both the
  skill and the agent). Step 1 ran `git checkout "$BRANCH"` unconditionally, before any
  state had even been fetched — but of the seven routes, only Route B edits files.
  Routes A, C, D, E, F, and G are pure `gh` queries: every value they need, including
  `BRANCH` and `HEAD_SHA`, comes from GitHub rather than from the tree. A wakeup-driven
  skill shepherd therefore yanked the checkout to the PR branch every 90–270 seconds to
  do nothing with it, and a spawned agent parked it there for a 45-minute run. The
  checkout now lives where the edits are: Step 3a in the skill (Route B only) and
  `take_tree` in the agent (Steps 2, 4, and 5 only). An iteration that finds CI green
  and nothing actionable now completes without touching the tree at all.
- **The CI log-fetch snippet no longer shadows the lock identity.** Both files already
  used `RUN_ID` for a GitHub Actions run id; the new lock keys on `RUN_ID` as the
  shepherd's own identity. Since the lock helpers are meant to be defined and called in
  one `Bash` invocation, the CI variable could overwrite the identity and leave the lock
  unreleasable for its full TTL. The CI one is now `CI_RUN_ID`, and the harness fails if
  either file ever assigns `RUN_ID` from a `gh` command again.

### Added

- **A durable tree lock, so two shepherds cannot hold one checkout.** The lock file
  lives in `.git/` — invisible to `git status`, never committed, not wiped by a
  checkout — and records a `RUN_ID` rather than a PID. That matters because the skill is
  wakeup-driven: between passes no process of ours is alive, so a PID- or `flock`-based
  lock would read as abandoned on every re-entry. Keying on `RUN_ID` instead of `PR`
  also keeps a *second* shepherd started against the same PR from interleaving commits
  with the first. The skill threads its `RUN_ID` through every `ScheduleWakeup` as
  `run=ID`; the agent mints one per run. Staleness is by age alone (`LOCK_TTL`, 30 min),
  so a shepherd that dies mid-fix needs no reaper and no crash handler. The skill and
  the agent share the lock format, so the two exclude each other in a shared tree.
- **A dirty-tree guard on the fix path.** `git checkout` carries uncommitted changes
  across branches when it can, and the fix step's `git add` would then sweep the user's
  unrelated work into a commit labelled "address reviewer feedback". Both variants now
  refuse to take a tree with uncommitted changes. This is correctness, not courtesy.
- **Route H in the skill** — the working tree was unavailable (held, or dirty). It
  advances `wait_iter` but deliberately **not** `iter`, because no fix was attempted and
  a contended pass must not consume a fix round; a tree held for good still escalates to
  the user via `MAX_WAIT_ITER` rather than looping silently. The agent, which cannot
  schedule a wakeup, instead waits in a bounded 15-minute loop and then reports blocked.
  Neither variant ever stashes, cleans, or forces a checkout to get past contention.
- `docs/SHEPHERDING.md` gains a **Working tree discipline** section covering the guards,
  why the lock must outlive a process, and two things worth knowing before reaching for
  worktree isolation: a repo that *tracks* a symlink cannot be checked out into a fresh
  worktree on stock Windows (the same failure breaks a plain `git clone` there), and a
  fresh worktree starts without anything gitignored, so a verification command living in
  a `.venv` needs an explicit bootstrap or must lean on CI.

## [3.4.0] — 2026-08-29

### Fixed

- **The shepherd could not see findings from a body-posting reviewer** (issue #41,
  item 3). The state machine keyed entirely on `THREAD_COUNT` from `reviewThreads`,
  but a reviewer posting via `gh pr review --body-file` submits a single top-level
  review body and *cannot* attach line comments. `THREAD_COUNT` was therefore always
  0, the fix route never fired, and the shepherd waited out its polling budget beside
  a review full of findings. Step 2 now also reads the review body from the same REST
  payload, and routing keys on `ACTIONABLE` — threads, a review body, or both.
- **A by-design verdict failure was reported as broken CI** (issue #41, item 4). The
  review gate check fails deliberately when the reviewer requests changes, but it
  landed in `CI_FAILING`, firing Route D's "CI is failing — investigate CI failures"
  on a PR whose builds were all green and whose real signal was a review finding.
  `CI_FAILING` now excludes the gate check by name (`REVIEW_GATE_CHECK`, overridable
  for consumer repos). While the gate is running it counts toward `CI_PENDING`; once
  it reaches `FAILURE` it falls out of both counts and its signal is carried entirely
  by `VERDICT`. Genuine build failures alongside the gate are still caught.
- **A concluded review was polled as if it might change** (issue #41, item 5). Route A
  terminated only on `APPROVED`, so a `COMMENTED` head fell through to the wait route
  and polled 30 × 90s ≈ 45 minutes before escalating as "reviewer appears stuck" —
  though nothing was stuck and the findings were sitting in the review body. Route E
  now waits only on `PENDING`; `COMMENTED` and `CHANGES_REQUESTED` are treated as
  terminal, routing to the fix path when they carry findings and to a new Route G
  ("Reviewed, Not Approved") when they do not.

### Changed

- Step 5 handles both finding shapes; Steps 7–8 no longer assume every finding lives
  in a resolvable thread — a body-posting reviewer gets one disposition comment per
  round, since it offers nothing to reply to or resolve.
- `plugin/agents/pr-shepherd.md` carries all three corrections, including an explicit
  terminal-verdict exit mirroring Route G — without it the agent variant kept looping
  on a concluded review until `MAX_WAIT_ITER`, reproducing item 5 in the half of the
  stack the first pass left behind. Its Done Check also re-derives the verdict and
  body from one fresh snapshot rather than reusing pre-push state.
- The agent excludes `$REVIEW_GATE_CHECK` from **both** of its CI-health queries, not
  just the skill's. Step 2's `FAILURES` had been diagnosing the gate's by-design
  failure as broken CI, and — worse — Step 7's `ALL_OK` counted it too, pinning
  `ALL_OK=false` on every changes-requested head. Since the terminal-verdict exit is
  guarded on `ALL_OK=true`, that exit could never fire for `CHANGES_REQUESTED`, the
  primary verdict it was written for, and the agent fell back to the loop it was
  meant to replace.
- Both variants test the terminal verdict as the complement of `APPROVED` and
  `PENDING` rather than enumerating `COMMENTED`/`CHANGES_REQUESTED`, so a `DISMISSED`
  or otherwise unrecognised verdict reports and stops instead of matching no route
  and exiting silently.

## [3.3.1] — 2026-08-29

### Fixed

- **The kg download URL would have 404'd on the first real release.** The launcher
  builds `<base_url>/<version>/kg-<version>-<platform>.tar.gz`, and GitHub renders a
  slash-containing tag as path separators — tag `kg/v1.2.3` serves its assets from
  `.../releases/download/kg/v1.2.3/`. The shipped `base_url` omitted the `kg`
  segment, so it would have requested `.../releases/download/v1.2.3/...`. The tag is
  now split correctly across the two lock fields, and `docs/RELEASING.md` step 2
  spells out both halves. No user-visible change: the pin is still empty.
- **`scripts/verify-kg.sh` overclaimed parity with the launcher.** It said it mirrors
  the resolution order, but the launcher opens the exact version pinned in
  `kg.lock.json` while the script takes the first cached version it finds. The
  comment now states the difference.
- **The KG-availability block is formatted consistently** across all seven agents.
  `inspector.md` and `spelunker.md` used an inline arrow form; they now use the same
  standalone paragraph as the others. Wording was already identical.

  These three shipped in 3.3.0's tree without a version bump, so `3.3.0` briefly
  denoted two different plugin trees and a version-gated `/plugin marketplace update`
  could not deliver them. This release restores the invariant; `release-consistency`
  now fails any PR that changes `plugin/` without bumping the manifest.

### Changed

- **`release-consistency` gained a fourth check**: a PR touching `plugin/` must also
  change `plugin/.claude-plugin/plugin.json`. Plugin updates are version-gated, so an
  unbumped change to `plugin/` can never reach an installed user — previously nothing
  caught that.

## [3.3.0] — 2026-08-29

### Added

- **No-clone install path** (issue #18, ADR-010). The documented install is now two
  slash commands — `/plugin marketplace add Cortexa-LLC/ai-pack` then
  `/plugin install ai-pack@ai-pack` — with no clone, no submodule, and no toolchain.
  The clone-based flow moves to a "Developing ai-pack itself" section.
- **Self-resolving kg launcher** (`plugin/bin/kg-launch.sh`). `plugin/.mcp.json` now
  launches the plugin's own script instead of a bare `kg`. It resolves, in order:
  `$AI_PACK_KG`, `kg` on `PATH`, a cached download under `~/.ai-pack/bin/`, then the
  checksum-pinned release named in `plugin/kg.lock.json`. A `SessionStart` hook warms
  the cache in the background via `--fetch-only`. Lock values are validated before
  use — a version that is not a `vX.Y.Z` tag, a non-`https` base URL, or a malformed
  digest all fail closed rather than fetching something unverified.
- **`plugin/kg.lock.json`** — the kg pin. It ships **empty** because no kg release
  exists yet, which the launcher handles by design: resolution falls back to
  `$AI_PACK_KG` and `PATH`, and the download path exits cleanly into graceful
  degradation. `docs/RELEASING.md` documents populating it.
- **Launcher test suite** (`tests/kg-launch/test-kg-launch.sh`) — 16 behavioral tests
  over resolution order, lock validation, checksum verification, cache writes,
  `--fetch-only`, and the offline path. The bootstrap tests build a real tarball and
  serve it over `file://`, so the suite needs no network.

### Changed

- **KG absence is now a defined contract, not undefined behavior.** All seven agents
  and the orchestrate/prd skills carry a verbatim "KG availability" block: if the
  `kg__*` tools are missing or the first call fails, skip every KG step silently,
  never retry, never shell out to `kg`, and never report the absence as a problem.
  Previously no agent file said anything about a missing KG.
- The orchestrate skill's clone-era setup instructions (`git submodule update` +
  `python3 mcp/install.py`) are gone — they broke under a marketplace install, which
  never fetches submodules.
- `scripts/verify-kg.sh` mirrors the launcher's resolution order and its not-found
  message describes the launcher rather than the retired submodule step.

## [3.2.1] — 2026-08-28

### Fixed

- **shepherd-pr: the review verdict never matched an app-posted review** (issue #31).
  The skill read the verdict from `gh pr view --json reviews`, whose GraphQL-backed
  `author.login` reports app logins **without** the `[bot]` suffix
  (`cortexa-llc-reviewer`, not `cortexa-llc-reviewer[bot]`) and carries no type
  field — so the `endswith("[bot]")` filter matched nothing and the verdict was
  always `PENDING`. Route A ("done") could therefore never fire: an approved PR
  kept scheduling wakeups until `MAX_WAIT_ITER` escalated it as "reviewer stuck".
  The verdict now comes from the REST reviews endpoint filtered on
  `.user.type == "Bot"` — the same source and predicate the A2 convergence check
  already used. Verified against a real approved PR: the old filter returned
  `PENDING`, the new one returns `APPROVED`.
- **pr-shepherd agent: same predicate hardened.** Both of its verdict queries were
  already on REST (where the `[bot]` suffix does exist, so they worked), but they
  now match on `.user.type` too, so the two code paths cannot drift apart again.

## [3.2.0] — 2026-08-27

### Fixed

- **Plugin failed to load entirely** — `plugin.json` declared
  `"hooks": "./hooks/hooks.json"`, but the loader already loads that standard
  path automatically. The duplicate registration was rejected outright:
  `claude plugin list` reported `✘ failed to load` with "Duplicate hooks file
  detected". Removing the key restores `✔ enabled`. `manifest.hooks` is only
  for *additional* hook files beyond the standard path — do not re-add it.

### Added

- **KG-first directive for the main session** (`plugin/hooks/kg-first-directive.py`,
  wired as a `SessionStart` hook). The KG-first rule was written into every
  `plugin/agents/*.md` role, so it reached subagents only — a session doing work
  inline never saw it, despite being the role that reads the most raw file content.
  The hook injects the directive at session start for every source (startup,
  resume, clear, compact, fork), so it also survives compaction. It covers the
  write half too: record what changed after landing work, since the graph is only
  worth reading because earlier sessions wrote to it.

## [3.1.1] — 2026-08-27

### Fixed

- **pr-shepherd: the "phantom watcher" termination bug** — the agent could end its
  turn after pushing a fix round, claiming a background watcher would re-invoke it.
  Nothing re-invokes a completed agent. All waiting is now synchronous and inline
  (foreground `gh run watch` / `gh pr checks --watch` plus the bounded sleep loop),
  and the anti-pattern is named and documented.

### Changed

- **Convergence-gated iteration budget** for the pr-shepherd role and the
  `shepherd-pr` skill — a 5-round minimum before "budget exhausted" is a valid stop,
  continued looping while rounds converge, and a distinct **stuck** report when the
  reviewer re-raises the same findings on two consecutive passes.
- **`[OBSOLETE]` KG observations are history, not guidance** — architect, engineer,
  inspector, pr-shepherd, product-manager, reviewer, and spelunker now treat them as
  historical record rather than instructions to follow.
- **reviewer**: `gh pr review --approve` / `--request-changes` is no longer forbidden
  outright. The `gh api …/reviews --method POST` form stays preferred because it
  carries inline comments, with a documented exception for restricted environments
  (the CI review workflow scopes Bash to `gh pr review`) — post one consolidated
  review there instead.

## [3.1.0] — 2026-08-23

### Added

- **product-manager role restored plugin-native** — a product-manager agent, the
  `/prd` interview skill, and a PRD template.
- **Agent-spawn logging hook** — event-driven logging of every `Agent` tool spawn.
- **2.x uninstall scripts** for cleaning the retired server era off machines and
  out of consumer projects.
- **Framework-strengthening PRD accepted**
  (`docs/product/prd-framework-strengthening.md`) — ai-pack is a product for
  others; marketplace publication is committed, gated on release discipline.

### Changed

- **reviewer**: senior-IC adversarial stance by default, plus a whole-project
  AUDIT MODE for reviewing an entire codebase rather than a diff.
- **KG-read-first parity** — all creation roles and planning skills consult the
  knowledge graph before acting, not only after.
- **pr-shepherd hardening** — must run to completion (no stop-and-wait), with a
  settle check and a treadmill guard learned from the first delegated runs.
- `make update-plugin` now forces a resync of the installed plugin.
- Docs site rebuilt plugin-first; server-era content pruned.

## [3.0.0] — 2026-08-22

The pivot: ai-pack is a Claude Code plugin, not an agent server. Claude Code
natively provides the agent execution loop, so the API-driven server stack was
removed from the tree.

### Removed

- **BREAKING**: the Go agent server (port 8082), the `agent` CLI, the
  `agent-mcp` MCP server, and the React GUI. The server era is preserved at tag
  `v2.0-server-final`.

### Changed

- Repo restructured plugin-first; `plugin/agents/` became the single canonical
  source of role definitions (no duplicate copies anywhere in the tree).
- The orchestrate and pre-push skills moved off the deprecated `agent` CLI onto
  the built-in `Agent` tool.

### Added

- CI validation of plugin structure and the docs build, plus branch protection
  on `main`.

## 2.x and earlier

The pre-plugin (agent-server) era is preserved in full at tag
`v2.0-server-final`. Version history carried over from the old `VERSION` file:

- 2.0.0 (2026-01-14): Agent tracking consolidation on Beads (BREAKING)
- 1.1.0 (2026-01-12): Beads integration for task tracking
- 1.0.0 (2026-01-07): Initial release with AI workflow framework
