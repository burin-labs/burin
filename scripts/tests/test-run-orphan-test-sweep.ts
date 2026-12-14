#!/usr/bin/env node

import { spawnSync } from "node:child_process"
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import process from "node:process"

const SCRIPTS = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..")

type Entry = Record<string, unknown>
type Fixture = {
  scripts: Record<string, string>
  unwired?: Record<string, Entry>
  orphanFiles?: Record<string, string>
  files?: Record<string, string>
}

let failures = 0

function run(fixture: Fixture, args: string[] = []): { code: number; out: string } {
  const root = mkdtempSync(path.join(tmpdir(), "uncovered-sweep-"))
  try {
    mkdirSync(path.join(root, "scripts", "config"), { recursive: true })
    mkdirSync(path.join(root, "scripts", "lib"), { recursive: true })
    writeFileSync(path.join(root, "package.json"), JSON.stringify({ scripts: fixture.scripts }))
    writeFileSync(
      path.join(root, "scripts", "config", "ci-test-script-coverage-baseline.json"),
      JSON.stringify({ schemaVersion: 2, unwired: fixture.unwired ?? {}, orphanFiles: fixture.orphanFiles ?? {} }),
    )
    for (const [relative, contents] of Object.entries(fixture.files ?? {})) {
      mkdirSync(path.dirname(path.join(root, relative)), { recursive: true })
      writeFileSync(path.join(root, relative), contents)
    }
    // `config/gate-read-scope.json` comes along because the coverage library
    // reads its baseline path out of it: the sweep is not a runnable copy of
    // itself without the declaration it resolves its inputs from.
    for (
      const file of [
        "run-orphan-test-sweep.ts",
        "lib/ci-test-coverage.ts",
        "lib/ci-reuse-guard.ts",
        "lib/gate-evidence.ts",
        "lib/package-scripts.ts",
        "lib/workflow-guard.ts",
        "config/gate-read-scope.json",
      ]
    ) {
      writeFileSync(path.join(root, "scripts", file), readFileSync(path.join(SCRIPTS, file), "utf8"))
    }
    const result = spawnSync(
      process.execPath,
      ["--experimental-strip-types", "--no-warnings", path.join(root, "scripts", "run-orphan-test-sweep.ts"), ...args],
      { cwd: root, encoding: "utf8" },
    )
    return { code: result.status ?? -1, out: `${result.stdout}${result.stderr}` }
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
}

function check(label: string, condition: boolean, detail = ""): void {
  if (condition) {
    process.stdout.write(`ok - ${label}\n`)
    return
  }
  failures += 1
  process.stderr.write(`not ok - ${label}${detail ? `\n    ${detail}` : ""}\n`)
}

const pass = "process.exit(0)\n"
const fail = "process.exit(7)\n"

{
  const { code, out } = run({
    scripts: { "test:script:payable": "node scripts/tests/fail.mjs" },
    unwired: { "test:script:payable": { status: "payable", consequence: "determinism", reason: "fixture" } },
    files: { "scripts/tests/fail.mjs": fail },
  })
  check("a payable suite runs even when orphanFiles is empty", code === 1, out)
  check("the failure names the package suite", out.includes("test:script:payable"), out)
}

{
  const { code, out } = run({
    scripts: {
      "test:script:payable": "node scripts/tests/pass.mjs",
      "test:script:blocked": "node scripts/tests/fail.mjs",
      "test:script:live": "node scripts/tests/fail.mjs",
      "test:script:elsewhere": "node scripts/tests/fail.mjs",
    },
    unwired: {
      "test:script:payable": { status: "payable", consequence: "determinism", reason: "fixture" },
      "test:script:blocked": { status: "blocked", cause: "rotted-fixture", reason: "fixture" },
      "test:script:live": { status: "intentionally-unwired", cause: "provider-spend", reason: "fixture" },
      "test:script:elsewhere": { status: "wired-elsewhere", wiredBy: "fixture", reason: "fixture" },
    },
    files: { "scripts/tests/pass.mjs": pass, "scripts/tests/fail.mjs": fail },
  })
  check("only runnable typed dispositions enter the sweep", code === 0, out)
  check("the sweep reports exactly one runnable target", out.includes("1 target(s) run"), out)
}

{
  const { code, out } = run({
    scripts: {
      "test:script:partial": "node scripts/tests/covered-fail.mjs && node scripts/tests/dark-pass.mjs",
    },
    unwired: {
      "test:script:partial": {
        status: "partially-wired",
        consequence: "verdict-integrity",
        uncoveredFiles: ["scripts/tests/dark-pass.mjs"],
        reason: "fixture",
      },
    },
    files: { "scripts/tests/covered-fail.mjs": fail, "scripts/tests/dark-pass.mjs": pass },
  })
  check("a partially-wired suite runs only its uncovered files", code === 0, out)
  check("the partial target identifies its owning suite", out.includes("test:script:partial"), out)
}

{
  const { code, out } = run({
    scripts: {},
    orphanFiles: { "scripts/tests/orphan-fail.mjs": "fixture" },
    files: { "scripts/tests/orphan-fail.mjs": fail },
  })
  check("an orphan test file still runs and can fail the sweep", code === 1, out)
  check("the orphan failure names the file", out.includes("orphan-fail.mjs"), out)
}

{
  const fixture: Fixture = {
    scripts: {
      "test:script:payable": "node scripts/tests/payable.mjs",
      "test:script:live": "node scripts/tests/live.mjs",
      "test:script:partial": "node scripts/tests/covered.mjs && node scripts/tests/dark.mjs",
    },
    unwired: {
      "test:script:payable": { status: "payable", consequence: "determinism", reason: "fixture" },
      "test:script:live": { status: "intentionally-unwired", cause: "provider-spend", reason: "fixture" },
      "test:script:partial": {
        status: "partially-wired",
        consequence: "determinism",
        uncoveredFiles: ["scripts/tests/dark.mjs"],
        reason: "fixture",
      },
    },
    files: {
      "scripts/tests/payable.mjs": pass,
      "scripts/tests/live.mjs": pass,
      "scripts/tests/covered.mjs": pass,
      "scripts/tests/dark.mjs": pass,
    },
  }
  const payable = run(fixture, ["--check-staged", "scripts/tests/payable.mjs"])
  check("touching a payable suite fails at commit time", payable.code === 1, payable.out)
  check("the contact failure names the owning suite", payable.out.includes("test:script:payable"), payable.out)
  check("touching an intentionally-unwired live fixture is not misclassified", run(fixture, ["--check-staged", "scripts/tests/live.mjs"]).code === 0)
  check("touching the covered half of a partial suite passes", run(fixture, ["--check-staged", "scripts/tests/covered.mjs"]).code === 0)
  check("touching the dark half of a partial suite fails", run(fixture, ["--check-staged", "scripts/tests/dark.mjs"]).code === 1)
}

{
  const { code, out } = run({ scripts: {} })
  check("an empty scheduled work list fails rather than passing vacuously", code === 2, out)
  check("the vacuity failure names the missing evidence", out.includes("runnable entries"), out)
}

{
  const { code, out } = run({
    scripts: { "test:script:partial": "node scripts/tests/covered.mjs" },
    unwired: {
      "test:script:partial": {
        status: "partially-wired",
        consequence: "determinism",
        uncoveredFiles: [],
        reason: "fixture",
      },
    },
  })
  check("a partial row with no work fails instead of disappearing", code === 2, out)
  check("the malformed row is named", out.includes("test:script:partial"), out)
}

if (failures > 0) {
  process.stderr.write(`\n${failures} uncovered-sweep test(s) failed\n`)
  process.exit(1)
}
process.stdout.write("\nall uncovered-sweep tests passed\n")
