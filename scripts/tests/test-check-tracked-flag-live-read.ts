#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Unit tests for the tracked-flag-live-read gate (check-tracked-flag-live-read.ts).
//
// The gate fails when a flag in tracked_flags() is never named by live (non-test)
// code. Its one piece of non-trivial logic is `stripComments`: a flag mentioned
// only in a doc/comment must NOT count as wiring, while a flag read on a line that
// also carries a `//`-containing string (a URL) must still count. These tests lock
// that discrimination, the test-file classification, and — mirroring the
// dead-inner-default gate — assert the committed tree has zero orphan flags.

import assert from "node:assert/strict"

import {
  stripComments,
  isTestFile,
  listLiveHarnFiles,
  findOrphanFlags,
} from "../check-tracked-flag-live-read.ts"
import { loadEvalFlagCatalog, parseEvalFlagCatalog } from "../lib/eval-flag-catalog.ts"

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

check("stripComments drops a trailing line comment but keeps the code", () => {
  assert.equal(stripComments('treatment_enabled("agent.x") // note'), 'treatment_enabled("agent.x") ')
})

check("stripComments removes a flag named only in a line comment", () => {
  assert.ok(!stripComments('foo()\n// gate on "agent.doc_only"\nbar()').includes('"agent.doc_only"'))
})

check("stripComments removes a flag named only in a /** doc */ block", () => {
  assert.ok(!stripComments('/** wires "agent.fake" */ const x = 1').includes('"agent.fake"'))
})

check("stripComments does NOT treat // inside a string as a comment", () => {
  const out = stripComments('const u = "http://host/a" ; treatment_enabled("agent.real") // c')
  assert.ok(out.includes('"http://host/a"'), "the URL string must survive")
  assert.ok(out.includes('"agent.real"'), "a real read after a //-string must survive")
  assert.ok(!out.includes("// c"), "the real trailing comment must be gone")
})

check("stripComments does NOT treat /* inside a string as a block comment", () => {
  const out = stripComments('const g = "a/*b" ; treatment_enabled("agent.real")')
  assert.ok(out.includes('"a/*b"'))
  assert.ok(out.includes('"agent.real"'))
})

check("stripComments honours escaped quotes inside strings", () => {
  const out = stripComments('const s = "a\\"b // still string" ; feature_flag("agent.real")')
  assert.ok(out.includes('"agent.real"'), "the read after an escaped-quote string must survive")
})

check("stripComments preserves newlines across a block comment", () => {
  assert.equal(stripComments("x/*\n\n*/y"), "x\n\ny")
})

check("isTestFile classifies test trees and live code correctly", () => {
  const tests = [
    "Sources/BurinCore/Resources/pipeline-tests/tests/test_tracked_flag_reachability.harn",
    "scripts/tests/test_eval_flag_overlay_harn.harn",
  ]
  const live = [
    "Sources/BurinCore/Resources/pipelines/lib/host/feature-flags.harn",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn",
    "scripts/run-eval.harn",
  ]
  for (const p of tests) assert.equal(isTestFile(p), true, `should be a test file: ${p}`)
  for (const p of live) assert.equal(isTestFile(p), false, `should be live code: ${p}`)
})

check("the live catalogue includes imported flag identities and base variants", () => {
  const catalog = loadEvalFlagCatalog()
  const flags = catalog.flags
  assert.ok(flags.length > 0, "the live catalogue contains tracked flags")
  assert.ok(
    flags.every((f) => f.includes(".")),
    "every tracked flag key is dotted (namespace.name)",
  )
  assert.ok(flags.includes("agent.context_tier"))
  assert.equal(catalog.base_variants["agent.context_tier"], "learned")
})

check("catalogue decoding rejects absent, empty, duplicated and partial measurements", () => {
  const catalog = loadEvalFlagCatalog()
  for (const invalid of [null, {}, {...catalog, flags: []}, {...catalog, flags: [...catalog.flags, catalog.flags[0]]},
    {...catalog, base_variants: {}}, {...catalog, eval_layer: []}, {...catalog, conditional: {}},
    {...catalog, conditional: {probe: {predicate: "x", armed: "on"}}}]) {
    assert.throws(() => parseEvalFlagCatalog(invalid), /catalogue/)
  }
})

check("committed tree has zero orphan flags (every tracked flag is wired)", () => {
  const orphans = findOrphanFlags(loadEvalFlagCatalog().flags, listLiveHarnFiles())
  assert.equal(
    orphans.length,
    0,
    "tracked flags with no live read:\n" + orphans.map((f) => `  ${f}`).join("\n"),
  )
})

if (failures > 0) {
  console.error(`\n${failures} test(s) failed`)
  process.exit(1)
}
console.log("\nall tracked-flag-live-read gate tests passed")
