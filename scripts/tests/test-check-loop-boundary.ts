#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Unit tests for the product/measurement boundary gate (check-loop-boundary.ts).
//
// The gate's whole value is that it FIRES, so most of what follows are negative
// controls over its three extractors: the import resolver (a relative specifier
// has to be normalised against the importing file before it can be tested for
// containment), the call-site scanner (a function's own definition is not a call
// of it), and the enclosing-function attribution the launch-site census depends
// on. If any of those quietly returned nothing, the rule above it would report
// zero violations over a corpus it never read.
//
// The last two tests assert the committed tree is clean AND that every rule's
// census is non-zero. A green with a collapsed census is the failure to catch:
// it is what a renamed directory looks like from the outside.

import assert from "node:assert/strict"

import {
  callSites,
  enclosingFunction,
  evaluate,
  harnFilesUnder,
  importTargets,
  loadBoundary,
  underRoot,
} from "../check-loop-boundary.ts"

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

check("importTargets normalises a relative specifier against the importing file", () => {
  const code = 'import { x } from "../../../../../../scripts/lib/x"\nimport { y } from "./sibling"\n'
  const targets = importTargets(
    "Sources/BurinCore/Resources/pipelines/lib/runtime/a.harn",
    code,
  )
  assert.deepEqual(targets, [
    "scripts/lib/x",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/sibling",
  ])
  // The escape this rule exists to catch: the normalised target lands outside.
  assert.equal(underRoot(targets[0], ["scripts"]), true)
  assert.equal(underRoot(targets[1], ["scripts"]), false)
})

check("importTargets leaves a std/ builtin specifier alone", () => {
  const code = 'import { agent_session_inject_reminder } from "std/agent/state"\n'
  assert.deepEqual(importTargets("scripts/lib/x.harn", code), ["std/agent/state"])
})

check("underRoot matches directory containment, not a bare string prefix", () => {
  assert.equal(underRoot("scripts/lib/x.harn", ["scripts"]), true)
  assert.equal(underRoot("scripts", ["scripts"]), true)
  assert.equal(underRoot("scripts-extra/lib/x.harn", ["scripts"]), false)
  assert.equal(underRoot("Sources/BurinCore/x.harn", ["scripts"]), false)
})

check("callSites reports calls and skips the symbol's own definition", () => {
  const code = "pub fn set_session_goal(a: int) {\n  return a\n}\n\nfn caller() {\n"
    + "  const _ = set_session_goal(1)\n}\n"
  assert.deepEqual(callSites(code, "set_session_goal"), [6])
})

check("callSites does not match a longer identifier that contains the symbol", () => {
  const code = "fn caller() {\n  const _ = wrapped_set_session_goal(1)\n}\n"
  assert.deepEqual(callSites(code, "set_session_goal"), [])
})

check("enclosingFunction attributes an offset to the fn whose body holds it", () => {
  const code = "fn first() {\n  a()\n}\n\nfn second() {\n  b()\n}\n"
  assert.equal(enclosingFunction(code, code.indexOf("a()")), "first")
  assert.equal(enclosingFunction(code, code.indexOf("b()")), "second")
  assert.equal(enclosingFunction(code, 0), "")
})

check("the boundary registry declares two disjoint worlds and exactly three seams", () => {
  const boundary = loadBoundary()
  assert.equal(boundary.allowedSeams.length, 3, "the boundary has three crossings, no more")
  const ids = new Set(boundary.allowedSeams.map((seam) => seam.id))
  assert.equal(ids.size, 3, "seam ids must be distinct")
  for (const seam of boundary.allowedSeams) {
    assert.ok(seam.mechanism.length > 0 && seam.owner.length > 0 && seam.contract.length > 0)
  }
  for (const productRoot of boundary.productLoop.harnRoots) {
    assert.ok(
      !underRoot(productRoot, boundary.outsideTheLoop.harnRoots),
      `${productRoot} is declared on both sides of the boundary`,
    )
  }
  assert.ok(boundary.sessionSteeringSymbols.symbols.length > 0)
  assert.ok(boundary.inLoopFlagReaders.symbols.length > 0)
  assert.ok(boundary.bannedSymbols.symbols.length > 0)
  assert.ok(boundary.productLoopTests.declaredOutsideImporters.length > 0)
  for (const row of boundary.productLoopTests.declaredOutsideImporters) {
    assert.ok(row.reason.length > 0, `${row.file} is declared without a reason`)
  }
  for (const banned of boundary.bannedSymbols.symbols) {
    assert.ok(banned.reason.length > 0, `${banned.name} is banned without a recorded reason`)
  }
})

check("both declared worlds are non-empty corpora on disk", () => {
  const boundary = loadBoundary()
  assert.ok(harnFilesUnder(boundary.productLoop.harnRoots).length > 100)
  assert.ok(harnFilesUnder(boundary.outsideTheLoop.harnRoots).length > 10)
})

check("every rule measured something and the committed tree is clean", () => {
  const results = evaluate()
  assert.equal(results.length, 7, "seven boundary rules")
  for (const result of results) {
    assert.ok(result.census > 0, `${result.rule} measured nothing (${result.corpus})`)
  }
  const violations = results.flatMap((result) => result.violations)
  assert.deepEqual(
    violations.map((v) => `[${v.rule}] ${v.where}`),
    [],
    "the committed tree must satisfy the boundary",
  )
})

if (failures > 0) {
  console.error(`\n${failures} test(s) failed.`)
  process.exit(1)
}
console.log("\nAll check-loop-boundary tests passed.")
