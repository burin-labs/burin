// How far `green` has fallen behind main, the verdict release-chain-watch.yml
// reports. Lag is how long the oldest main commit not on green has waited. The
// time since green last moved is not lag: a quiet main leaves green still and
// healthy, and that reading opened two false alarms on 2026-11-04.

/**
 * Fired when the oldest waiting commit has waited this long. A checkpoint starts
 * about hourly and one failed checkpoint plus its fix took 3.1 hours on
 * 2026-11-05, so past four hours more than one cycle has been lost. Over
 * 2026-10-21 to 2026-11-05, 22 of 173 green moves followed a lag at least this long.
 */
export const GREEN_LAG_LIMIT_HOURS = 4

export interface GreenCheckpointAttempt {
  sha: string
  url: string
  /** "running", or the finished run's conclusion. */
  outcome: string
  /** Failed job names, each with its first failed step when GitHub recorded one. */
  failedJobs: string[]
}

export interface GreenLagFacts {
  now: Date
  greenSha: string
  greenAdvancedAt: string
  mainSha: string
  /** How main relates to green; only a fast-forward or a match is expected. */
  relation: string
  waitingCommits: number
  oldestWaitingAt: string | null
  /** Newest first. */
  checkpoints: GreenCheckpointAttempt[]
}

export type GreenLagVerdict =
  | { state: "healthy"; lagHours: number; summary: string }
  | { state: "stale"; lagHours: number; summary: string; body: string }
  | { state: "unknown"; summary: string; body: string }

const short = (sha: string) => sha.slice(0, 10)

export function unknownVerdict(reason: string): GreenLagVerdict {
  return {
    state: "unknown",
    summary: `green's lag is unknown: ${reason}`,
    body: `This is not a healthy reading. The watch could not tell how far green is behind main, and releases tag only a commit on green.\n\n${reason}`,
  }
}

function checkpointLines(checkpoints: GreenCheckpointAttempt[]): string[] {
  if (checkpoints.length === 0) return ["No checkpoint has run since green last moved. Read the latest Green checkpoint run to see why none started."]
  const lines: string[] = []
  for (const run of checkpoints) {
    lines.push(`- ${short(run.sha)}: ${run.outcome} ${run.url}`)
    if (run.outcome === "running" || run.outcome === "success") continue
    if (run.failedJobs.length === 0) lines.push("  - No failed job was recorded.")
    for (const job of run.failedJobs) lines.push(`  - Failed: ${job}`)
  }
  return lines
}

export function assessGreenLag(facts: GreenLagFacts): GreenLagVerdict {
  if (facts.relation === "identical" || facts.relation === "behind") {
    return { state: "healthy", lagHours: 0, summary: `green ${short(facts.greenSha)} has every commit on main` }
  }
  if (facts.relation !== "ahead") {
    return unknownVerdict(`main ${short(facts.mainSha)} is ${facts.relation || "unreadable"} against green ${short(facts.greenSha)}, where only a fast-forward is expected.`)
  }
  const waitingSince = Date.parse(facts.oldestWaitingAt ?? "")
  if (!Number.isFinite(waitingSince) || facts.waitingCommits <= 0) {
    return unknownVerdict(`main is ahead of green ${short(facts.greenSha)}, but the oldest waiting commit could not be read.`)
  }
  const lagHours = (facts.now.getTime() - waitingSince) / 3_600_000
  const reading = `${facts.waitingCommits} main commit(s) are not on green ${short(facts.greenSha)}; the oldest has waited ${lagHours.toFixed(1)} hours`
  if (lagHours < GREEN_LAG_LIMIT_HOURS) return { state: "healthy", lagHours, summary: `${reading} (limit ${GREEN_LAG_LIMIT_HOURS})` }
  return {
    state: "stale",
    lagHours,
    summary: `${reading} (limit ${GREEN_LAG_LIMIT_HOURS})`,
    body: [
      `${reading}, past the ${GREEN_LAG_LIMIT_HOURS} hour limit. Green last moved at ${facts.greenAdvancedAt}. Releases tag only a commit on green, so no version bump can ship until it moves.`,
      "",
      "Checkpoints since green last moved, newest first:",
      "",
      ...checkpointLines(facts.checkpoints),
    ].join("\n"),
  }
}
