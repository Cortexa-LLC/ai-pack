#!/usr/bin/env node
// Exit-path harness for the deterministic shepherd loop (issue #49).
//
// .claude/workflows/shepherd-pr.js holds a 12-round control loop with six exits.
// Exactly ONE of them -- `merge-ready` at round 1 -- has ever executed in a live
// run. `stuck`, `blocked-on-owner`, `cap-reached`, `error` and `conflicted` never
// have, and `node --check` cannot tell: it only parses. The loop has already
// shipped two control-logic bugs that synthetic round results would have caught at
// write time, the most recent a `stuck` exit reporting `repeatedFindings: []` about
// findings that never existed.
//
// This driver runs the SHIPPED BYTES. The workflow is a function BODY, not a module
// -- top-level `return`, top-level `await`, and three harness-injected globals
// (`args`, `agent`, `log`) -- so it cannot be imported, and `node --check` on it
// bare fails with "Illegal return statement". That is pre-existing and expected.
// Instead the file is read, its one `export` neutralised, and the rest wrapped in an
// async function. A retyped or refactored copy of the loop would be worse than no
// test: this repo has already had two parity drifts between parallel
// implementations of the same state machine.
//
// No network, no dependencies beyond Node's stdlib, no filesystem writes.
//
// Usage: node tests/shepherd-loop/driver.mjs   (or: bash tests/shepherd-loop/run.sh)
// Exit:  0 all passed, 1 any failure.

import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = path.dirname(fileURLToPath(import.meta.url))
const ROOT = path.resolve(HERE, '..', '..')
const SCRIPT = path.join(ROOT, '.claude', 'workflows', 'shepherd-pr.js')

// ----------------------------------------------------------------- reporting
let pass = 0
let fail = 0

const show = (v) => (typeof v === 'string' ? v : JSON.stringify(v))

function chk (id, got, want) {
  if (JSON.stringify(got) === JSON.stringify(want)) {
    console.log(`  PASS ${id}`)
    pass++
  } else {
    console.log(`  FAIL ${id}: got ${show(got)} want ${show(want)}`)
    fail++
  }
}

function like (id, got, re) {
  if (typeof got === 'string' && re.test(got)) {
    console.log(`  PASS ${id}`)
    pass++
  } else {
    console.log(`  FAIL ${id}: ${show(got)} does not match ${re}`)
    fail++
  }
}

function unlike (id, got, re) {
  if (typeof got === 'string' && !re.test(got)) {
    console.log(`  PASS ${id}`)
    pass++
  } else {
    console.log(`  FAIL ${id}: ${show(got)} unexpectedly matches ${re}`)
    fail++
  }
}

function hard (msg) {
  console.log(`  FAIL ${msg}`)
  console.log('')
  console.log('TOTALS 0 1')
  process.exit(1)
}

// ---------------------------------------------------------------- extraction
// Assert the extraction found REAL loop code before running a single case, so a
// renamed file, a moved workflow, or a changed `export const meta` line can never
// make this suite pass vacuously.
console.log('=== Extracting the shipped loop ===')
if (!fs.existsSync(SCRIPT)) hard(`extraction: ${SCRIPT} does not exist`)
const RAW = fs.readFileSync(SCRIPT, 'utf8')
const SRC = RAW.replace(/^export const meta/m, 'const meta')
if (SRC === RAW) hard('extraction: no `export const meta` line found -- wrong file or shape changed')
for (const marker of ["outcome: 'cap-reached'", "outcome: 'merge-ready'", "outcome: 'stuck'",
  'MAX_UNKNOWN_ROUNDS', 'MIN_ROUNDS', 'HARD_CAP', 'noProgress']) {
  if (!SRC.includes(marker)) hard(`extraction: shipped source is missing ${JSON.stringify(marker)}`)
}
if (/^export /m.test(SRC)) hard('extraction: an `export` survived, so the wrapper cannot compile it')
console.log(`  source: ${SRC.split('\n').length} lines from .claude/workflows/shepherd-pr.js`)
console.log('')

