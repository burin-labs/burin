/**
 * GitHub Actions wire vocabulary. Unknown values are unanswered observations.
 * Wire reference: https://cli.github.com/manual/gh_run_list
 */
export const ACTIONS_ACTIVE_RUN_STATUSES = [
  "queued", "in_progress", "waiting", "requested", "pending", "action_required",
] as const

export const ACTIONS_CHECK_CONCLUSIONS = [
  "success", "failure", "cancelled", "skipped", "timed_out", "neutral", "action_required", "stale",
] as const

export const ACTIONS_RUN_STATUSES = [...ACTIONS_ACTIVE_RUN_STATUSES, "completed"] as const
export const ACTIONS_RUN_CONCLUSIONS = [...ACTIONS_CHECK_CONCLUSIONS, "startup_failure"] as const

export type ActionsRunStatus = typeof ACTIONS_RUN_STATUSES[number]
export type ActionsRunConclusion = typeof ACTIONS_RUN_CONCLUSIONS[number]
export type ActionsCheckConclusion = typeof ACTIONS_CHECK_CONCLUSIONS[number]

// A startup failure is a failed workflow before it can supply job evidence.
// Keep its ownership unjudged until evidence is available, never infer a pass.
export const ACTIONS_FAILED_RUN_CONCLUSIONS = [
  "failure", "timed_out", "startup_failure",
] as const satisfies readonly ActionsRunConclusion[]

// Other terminal workflow outcomes supply no measured answer for main.
export const ACTIONS_ANSWERED_RUN_CONCLUSIONS = [
  "success", ...ACTIONS_FAILED_RUN_CONCLUSIONS,
] as const satisfies readonly ActionsRunConclusion[]

export function answeredActionsRunConclusion(value: unknown): boolean {
  return typeof value === "string" && (ACTIONS_ANSWERED_RUN_CONCLUSIONS as readonly string[]).includes(value)
}

export const ACTIONS_MEASURED_JOB_CONCLUSIONS = ACTIONS_ANSWERED_RUN_CONCLUSIONS
  .filter(value => value !== "startup_failure")
// Skipped siblings can coexist with measured jobs, but cannot answer alone.
export const ACTIONS_TERMINAL_JOB_CONCLUSIONS = [...ACTIONS_MEASURED_JOB_CONCLUSIONS, "skipped"] as const

export function measuredActionsJobConclusion(value: unknown): boolean {
  return typeof value === "string" && (ACTIONS_MEASURED_JOB_CONCLUSIONS as readonly string[]).includes(value)
}

export function terminalActionsJobConclusion(value: unknown): boolean {
  return typeof value === "string" && (ACTIONS_TERMINAL_JOB_CONCLUSIONS as readonly string[]).includes(value)
}

export function failedActionsRunConclusion(value: unknown): boolean {
  return typeof value === "string" && (ACTIONS_FAILED_RUN_CONCLUSIONS as readonly string[]).includes(value)
}

// The shell observer consumes this mechanical projection of the same owner.
if (import.meta.url === `file://${process.argv[1]}`) {
  process.stdout.write(JSON.stringify({
    runStatuses: ACTIONS_RUN_STATUSES,
    runConclusions: ACTIONS_RUN_CONCLUSIONS,
    checkConclusions: ACTIONS_CHECK_CONCLUSIONS,
    failedRunConclusions: ACTIONS_FAILED_RUN_CONCLUSIONS,
    answeredRunConclusions: ACTIONS_ANSWERED_RUN_CONCLUSIONS,
    measuredJobConclusions: ACTIONS_MEASURED_JOB_CONCLUSIONS,
    terminalJobConclusions: ACTIONS_TERMINAL_JOB_CONCLUSIONS,
  }))
}
