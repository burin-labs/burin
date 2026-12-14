#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Unit tests for the tracked-flag-doc-gates checker (#6626).
//
// A comment that says a flag is a live gate must name a key in
// tracked_flags(). Honest residue ("retired", "NOT flag-gated") must not
// fire. The committed tree is asserted clean so the sweep that lands the
// gate stays swept.

import assert from "node:assert/strict"

import { loadEvalFlagCatalog } from "../lib/eval-flag-catalog.ts"
import {
  commentLinesOf,
  findStaleDocGates,
  listPipelineSources,
} from "../check-tracked-flag-doc-gates.ts"
import { readFileSync } from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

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

const tracked = new Set(["agent.live_flag"])

check("flags a gated-by comment whose key is not tracked", () => {
  const src = "// Gated behind the default-ON `agent.structural_rename_tool` tracked flag\n"
  const hits = findStaleDocGates(commentLinesOf(src), tracked, "rename.harn")
  assert.equal(hits.length, 1)
  assert.equal(hits[0].key, "agent.structural_rename_tool")
})

check("leaves a tracked key alone", () => {
  const src = "// Gated by `agent.live_flag` (ON by default)\n"
  const hits = findStaleDocGates(commentLinesOf(src), tracked, "ok.harn")
  assert.equal(hits.length, 0)
})

check("leaves retired / NOT flag-gated residue alone", () => {
  const src =
    "// #6452 retired `agent.futile_retry_guard`; this renderer is NOT flag-gated.\n"
  const hits = findStaleDocGates(commentLinesOf(src), tracked, "nudges.harn")
  assert.equal(hits.length, 0)
})

check("leaves unconditional / cut-over residue alone", () => {
  const src =
    "// UNCONDITIONAL (no feature flag). Cut over from the default-OFF `agent.structural_compaction` treatment.\n"
  const hits = findStaleDocGates(commentLinesOf(src), tracked, "compaction.harn")
  assert.equal(hits.length, 0)
})

check("does not treat a flag named only in code as a doc gate", () => {
  const src = 'const k = "agent.structural_rename_tool"\n'
  const hits = findStaleDocGates(commentLinesOf(src), tracked, "code.harn")
  assert.equal(hits.length, 0)
})

check("committed pipeline tree has zero stale doc gates", () => {
  const live = new Set(loadEvalFlagCatalog().flags)
  const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
  const hits = []
  for (const abs of listPipelineSources()) {
    const rel = path.relative(root, abs).split(path.sep).join("/")
    hits.push(
      ...findStaleDocGates(commentLinesOf(readFileSync(abs, "utf8")), live, rel),
    )
  }
  assert.equal(
    hits.length,
    0,
    hits.map((h) => `${h.file}:${h.line}: ${h.key}`).join("\n"),
  )
})

if (failures > 0) {
  console.error(`${failures} test(s) failed`)
  process.exit(1)
}
console.log("test-check-tracked-flag-doc-gates: ok")
