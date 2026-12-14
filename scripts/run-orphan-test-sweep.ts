#!/usr/bin/env node

// Run every test the coverage baseline says is safe but absent from PR CI.
//
// ci-test-script-coverage-baseline.json is the work list. Orphan files run
// directly, payable suites run through their package command, and only the uncovered
// files of partially-wired suites run. Typed blocked and intentionally-unwired
// rows cannot enter this driver by accident.
//
// Wiring a target into the PR path removes its baseline row and therefore its
// nightly target: one source of truth, no double bookkeeping.
//
// A red suite here is the honest signal that a test rotted while unwatched:
// fix it or delete it, never re-baseline it into silence. When this sweep was
// introduced, 80 of 262 files under scripts/tests had been dark for weeks; the
// first runs of this driver are what pays that debt down.

import { execFileSync } from "node:child_process"
import path from "node:path"
import process from "node:process"

import { requireEvidence } from "./lib/gate-evidence.ts"
import {
  COVERAGE_BASELINE_PATH,
  readTestCoverageInventory,
  sweepTargets,
  unwiredOwnersOf,
  type SweepTarget,
} from "./lib/ci-test-coverage.ts"

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..")

// A single orphan suite that hangs must not eat the whole sweep's budget.
const PER_SUITE_TIMEOUT_MS = 180_000

function commandFor(file: string): string[] {
  if (file.endsWith(".harn")) {
    return [path.join(ROOT, "scripts", "harnw"), "test", file]
  }
  if (file.endsWith(".sh")) {
    return ["bash", file]
  }
  return [process.execPath, "--experimental-strip-types", "--no-warnings", file]
}

function commandForTarget(target: SweepTarget): string[] {
  return target.kind === "package-script" ? ["pnpm", "run", target.name] : commandFor(target.name)
}

function flag(name: string): string | undefined {
  const i = process.argv.indexOf(name)
  return i === -1 ? undefined : process.argv[i + 1]
}

function stagedFiles(): string[] | null {
  const index = process.argv.indexOf("--check-staged")
  return index === -1 ? null : process.argv.slice(index + 1)
}

function main(): void {
  const baselinePath = flag("--baseline") ?? path.join(ROOT, COVERAGE_BASELINE_PATH)
  const inventory = readTestCoverageInventory(ROOT, baselinePath)
  const staged = stagedFiles()
  if (staged !== null) {
    const violations = staged.flatMap((file) => {
      const relative = path.relative(ROOT, path.resolve(file)).replaceAll("\\", "/")
      return unwiredOwnersOf(relative, inventory).map((owner) => ({ file: relative, owner }))
    })
    for (const { file, owner } of violations) {
      process.stderr.write(
        `${file} belongs to ${owner}, which has no PR-path test coverage. Wire the suite in this change ` +
          `and remove its baseline row before extending the uncovered test file.\n`,
      )
    }
    if (violations.length > 0) process.exit(1)
    return
  }

  const targets = sweepTargets(inventory)
  requireEvidence(targets.length, "run-orphan-test-sweep", `runnable entries in ${baselinePath}`)

  const failures: { file: string; detail: string }[] = []
  let ran = 0
  for (const target of targets) {
    ran += 1
    const label = target.kind === "package-script" ? target.name : `${target.name} (${target.owner})`
    process.stdout.write(`[${ran}/${targets.length}] ${label}\n`)
    try {
      const argv = commandForTarget(target)
      execFileSync(argv[0], argv.slice(1), {
        cwd: ROOT,
        stdio: ["ignore", "pipe", "pipe"],
        timeout: PER_SUITE_TIMEOUT_MS,
        maxBuffer: 16 * 1024 * 1024,
      })
    } catch (error) {
      const err = error as { stdout?: Buffer; stderr?: Buffer; message?: string }
      const tail = `${err.stdout ?? ""}${err.stderr ?? ""}`.split("\n").slice(-12).join("\n")
      failures.push({ file: label, detail: tail || (err.message ?? "unknown failure") })
      process.stdout.write(`  FAIL ${label}\n`)
    }
  }

  process.stdout.write(`\nuncovered-test-sweep: ${ran} target(s) run, ${failures.length} failed\n`)
  for (const failure of failures) {
    process.stderr.write(`\nFAILED ${failure.file}\n${failure.detail}\n`)
  }
  if (failures.length > 0) {
    process.stderr.write(
      `\n${failures.length} uncovered target(s) are red. Fix or remove the failing test. If its environment ` +
        `is unavailable in CI, record that specific typed blocker instead of leaving the nightly job red.\n`,
    )
    process.exit(1)
  }
}

try {
  main()
} catch (error) {
  process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`)
  process.exit(2)
}
