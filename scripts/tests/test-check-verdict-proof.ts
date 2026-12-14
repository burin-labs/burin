#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Unit tests for the verdict-proof gate (check-verdict-proof.ts).
//
// The gate kills the verdict-integrity ("vacuity") class at author time: a
// producer may not report a positive disposition on a path that did not verify
// the condition. Two detectors:
//   D1 — the `fail_open` affordance literal, baseline-frozen (ratchet).
//   D2 — a positive disposition sharing a dict with a boolean failure flag,
//        hard-fail with no baseline.
// These tests prove the gate BITES on the fabricated-positive fixture, stays
// GREEN on the fail-closed / proof-carrying fixture, and — mirroring the
// tracked-flag gate — that the committed tree is within baseline with zero D2.

import assert from "node:assert/strict"
import path from "node:path"
import process from "node:process"
import { readFileSync, mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { fileURLToPath } from "node:url"

import {
  countFailOpen,
  innermostGroup,
  topLevelOnly,
  findPositiveWithFailure,
  scan,
  diffD1,
  listLiveHarnFiles,
  loadBaseline,
  toRepoPath,
} from "../check-verdict-proof.ts"
import { stripComments } from "../check-tracked-flag-live-read.ts"
import { gateReadRoots } from "../lib/gate-evidence.ts"

const HERE = path.dirname(fileURLToPath(import.meta.url))
const RED_FIXTURE = path.join(HERE, "fixtures/verdict-proof/positive-under-error.harn.fixture")
const GREEN_FIXTURE = path.join(HERE, "fixtures/verdict-proof/proof-carrying.harn.fixture")

function fixtureCode(abs: string): string {
  return stripComments(readFileSync(abs, "utf8"))
}

let failures = 0
function check(name: string, fn: () => void): void {
  try {
    fn()
    console.log(`  ok  ${name}`)
  } catch (err) {
    failures += 1
    console.error(`FAIL  ${name}`)
    console.error(err instanceof Error ? err.message : String(err))
  }
}

// ---- D1: fail-open affordance literal counting ----

check("countFailOpen catches BOTH the knob and the return-marker spelling", () => {
  // `_` is a word char, so a naive `\bfail_open\b` would miss the knob; the gate
  // matches the prefix. Both spellings must count.
  assert.equal(countFailOpen("x { fail_open_on_error: true }"), 1, "knob spelling")
  assert.equal(countFailOpen("x { fail_open: true }"), 1, "return-marker spelling")
  assert.equal(countFailOpen("{ fail_open_on_error: true } ... { fail_open: true }"), 2)
})

check("countFailOpen ignores the hyphenated prose spelling", () => {
  assert.equal(countFailOpen("the fail-open verdict shape (a comment word)"), 0)
})

// ---- D2: innermost-group and top-level scoping ----

check("innermostGroup returns the dict directly enclosing a position", () => {
  const code = "fn f() { if x { return {met: true, fail_open: true} } }"
  const idx = code.indexOf("met: true")
  const span = innermostGroup(code, idx)
  assert.ok(span, "a position inside a dict has an enclosing group")
  const group = code.slice(span![0], span![1])
  assert.equal(group, "{met: true, fail_open: true}", "the MINIMAL dict, not the fn body")
})

check("topLevelOnly blanks nested child dicts so only direct siblings remain", () => {
  const flattened = topLevelOnly("{met: true, meta: {timeout: true}}")
  assert.ok(flattened.includes("met: true"), "top-level key survives")
  assert.ok(!flattened.includes("timeout"), "a marker nested in a child dict is scoped out")
})

check("D2 flags a positive disposition beside a boolean failure flag", () => {
  assert.equal(findPositiveWithFailure("return {met: true, fail_open: true}").length, 1)
  assert.equal(
    findPositiveWithFailure('return {verdict: "done", judge_unavailable: true}').length,
    1,
    "catches a fabricated done with NO fail_open literal — D2's distinct value over D1",
  )
  // Boolean/string vocabulary parity: the bool branch must cover the SAME six
  // declared words as the string branch, else `{done: true, ...}` evades while
  // `verdict: "done"` is caught. `done` is the representative regression for the
  // whole omitted set (done/complete/green/confirmed); one case pins the parity
  // without a brittle per-synonym suite.
  assert.equal(
    findPositiveWithFailure("return {done: true, judge_unavailable: true}").length,
    1,
    "boolean `done: true` beside a failure flag must be caught, not just verdict:\"done\"",
  )
})

check("D2 does NOT flag a fail-closed not-met verdict", () => {
  // `met: false` is not a positive disposition; a reason receipt beside it is
  // correct, not a fabricated pass.
  assert.equal(findPositiveWithFailure("return {met: false, judge_unavailable: true}").length, 0)
})

check("D2 does NOT flag a positive beside a provenance STRING value", () => {
  // The run-eval dry-run preview shape: `passed: true` with a `_source` string
  // of "unavailable" is provenance, not a claim the verdict could not compute.
  assert.equal(
    findPositiveWithFailure('return {passed: true, feedback_source: "unavailable"}').length,
    0,
  )
})

check("D2 does NOT flag a marker that lives in a DIFFERENT branch of the body", () => {
  const body = "fn f() { if a { return {met: true} } if b { return {cancelled: true} } }"
  assert.equal(
    findPositiveWithFailure(body).length,
    0,
    "positive and failure are in separate return dicts, not the same verdict",
  )
})

// ---- Fixtures: the bites proof ----

check("RED fixture trips BOTH detectors (proves the gate bites)", () => {
  const code = fixtureCode(RED_FIXTURE)
  assert.ok(countFailOpen(code) >= 2, `expected >=2 fail-open literals, got ${countFailOpen(code)}`)
  const d2 = findPositiveWithFailure(code)
  assert.equal(d2.length, 1, "exactly the {met: true, fail_open: true, error} return is a D2 hit")
})

check("GREEN fixture trips NEITHER detector (proof-carrying / fail-closed)", () => {
  const code = fixtureCode(GREEN_FIXTURE)
  assert.equal(countFailOpen(code), 0, "no fail-open affordance")
  assert.equal(findPositiveWithFailure(code).length, 0, "no positive-with-failure")
})

// ---- Baseline diff semantics ----

check("diffD1 reds a NEW file and a GROWN count, greens a shrink", () => {
  const baseline = { "a.harn": 2 }
  const grownOrNew = diffD1({ "a.harn": 3, "b.harn": 1 }, baseline)
  assert.equal(grownOrNew.newSites.length, 1, "b.harn is a new site")
  assert.equal(grownOrNew.grown.length, 1, "a.harn grew 2 -> 3")
  const shrunk = diffD1({ "a.harn": 1 }, baseline)
  assert.equal(shrunk.newSites.length + shrunk.grown.length, 0, "a shrink is not a failure")
  assert.equal(shrunk.stale.length, 1, "but the baseline is now stale (ratchet down)")
})

// ---- Committed-tree invariant (mirrors the tracked-flag gate's tree check) ----

check("discovery excludes nested installed packages and retains hidden repository source", () => {
  const root = mkdtempSync(path.join(tmpdir(), "verdict-source-boundary-"))
  try {
    for (const directory of gateReadRoots("check-verdict-proof")) {
      mkdirSync(path.join(root, directory), { recursive: true })
    }
    const live = path.join(root, "scripts/shipping-authority/.hidden/producer.harn")
    const dependency = path.join(root, "scripts/shipping-authority/.harn/package-generations/dependency/producer.harn")
    for (const file of [live, dependency]) {
      mkdirSync(path.dirname(file), { recursive: true })
      writeFileSync(file, "fn f() { return {met: true, fail_open: true} }")
    }
    const files = listLiveHarnFiles(root)
    assert.deepEqual(files, [live])
    const { d1Counts, d2Hits } = scan(files)
    assert.equal(Object.values(d1Counts).reduce((sum, value) => sum + value, 0), 1)
    assert.equal(d2Hits.length, 1, "the real source still reaches both verdict detectors")
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})

check("committed tree: zero D2, all D1 within baseline", () => {
  const files = listLiveHarnFiles()
  const { d1Counts, d2Hits } = scan(files)
  assert.equal(
    d2Hits.length,
    0,
    "positive-verdict-with-failure on the tree:\n" +
      d2Hits.map((v) => `  ${v.file}: ${v.detail}`).join("\n"),
  )
  const { newSites, grown } = diffD1(d1Counts, loadBaseline())
  assert.equal(
    newSites.length + grown.length,
    0,
    "fail-open beyond baseline:\n" +
      [...newSites, ...grown].map((v) => `  ${v.file}: ${v.detail}`).join("\n"),
  )
})

check("baseline lists exactly the known-grandfathered producers", () => {
  const baseline = loadBaseline()
  const files = Object.keys(baseline)
  // The two fail-open affordances that survived #5247/#5251. If a fix removes one,
  // ratchet the baseline down (--write); this assertion then tightens with it.
  assert.ok(
    files.every((f) => f.startsWith("Sources/BurinCore/Resources/pipelines/")),
    "every baselined producer is a pipeline runtime file",
  )
  assert.ok(files.length <= 2, `baseline should not grow; has ${files.length} files`)
})

// A live-tree sanity check that toRepoPath yields forward-slash repo paths.
check("toRepoPath returns forward-slash repo-relative paths", () => {
  const files = listLiveHarnFiles()
  assert.ok(files.length > 0)
  assert.ok(!toRepoPath(files[0]).includes("\\"), "no backslashes in repo paths")
})

if (failures > 0) {
  console.error(`\n${failures} test(s) failed`)
  process.exit(1)
}
console.log("\nall verdict-proof gate tests passed")
