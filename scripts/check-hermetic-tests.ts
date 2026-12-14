#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Refuses a unit test that reads live state without saying so.
//
// The class this exists for: a test whose verdict is decided by something
// outside the repository — this machine's worktrees, its disk, the network —
// goes red as the world changes, on a number that has nothing to do with the
// change under review. It reddened main for three hours in September 2026.
//
// The check is a census in both directions, because the failure mode is
// silence. A tool that reads live state and is NOT acknowledged is the original
// defect. An acknowledgement that names a tool which no longer reads live state
// is the same defect one release later, reading as a considered decision.

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

import { ACKNOWLEDGED_LIVE_TOOLS } from "./lib/debugger-budget-live-tools.ts"
import { liveStateTools, loadDebuggerToolSurface } from "./lib/debugger-tool-surface.ts"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")

export interface HermeticVerdict {
  errors: string[]
  toolCount: number
  liveCount: number
}

export function judgeHermeticTests(
  live: readonly string[],
  acknowledged: readonly string[],
  surfaceProblems: readonly { detail: string }[],
  toolCount: number,
): HermeticVerdict {
  const errors = surfaceProblems.map((problem) => problem.detail)
  const acknowledgedSet = new Set(acknowledged)
  const liveSet = new Set(live)
  for (const tool of live) {
    if (!acknowledgedSet.has(tool)) {
      errors.push(
        `${tool} answers from live state and the response-budget sweep calls it, but ` +
          "ACKNOWLEDGED_LIVE_TOOLS does not name it. Either pin what it reads, or add it there " +
          "with a reason in scripts/config/live-state-tools.json.",
      )
    }
  }
  for (const tool of acknowledged) {
    if (!liveSet.has(tool)) {
      errors.push(
        `${tool} is acknowledged as live but is not classified live-host. A stale ` +
          "acknowledgement reads as a decision while deciding nothing; remove it.",
      )
    }
  }
  return { errors, toolCount, liveCount: live.length }
}

function main(): void {
  const surface = loadDebuggerToolSurface(repoRoot)
  const live = liveStateTools(surface)
  const verdict = judgeHermeticTests(
    live,
    ACKNOWLEDGED_LIVE_TOOLS,
    surface.problems,
    surface.tools.length,
  )
  // Always report the shape, never just the boolean: "0 problems" over a
  // surface this parsed nothing out of is the reading this check must not give.
  console.log(
    `check-hermetic-tests: ${verdict.toolCount} served tools, ${verdict.liveCount} live-state, ` +
      `${verdict.errors.length} problem(s)`,
  )
  if (verdict.errors.length > 0) {
    for (const error of verdict.errors) console.error(`  - ${error}`)
    process.exit(1)
  }
}

if (process.argv[1] !== undefined && fs.existsSync(process.argv[1])) {
  const invoked = path.resolve(process.argv[1])
  if (invoked === path.resolve(fileURLToPath(import.meta.url))) main()
}
