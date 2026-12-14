import assert from "node:assert/strict"

import {
  classifySettlement,
  processTableReadTimeoutMs,
  PS_STALL_ALLOWANCE_MS,
  SETTLE_FIXED_COST_FLOOR_MS,
  SETTLE_POLL_GRANULARITY_MS,
  SUPERVISED_SETTLE_PHASES,
  settleWatchdogMs,
} from "../lib/settle-policy.ts"

// The defect this module exists to prevent (bc#8912). Main went red with a
// descendant alive after the runner exited, because the watchdog's budget was
// below the worst case of the cleanup it supervises. A scenario test cannot
// falsify that on an idle machine, since the real path finishes in about one
// grace; the arithmetic can be falsified directly, and this is where.
const GRACES = [1, 100, 250, 251, 300, 1_000, 20_000]

for (const grace of GRACES) {
  const budget = settleWatchdogMs(grace, 250)
  assert.ok(
    budget > grace * SUPERVISED_SETTLE_PHASES,
    `a ${grace}ms grace must budget more than its ${SUPERVISED_SETTLE_PHASES} supervised ` +
      `phases, got ${budget}`,
  )
}

// The exact shape that failed. Two graces plus a fixed margin is below three
// graces for every grace above that margin, which is every real one: the
// default is 20 seconds and the tests use hundreds of milliseconds.
for (const grace of GRACES.filter(value => value > 250)) {
  assert.ok(
    settleWatchdogMs(grace, 250) > grace * 2 + 250,
    `the budget for a ${grace}ms grace must exceed the two-grace formula it replaced`,
  )
}

// The defect this module was changed for (bc#8977). The margin covers costs
// that do not scale with the kill grace, so the margin must not scale away
// below them. The shape that failed was a margin of `max(receiptGrace,
// killGrace)`: at a 100 ms grace it was 250 ms, and one `ps` fork on a loaded
// runner spends that on its own.
for (const grace of GRACES) {
  const margin = settleWatchdogMs(grace, 250) - grace * SUPERVISED_SETTLE_PHASES
  assert.ok(
    margin >= SETTLE_FIXED_COST_FLOOR_MS,
    `a ${grace}ms grace must keep at least the fixed-cost floor as margin, got ${margin}`,
  )
}

// The property, not one instance of it: the margin may not shrink as the grace
// shrinks. A formula that scales the whole margin fails here at every step
// down.
{
  const margins = GRACES.map(grace => settleWatchdogMs(grace, 250) - grace * SUPERVISED_SETTLE_PHASES)
  for (let index = 1; index < margins.length; index += 1) {
    assert.ok(
      margins[index]! >= margins[index - 1]!,
      `margin fell from ${margins[index - 1]} to ${margins[index]} as the grace grew`,
    )
  }
  assert.equal(
    margins[0],
    SETTLE_FIXED_COST_FLOOR_MS,
    "the smallest grace must get exactly the floor, not less",
  )
}

// The floor is a composition of measured costs, not a number someone liked.
// One `ps` stall and one poll tick may land in each supervised phase.
assert.equal(
  SETTLE_FIXED_COST_FLOOR_MS,
  SUPERVISED_SETTLE_PHASES * (PS_STALL_ALLOWANCE_MS + SETTLE_POLL_GRANULARITY_MS),
  "the floor must stay derived from its per-phase costs",
)

// This budget supersedes bc#8919's rather than sitting beside it: it is never
// smaller, so nothing that fitted before stops fitting.
for (const grace of GRACES) {
  for (const receipt of [1, 250, 5_000]) {
    assert.ok(
      settleWatchdogMs(grace, receipt)
        >= grace * SUPERVISED_SETTLE_PHASES + Math.max(receipt, grace),
      `the budget for grace ${grace} and receipt ${receipt} must not fall below the one it replaces`,
    )
  }
}

// A receipt grace larger than the kill grace is not discarded, because the
// watchdog also supervises the receipt wait that follows an empty probe.
assert.ok(
  settleWatchdogMs(10, 5_000) >= 5_000,
  "a receipt grace larger than the kill grace must still fit inside the budget",
)

// The empty-probe branch, which is the part of bc#8912 that cannot be reached
// deterministically from a scenario: it needs a settlement that times out at
// the same moment the group is already gone. The decision itself is testable,
// so it is tested here rather than asserted from the code that calls it.
//
// A descendant reparented before the first sample is in neither the process
// group nor the ancestry walk, so the probe reports nothing alive while the
// process is running. Reading that as a clean settlement is the defect; the
// classifier must separate it from the case where cleanup was watched.
assert.equal(
  classifySettlement([], 0, []),
  "unobserved",
  "an empty probe with nothing ever sampled is an absent observation, not a clean settlement",
)
assert.equal(
  classifySettlement([], 3, []),
  "settled",
  "an empty probe after sampling descendants is cleanup observed end to end",
)
assert.equal(
  classifySettlement([4242], 0, []),
  "leaked",
  "a named survivor outranks any question about what was observed",
)
assert.equal(
  classifySettlement([4242], 5, []),
  "leaked",
  "a named survivor is a leak whether or not the sampler saw others",
)
// A timed-out process-table read leaves the probe empty for lack of data. That
// must not collapse into either empty-probe verdict (bc#8981).
assert.equal(
  classifySettlement([], 3, ["ps timed out after 800ms"]),
  "unmeasured",
  "an empty probe behind an unmeasured read is missing data, not a clean settlement",
)
assert.equal(
  classifySettlement([4242], 3, ["ps timed out after 800ms"]),
  "leaked",
  "a named survivor still outranks an unmeasured read",
)
for (const grace of [100, 300, 20_000]) {
  const readTimeout = processTableReadTimeoutMs(grace)
  assert.ok(readTimeout >= grace, "the read bound scales with the kill grace")
  assert.ok(
    readTimeout <= settleWatchdogMs(grace, 250) - grace * SUPERVISED_SETTLE_PHASES,
    `one read at its bound must fit the watchdog margin at a ${grace}ms grace`,
  )
}

console.log("test-settle-policy: OK")