// ------------------------------------------------------------------- harness
// The three globals the real harness injects. `agent` hands back the next scripted
// round result; running past the end of a script is a FAILURE, not a pad with
// undefined, because every case below asserts an exact round count.
function runLoop (args, script) {
  const calls = []
  const logs = []
  const agent = async (prompt, opts) => {
    if (calls.length >= script.length) {
      throw new Error(`loop called agent() for round ${calls.length + 1} but the scenario scripted ` +
                      `only ${script.length} round(s) -- the loop ran longer than expected`)
    }
    calls.push({ prompt, opts })
    return script[calls.length - 1]
  }
  const log = (m) => logs.push(String(m))
  // eslint-disable-next-line no-new-func
  const fn = new Function('args', 'agent', 'log',
    'return (async () => {\n' + SRC + '\n})()')
  return fn(args, agent, log).then((result) => ({ result, calls, logs }))
}

const ARGS = { pr: 55, branch: 'test-branch' }
const withArgs = (extra) => ({ ...ARGS, ...extra })

// "A normal non-clean fix round": one Major finding, a pushed fix, mergeable.
const round = (overrides = {}) => ({
  headSha: 'a'.repeat(40),
  verdictClean: false,
  criticalCount: 0,
  majorCount: 1,
  minorCount: 0,
  findingTitles: ['finding one'],
  pushedFix: true,
  blockedOnOwner: false,
  conflicted: false,
  mergeUnknown: false,
  ...overrides,
})

const sha = (n) => String(n).repeat(40).slice(0, 40)
const historyRounds = (r) => (r.history || []).map((h) => h.round)

// Each case is isolated: a throw (including an over-run script) is recorded as a
// failure for that case rather than aborting the suite, so a negative control
// shows up as "this case failed" instead of killing the run.
async function scenario (id, args, script, assert) {
  try {
    const run = await runLoop(args, script)
    await assert(run.result, run)
  } catch (e) {
    console.log(`  FAIL ${id}: threw ${e && e.message ? e.message : String(e)}`)
    fail++
  }
}

// ============================================================ required args
console.log('=== Arguments ===')
await (async () => {
  for (const [id, bad] of [['A1 missing pr throws', { branch: 'b' }],
    ['A2 missing branch throws', { pr: 7 }]]) {
    let msg = '<no throw>'
    try {
      await runLoop(bad, [round({ verdictClean: true })])
    } catch (e) {
      msg = e.message
    }
    like(id, msg, /args \{pr, branch\} are required/)
  }
})()
console.log('')

// ================================================================== exits
console.log('=== Exit paths ===')

// E1 -- the only path a live run has ever taken. Pinned so the fields the caller
// reads (head, minorsRemaining) keep arriving.
await scenario('E1', ARGS, [round({ verdictClean: true, majorCount: 0, minorCount: 3,
  findingTitles: [], headSha: sha(1) })], (r, run) => {
  chk('E1 merge-ready on round 1', r.outcome, 'merge-ready')
  chk('E1 rounds', r.rounds, 1)
  chk('E1 head is the round head', r.head, sha(1))
  chk('E1 minorsRemaining carried', r.minorsRemaining, 3)
  chk('E1 agent called once', run.calls.length, 1)
  chk('E1 history', historyRounds(r), [1])
})

// E2 -- clean verdict after real fix rounds. Different titles each round so the
// convergence checker stays out of it.
await scenario('E2', ARGS, [
  round({ findingTitles: ['one'] }),
  round({ findingTitles: ['two'] }),
  round({ findingTitles: ['three'] }),
  round({ verdictClean: true, majorCount: 0, findingTitles: [], headSha: sha(4) }),
], (r) => {
  chk('E2 merge-ready on round 4', r.outcome, 'merge-ready')
  chk('E2 rounds', r.rounds, 4)
  chk('E2 history length', r.history.length, 4)
  chk('E2 history is in round order', historyRounds(r), [1, 2, 3, 4])
})

