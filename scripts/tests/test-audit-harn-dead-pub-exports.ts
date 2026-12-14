#!/usr/bin/env node

import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import process from "node:process"
import { spawnSync } from "node:child_process"
import { fileURLToPath } from "node:url"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const script = path.join(repoRoot, "scripts", "audit-harn-dead-pub-exports.ts")

function assert(condition: boolean, message: string): void {
  if (!condition) {
    throw new Error(message)
  }
}

interface RefCounts {
  prodHarn: number
  testHarn: number
  rust: number
  swift: number
  json: number
}

interface Entry {
  name: string
  classification: string
  exemptLabel: string | null
  refs: RefCounts
}

interface Report {
  advisory: boolean
  summary: { total: number; live: number; testOnly: number; dead: number; exempt: number }
  dead: Entry[]
  testOnly: Entry[]
  exempt: Entry[]
  live: Entry[]
}

function run(libDir: string, scanRoot: string): { status: number; report: Report } {
  const result = spawnSync(
    process.execPath,
    [
      "--experimental-strip-types",
      "--no-warnings",
      script,
      "--json",
      "--lib-dir",
      libDir,
      "--scan-root",
      scanRoot,
    ],
    { cwd: repoRoot, encoding: "utf8" },
  )
  const status = result.status ?? 1
  const report = JSON.parse(result.stdout) as Report
  return { status, report }
}

function classificationOf(report: Report, name: string): string | undefined {
  for (const bucket of [report.dead, report.testOnly, report.exempt, report.live]) {
    const hit = bucket.find((entry) => entry.name === name)
    if (hit) {
      return hit.classification
    }
  }
  return undefined
}

function main(): void {
  const root = mkdtempSync(path.join(tmpdir(), "harn-dead-pub-"))
  try {
    // Fixture tree mirroring the real repo's bucket-defining path segments:
    //   lib/        — pub fns we index and classify
    //   prod/       — a production (non-test) .harn consumer
    //   pipeline-tests/ — test-only .harn references
    const libDir = path.join(root, "lib")
    const prodDir = path.join(root, "prod")
    const testDir = path.join(root, "pipeline-tests")
    mkdirSync(libDir)
    mkdirSync(prodDir)
    mkdirSync(testDir)

    // (a) dead pub fn — referenced nowhere.
    // (b) live pub fn — referenced by a production consumer file.
    // (c) test-only pub fn — referenced only under pipeline-tests/.
    // (d) exempt host_* pub fn — unreferenced, must land in EXEMPT not DEAD.
    // Plus a decoy longer name to prove word-boundary matching (dead_one must
    // NOT be counted as live via dead_one_helper).
    writeFileSync(
      path.join(libDir, "lib.harn"),
      [
        "pub fn dead_one() { 1 }",
        "pub fn live_one() { 2 }",
        "pub fn test_only_one() { 3 }",
        "pub fn host_unused() { 4 }",
        "pub fn dead_one_helper() { 5 }",
        "// pub fn commented_out_one() { 6 }",
        "pub fn slash_star_victim() { 7 }",
        "",
      ].join("\n"),
    )

    // Production consumer references live_one and dead_one_helper (a different
    // token than dead_one). No reference to dead_one itself.
    writeFileSync(
      path.join(prodDir, "consumer.harn"),
      [
        "fn use_it() {",
        "  live_one()",
        "  dead_one_helper()",
        "}",
        // Regression guard for the comment-scanner swallow bug: a string literal
        // holding an UNTERMINATED `/*` must not open a phantom block comment that
        // hides the reference on the NEXT line. With the bug, slash_star_victim
        // was swallowed and misclassified DEAD (a false DEAD => broken removal).
        "fn uses_victim() {",
        '  const note = "see /* the marker"',
        "  slash_star_victim()",
        "}",
        "",
      ].join("\n"),
    )

    // Test-only consumer references test_only_one (and, in a comment, dead_one
    // — which must be ignored).
    writeFileSync(
      path.join(testDir, "test_x.harn"),
      ["fn t() {", "  // dead_one should not count from a comment", "  test_only_one()", "}", ""].join(
        "\n",
      ),
    )

    const { status, report } = run(libDir, root)

    assert(status === 0, `advisory guard must always exit 0, got ${status}`)
    assert(report.advisory === true, "report is flagged advisory")

    assert(classificationOf(report, "dead_one") === "DEAD", "dead_one must be DEAD")
    assert(classificationOf(report, "live_one") === "LIVE", "live_one must be LIVE")
    assert(
      classificationOf(report, "test_only_one") === "TEST_ONLY",
      "test_only_one must be TEST_ONLY",
    )
    assert(
      classificationOf(report, "host_unused") === "EXEMPT",
      "unreferenced host_* must be EXEMPT, never DEAD",
    )
    // Word-boundary: dead_one_helper is live (referenced), and its presence
    // must not have leaked a reference onto dead_one.
    assert(
      classificationOf(report, "dead_one_helper") === "LIVE",
      "dead_one_helper must be LIVE",
    )
    // Commented-out def must never be indexed at all.
    assert(
      classificationOf(report, "commented_out_one") === undefined,
      "commented-out pub fn def must not be indexed",
    )
    // Swallow-bug regression: a reference on the line after a string with an
    // unterminated `/*` must still count (fn stays LIVE, never a false DEAD).
    assert(
      classificationOf(report, "slash_star_victim") === "LIVE",
      "slash_star_victim must be LIVE — a `/*` inside a string must not swallow the next line's reference",
    )

    const dead = report.dead.find((entry) => entry.name === "dead_one")
    assert(dead !== undefined, "dead_one present in dead list")
    assert(
      dead !== undefined &&
        dead.refs.prodHarn === 0 &&
        dead.refs.testHarn === 0 &&
        dead.refs.rust === 0 &&
        dead.refs.swift === 0 &&
        dead.refs.json === 0,
      "dead_one has zero references across every bucket",
    )

    assert(report.summary.total === 6, `expected 6 indexed pub fns, got ${report.summary.total}`)
    assert(report.summary.dead === 1, `expected 1 DEAD, got ${report.summary.dead}`)
    assert(report.summary.testOnly === 1, `expected 1 TEST_ONLY, got ${report.summary.testOnly}`)
    assert(report.summary.exempt === 1, `expected 1 EXEMPT, got ${report.summary.exempt}`)
    assert(report.summary.live === 3, `expected 3 LIVE, got ${report.summary.live}`)

    process.stdout.write("harn dead pub-fn export audit tests passed\n")
  } finally {
    rmSync(root, { force: true, recursive: true })
  }
}

try {
  main()
} catch (error) {
  const message = error instanceof Error ? error.stack ?? error.message : String(error)
  process.stderr.write(`${message}\n`)
  process.exit(1)
}
