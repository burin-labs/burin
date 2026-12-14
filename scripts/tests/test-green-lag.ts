// The stale-green verdict: lag decides, a quiet main is not an alarm, and an
// unreadable state never reads as healthy.

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { load } from "js-yaml"
import { assessGreenLag, GREEN_LAG_LIMIT_HOURS, type GreenLagFacts } from "../lib/green-lag.ts"

const now = new Date("2026-11-04T20:00:00Z")
const hoursAgo = (hours: number) => new Date(now.getTime() - hours * 3_600_000).toISOString()
const facts = (over: Partial<GreenLagFacts>): GreenLagFacts => ({
  now,
  greenSha: "a".repeat(40),
  greenAdvancedAt: hoursAgo(1),
  mainSha: "b".repeat(40),
  relation: "ahead",
  waitingCommits: 3,
  oldestWaitingAt: hoursAgo(1),
  checkpoints: [],
  ...over,
})

test("a green that has not moved for hours is healthy while main has nothing waiting", () => {
  const verdict = assessGreenLag(facts({ relation: "identical", waitingCommits: 0, oldestWaitingAt: null, greenAdvancedAt: hoursAgo(30) }))
  assert.equal(verdict.state, "healthy")
})

test("the limit decides on the oldest waiting commit, not on when green last moved", () => {
  const under = assessGreenLag(facts({ greenAdvancedAt: hoursAgo(30), oldestWaitingAt: hoursAgo(GREEN_LAG_LIMIT_HOURS - 0.1) }))
  assert.equal(under.state, "healthy")
  const over = assessGreenLag(facts({ greenAdvancedAt: hoursAgo(0.5), oldestWaitingAt: hoursAgo(GREEN_LAG_LIMIT_HOURS) }))
  assert.equal(over.state, "stale")
})

test("a stale verdict names the failing checkpoint job", () => {
  const verdict = assessGreenLag(facts({
    oldestWaitingAt: hoursAgo(6),
    checkpoints: [
      { sha: "c".repeat(40), url: "https://example.test/running", outcome: "running", failedJobs: [] },
      { sha: "d".repeat(40), url: "https://example.test/red", outcome: "failure", failedJobs: ["Repository policies (Repository policy checks)"] },
    ],
  }))
  assert.equal(verdict.state, "stale")
  assert.ok(verdict.state === "stale" && verdict.body.includes("Failed: Repository policies (Repository policy checks)"))
})

test("a stale verdict with no checkpoint says none ran", () => {
  const verdict = assessGreenLag(facts({ oldestWaitingAt: hoursAgo(6) }))
  assert.ok(verdict.state === "stale" && verdict.body.includes("No checkpoint has run"))
})

test("anything but a readable fast-forward is unknown, never healthy", () => {
  assert.equal(assessGreenLag(facts({ relation: "diverged" })).state, "unknown")
  assert.equal(assessGreenLag(facts({ relation: "" })).state, "unknown")
  assert.equal(assessGreenLag(facts({ oldestWaitingAt: null })).state, "unknown")
  assert.equal(assessGreenLag(facts({ oldestWaitingAt: "not a date" })).state, "unknown")
  assert.equal(assessGreenLag(facts({ waitingCommits: 0 })).state, "unknown")
})

/** Runs the workflow's real report step against a stand-in `gh`; returns its exit code and every gh call. */
function report(state: string, openTitle: string): { status: number | null; calls: string[] } {
  const workflow = load(readFileSync(".github/workflows/release-chain-watch.yml", "utf8")) as {
    jobs: { "green-age": { steps: { name?: string; env?: Record<string, string>; run?: string }[] } }
  }
  const step = workflow.jobs["green-age"].steps.find(item => item.name === "Report through one issue per stall")!
  const dir = mkdtempSync(join(tmpdir(), "green-lag-report-"))
  try {
    const log = join(dir, "calls")
    writeFileSync(log, "")
    writeFileSync(join(dir, "gh"), `#!/bin/bash\necho "$1 $2 \${TITLE:-}\${4:-}" >> "${log}"\nif [ "$2" = list ] && [ "$TITLE" = "${openTitle}" ]; then echo 7; fi\n`)
    chmodSync(join(dir, "gh"), 0o755)
    const run = spawnSync("bash", ["-e", "-o", "pipefail", "-c", step.run!], {
      encoding: "utf8",
      env: { PATH: `${dir}:${process.env.PATH}`, RUNNER_TEMP: dir, STATE: state, SUMMARY: "reading",
        STALE_TITLE: step.env!.STALE_TITLE, UNKNOWN_TITLE: step.env!.UNKNOWN_TITLE },
    })
    return { status: run.status, calls: readFileSync(log, "utf8").trim().split("\n").filter(line => !line.startsWith("issue list")) }
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

test("a measuring step that reported nothing files the unknown issue and goes red", () => {
  const { status, calls } = report("", "")
  assert.equal(status, 1)
  assert.deepEqual(calls, ["issue create green's lag could not be measured"])
})

test("an unknown reading leaves an open stale issue open", () => {
  const { status, calls } = report("unknown", "green is behind main")
  assert.equal(status, 1)
  assert.ok(!calls.some(call => call.startsWith("issue close")))
})

test("a stale reading goes red and opens one issue", () => {
  const { status, calls } = report("stale", "")
  assert.equal(status, 1)
  assert.deepEqual(calls, ["issue create green is behind main"])
})

test("a healthy reading closes the open alarm and stays green", () => {
  const { status, calls } = report("healthy", "green is behind main")
  assert.equal(status, 0)
  assert.equal(calls.length, 1)
  assert.ok(calls[0]?.startsWith("issue close"))
})