// E3 -- blocked-on-owner returns immediately and must carry the reason VERBATIM:
// it is the only thing the user is told to act on.
const REASON = 'CLAUDE_CODE_OAUTH_TOKEN secret is not set; only the repo owner can add it'
await scenario('E3', ARGS, [round({ blockedOnOwner: true, blockedReason: REASON })], (r) => {
  chk('E3 blocked-on-owner', r.outcome, 'blocked-on-owner')
  chk('E3 rounds', r.rounds, 1)
  chk('E3 reason verbatim', r.reason, REASON)
  chk('E3 history present', historyRounds(r), [1])
})

// E4 -- convergence. noProgress first increments on round 2 (round 1 has no
// predecessor), so it reaches 2 on round 3 and 4 on round 5, while the exit also
// needs round >= MIN_ROUNDS (5). Round 5 is therefore the first round that can fire.
const REPEATED = ['missing null check', 'unbounded loop']
await scenario('E4', ARGS, Array.from({ length: 5 }, (_, i) => round({
  headSha: sha(i + 1), criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED],
})), (r, run) => {
  chk('E4 stuck from convergence', r.outcome, 'stuck')
  chk('E4 fires on round 5, not earlier', r.rounds, 5)
  chk('E4 agent called exactly 5 times', run.calls.length, 5)
  chk('E4 repeatedFindings are the titles', r.repeatedFindings, REPEATED)
  like('E4 detail names re-raised findings', r.detail, /re-raised the same Critical\/Major findings/)
  chk('E4 history length', r.history.length, 5)
})

// E5 -- never clean, never converging: titles differ every round so noProgress
// keeps resetting and only the hard cap can stop the loop.
await scenario('E5', ARGS, Array.from({ length: 12 }, (_, i) => round({
  headSha: sha(i % 10), findingTitles: [`finding ${i + 1}`],
})), (r, run) => {
  chk('E5 cap-reached', r.outcome, 'cap-reached')
  chk('E5 rounds', r.rounds, 12)
  chk('E5 agent called 12 times', run.calls.length, 12)
  chk('E5 history length', r.history.length, 12)
  chk('E5 history is in round order', historyRounds(r), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])
  like('E5 detail names the backstop', r.detail, /12-round backstop/)
})

// E6 -- two consecutive failed round agents.
await scenario('E6', ARGS, [null, null], (r) => {
  chk('E6 error', r.outcome, 'error')
  chk('E6 rounds', r.rounds, 2)
  chk('E6 detail', r.detail, 'two consecutive round agents failed')
  chk('E6 history is empty, not absent', historyRounds(r), [])
})
console.log('')

// ================================================================== guards
// Each of these is a past bug or a branch no live run has taken.
console.log('=== Guards ===')

// G1 -- MIN_ROUNDS floor. Same repeated findings as E4, but the cap lands first.
await scenario('G1', withArgs({ maxRounds: 4 }), Array.from({ length: 4 }, () => round({
  criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED],
})), (r) => {
  chk('G1 stuck does not fire before MIN_ROUNDS', r.outcome, 'cap-reached')
  chk('G1 rounds', r.rounds, 4)
})

// G2 -- findingTitles comes from a model, whose ordering is not stable. Two rounds
// raising the same findings in a different order must still read as no progress,
// or the stuck exit is unreachable and every run grinds the full cap.
await scenario('G2', ARGS, Array.from({ length: 5 }, (_, i) => round({
  majorCount: 2, findingTitles: i % 2 === 0 ? ['a', 'b'] : ['b', 'a'],
})), (r) => {
  chk('G2 reordered titles still count as no progress', r.outcome, 'stuck')
  chk('G2 rounds', r.rounds, 5)
})

// G3 -- the inverse hazard: join('||') would make ["a||b"] and ["a","b"] compare
// equal, a false MATCH. JSON.stringify must keep them distinct, so this sequence
// never converges.
await scenario('G3', ARGS, Array.from({ length: 12 }, (_, i) => round({
  majorCount: 2, findingTitles: i % 2 === 0 ? ['a||b'] : ['a', 'b'],
})), (r) => {
  chk('G3 a title containing || is not a false match', r.outcome, 'cap-reached')
  chk('G3 rounds', r.rounds, 12)
})

