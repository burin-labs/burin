/**
 * How long the parallel-checks settlement watchdog may wait before it reports
 * the cleanup it supervises as timed out.
 *
 * This lives in its own module so the relationship it encodes can be asserted
 * directly. The defect it replaces (bc#8912) was arithmetic, not behaviour: a
 * budget of two kill graces plus a fixed 250 ms sat below the worst case of
 * the work it supervised, so the supervisor could decide first and the runner
 * exited while a descendant was still being killed. That is invisible to a
 * scenario test on an idle machine, because the real path finishes in about
 * one grace; only a loaded runner spends the graces in full.
 *
 * Settlement runs three bounded waits in sequence, each at most one kill
 * grace: the leader's process group has until its kill timer fires, then an
 * escaped descendant has a grace to honour SIGTERM, then it has a grace to die
 * on SIGKILL. The budget must exceed their sum.
 *
 * The margin on top covers what the phases themselves do not: a `ps`
 * subprocess per liveness sample, 20 ms poll granularity, and event-loop delay
 * under load. Those costs are fixed, so the margin has a floor that does not
 * scale with the grace (bc#8977). It also cannot fall below the receipt grace,
 * which the watchdog supervises too.
 */
export const SUPERVISED_SETTLE_PHASES = 3

/** Grace shared by CI process owners before an ignored stop becomes SIGKILL. */
export const DEFAULT_KILL_GRACE_MS = 20_000

/**
 * How long one `ps` read may add to a settlement phase.
 *
 * Periodic sampling no longer blocks the event loop (bc#8981), but settlement
 * still waits on reads: the final descendant sample when a leader closes, and
 * the survivor probe when the watchdog fires. This is the cost the margin
 * exists to cover, and it is the same cost whatever the kill grace is.
 *
 * Measured rather than chosen: 40 forks of the sampler's own `ps` invocation
 * on an idle Apple-silicon host gave p50 34 ms, p90 59 ms, max 84 ms. The
 * allowance is that maximum with headroom, because the case that matters is a
 * loaded hosted runner and no honest measurement of one was available here.
 * Re-measure before narrowing it.
 */
export const PS_STALL_ALLOWANCE_MS = 400

/** The poll granularity every settlement phase ends on. */
export const SETTLE_POLL_GRANULARITY_MS = 20

/**
 * The part of the budget that does not scale with the kill grace.
 *
 * One stall and one poll may land in each supervised phase, so the fixed cost
 * is per phase rather than per run.
 */
export const SETTLE_FIXED_COST_FLOOR_MS =
  SUPERVISED_SETTLE_PHASES * (PS_STALL_ALLOWANCE_MS + SETTLE_POLL_GRANULARITY_MS)

/**
 * The budget is the supervised phases plus a margin that is never smaller than
 * the fixed costs it exists to cover.
 *
 * bc#8919 made the margin `max(receiptGrace, killGrace)`, which scales with
 * the grace. The costs that margin covers do not scale: a `ps` fork and a poll
 * tick cost the same at a 100 ms grace as at a 20 s one. So the margin was
 * smallest exactly where those costs were the largest share of the budget, and
 * the 100 ms-grace cases got a 550 ms budget of which 250 ms was margin. One
 * `ps` fork on a loaded runner spends that, which is how a hosted runner
 * reported a survivor and exited 1 instead of 143 (bc#8977).
 *
 * Taking the maximum of all three terms rather than replacing any of them
 * means this budget is never smaller than the one it supersedes: at the 20 s
 * default the grace still dominates and nothing changes.
 */
export function settleWatchdogMs(killGraceMs: number, receiptGraceMs: number): number {
  return (
    killGraceMs * SUPERVISED_SETTLE_PHASES
    + Math.max(receiptGraceMs, killGraceMs, SETTLE_FIXED_COST_FLOOR_MS)
  )
}

/**
 * How long one process-table read may run before it is abandoned as
 * unmeasured.
 *
 * Without a bound, a hung `ps` wedged cleanup: the final descendant sample
 * never resolved, so neither the settlement nor the watchdog's survivor probe
 * could finish and the runner never exited. The bound scales with the kill
 * grace, so a long grace tolerates a proportionally slow machine, and never
 * falls below the fixed-cost floor, so a short test grace does not turn a
 * slow but working `ps` into a failure. A floor of twice the stall allowance
 * (800 ms) did exactly that: a 500 ms `ps` stall on a busy host timed out.
 * The bound equals the watchdog's margin (`max(killGrace, fixed-cost floor)`),
 * so one read that runs to the bound still fits inside the budget that
 * supervises it.
 */
export function processTableReadTimeoutMs(killGraceMs: number): number {
  return Math.max(killGraceMs, SETTLE_FIXED_COST_FLOOR_MS)
}

/**
 * What an elapsed settlement watchdog actually learned.
 *
 * An empty liveness probe means two different things and only one of them is
 * a clean settlement (bc#8912). The probe reports the leader's group members
 * plus the descendants the sampler managed to observe while an intermediate
 * parent still linked them. A descendant that left the group and was
 * reparented before the first sample is in neither set, so its absence from
 * the probe is not evidence of its death.
 *
 * `settled` is the case where cleanup was observed end to end. `unobserved`
 * is the case where nothing was ever sampled, so this run has no observation
 * to offer and says so rather than claiming a clean finish. `leaked` is the
 * case where named processes outlived cleanup. `unmeasured` is the case where
 * a process-table read the verdict depends on timed out, so an empty
 * probe is missing data rather than evidence that nothing survived (bc#8981).
 */
export type SettlementVerdict = "settled" | "unobserved" | "unmeasured" | "leaked"

export function classifySettlement(
  survivingPids: readonly number[],
  observedDescendants: number,
  unmeasuredReads: readonly string[],
): SettlementVerdict {
  if (survivingPids.length > 0) {
    return "leaked"
  }
  if (unmeasuredReads.length > 0) {
    return "unmeasured"
  }
  return observedDescendants > 0 ? "settled" : "unobserved"
}