// G4 -- same titles, but the blocking count falls every round: that is progress,
// so noProgress resets and stuck never fires.
await scenario('G4', withArgs({ maxRounds: 6 }), Array.from({ length: 6 }, (_, i) => round({
  majorCount: 6 - i, findingTitles: ['x', 'y'],
})), (r) => {
  chk('G4 fewer findings reset noProgress', r.outcome, 'cap-reached')
  chk('G4 rounds', r.rounds, 6)
})

// G5 -- a crashed round is an INTERRUPTED fix attempt, not confirmed stalling.
// Identical rounds 1-4 leave noProgress at 3; the null resets it to 0, so the two
// rounds either side of the crash cannot trip the exit between them. Without the
// reset this same sequence returns stuck at round 6.
await scenario('G5', withArgs({ maxRounds: 6 }), [
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED] }),
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED] }),
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED] }),
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED] }),
  null,
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED] }),
], (r) => {
  chk('G5 one null round resets noProgress', r.outcome, 'cap-reached')
  chk('G5 rounds', r.rounds, 6)
  chk('G5 no history entry for the null round', historyRounds(r), [1, 2, 3, 4, 6])
})

// G6 -- only CONSECUTIVE failures are an error. Alternating null/ok must run to
// the cap instead.
await scenario('G6', withArgs({ maxRounds: 6 }), [
  null, round({ findingTitles: [...REPEATED] }),
  null, round({ findingTitles: [...REPEATED] }),
  null, round({ findingTitles: [...REPEATED] }),
], (r) => {
  chk('G6 non-consecutive nulls never reach error', r.outcome, 'cap-reached')
  chk('G6 rounds', r.rounds, 6)
  chk('G6 history holds only successful rounds', historyRounds(r), [2, 4, 6])
})

// G7 -- the caller's cap override, not just the default 12.
await scenario('G7', withArgs({ maxRounds: 3 }), Array.from({ length: 3 }, (_, i) => round({
  findingTitles: [`finding ${i + 1}`],
})), (r, run) => {
  chk('G7 maxRounds override honored', r.outcome, 'cap-reached')
  chk('G7 rounds', r.rounds, 3)
  chk('G7 agent called 3 times', run.calls.length, 3)
})
console.log('')

// ============================================================ mergeability
console.log('=== Mergeability branches ===')

// M1 -- an approved, green PR that cannot merge is not merge-ready, and saying so
// is the worst available answer (issue #51). `conflicted` is tested first on
// purpose, so it must win even when the same round reports a clean verdict.
await scenario('M1', ARGS, [round({ conflicted: true, verdictClean: true, majorCount: 0,
  findingTitles: [], headSha: sha(7) })], (r) => {
  chk('M1 conflicted wins over a clean verdict', r.outcome, 'conflicted')
  chk('M1 rounds', r.rounds, 1)
  chk('M1 head', r.head, sha(7))
  like('M1 detail says the rebase is the owner call', r.detail, /owner/)
  chk('M1 history present', historyRounds(r), [1])
})

// M2 -- UNKNOWN is unknown, not clean: a clean verdict on unresolved mergeability
// falls through to another round, which re-reads it.
await scenario('M2', ARGS, [
  round({ verdictClean: true, majorCount: 0, findingTitles: [], mergeUnknown: true, headSha: sha(1) }),
  round({ verdictClean: true, majorCount: 0, findingTitles: [], mergeUnknown: false, headSha: sha(2) }),
], (r) => {
  chk('M2 clean + mergeUnknown is not merge-ready on that round', r.rounds, 2)
  chk('M2 merge-ready once mergeability resolves', r.outcome, 'merge-ready')
  chk('M2 head is the resolved round', r.head, sha(2))
  chk('M2 history length', r.history.length, 2)
})

// M3a -- three consecutive UNKNOWN reads get their own bounded exit.
await scenario('M3a', ARGS, Array.from({ length: 3 }, (_, i) => round({
  mergeUnknown: true, findingTitles: [`finding ${i + 1}`],
})), (r, run) => {
  chk('M3a stuck on unresolved mergeability', r.outcome, 'stuck')
  chk('M3a fires at MAX_UNKNOWN_ROUNDS', r.rounds, 3)
  chk('M3a agent called exactly 3 times', run.calls.length, 3)
  chk('M3a repeatedFindings is empty', r.repeatedFindings, [])
  like('M3a detail names mergeability', r.detail, /mergeab/i)
})

// M3b -- the two `stuck` exits must stay distinguishable. Here BOTH are eligible on
// round 5 (identical findings since round 1, three consecutive UNKNOWN reads since
// round 3). The mergeability exit is evaluated first because the convergence
// checker would describe this run wrongly -- as stalled findings -- which is the
// confidently-wrong report issue #51 was about.
await scenario('M3b', ARGS, [
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED], mergeUnknown: false }),
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED], mergeUnknown: false }),
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED], mergeUnknown: true }),
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED], mergeUnknown: true }),
  round({ criticalCount: 1, majorCount: 1, findingTitles: [...REPEATED], mergeUnknown: true }),
], (r) => {
  chk('M3b stuck', r.outcome, 'stuck')
  chk('M3b rounds', r.rounds, 5)
  chk('M3b mergeability exit wins over convergence', r.repeatedFindings, [])
  like('M3b detail names mergeability', r.detail, /mergeab/i)
  unlike('M3b detail is NOT the convergence detail', r.detail, /re-raised/)
  chk('M3b history length', r.history.length, 5)
})

// M4 -- regression test for the `hadFindings` guard. This inconsistent-but-schema-
// legal shape (verdict not clean, yet zero Critical and zero Major) is exactly what
// a model emits, and it produced the shipped bug: without the guard noProgress
// accumulates over an empty finding set and the loop returns `stuck` with
// `repeatedFindings: []` at round 5 -- a confident report about findings that never
// existed. The correct answer is to run to the cap.
await scenario('M4', ARGS, Array.from({ length: 12 }, () => round({
  verdictClean: false, criticalCount: 0, majorCount: 0, minorCount: 0,
  findingTitles: [], pushedFix: false, mergeUnknown: false,
})), (r, run) => {
  chk('M4 an empty finding set is never "re-raised"', r.outcome, 'cap-reached')
  chk('M4 rounds', r.rounds, 12)
  chk('M4 agent called 12 times', run.calls.length, 12)
  chk('M4 history length', r.history.length, 12)
})
console.log('')

// ================================================================== shape
console.log('=== History shape across outcomes ===')

// `history` is the only record of the run the caller gets, so it must be present on
// every exit path, hold one entry per SUCCESSFUL round in round order, and hold no
// entry for a failed one. Checked here against four different outcomes.
const SHAPE = [
  ['merge-ready', ARGS, [round(), round({ verdictClean: true, majorCount: 0, findingTitles: [] })], [1, 2]],
  ['stuck', ARGS, Array.from({ length: 5 }, () => round({ criticalCount: 1, findingTitles: [...REPEATED] })), [1, 2, 3, 4, 5]],
  ['cap-reached', withArgs({ maxRounds: 4 }), [round({ findingTitles: ['a'] }), null,
    round({ findingTitles: ['b'] }), round({ findingTitles: ['c'] })], [1, 3, 4]],
  ['error', ARGS, [round(), null, null], [1]],
]
for (const [label, args, script, want] of SHAPE) {
  await scenario(`S1 ${label}`, args, script, (r) => {
    chk(`S1 ${label} outcome`, r.outcome, label)
    chk(`S1 ${label} history is Array`, Array.isArray(r.history), true)
    chk(`S1 ${label} one ordered entry per successful round`, historyRounds(r), want)
    const keyed = (r.history || []).every((h) => typeof h.head === 'string' &&
      typeof h.critical === 'number' && typeof h.major === 'number' && Array.isArray(h.titles))
    chk(`S1 ${label} entries carry head/counts/titles`, keyed, true)
  })
}
console.log('')

console.log(`TOTALS ${pass} ${fail}`)
process.exit(fail === 0 ? 0 : 1)
