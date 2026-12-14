#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Unit tests for the tool-name-references gate.
//
// The class #6902 kills: a whole-file ignore that also silenced "is this a
// real tool?" so `create` shipped as a tool next to `scaffold`. These tests
// lock the discrimination: whole-file ignore is an error, bounded suppressions
// need a reason, unknown tool calls and edit-actions-offered-as-tools stay
// errors even inside a suppressed region.

import assert from "node:assert/strict"

import {
  decodeToolReferenceCatalog,
  loadCatalog,
  parseLintSuppressions,
  toolRefCallsIn,
  unknownPromptToolCallsIn,
} from "../check-tool-name-references.ts"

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

const registered = new Set(["edit", "scaffold", "read", "verify"])

check("the owning catalog reaches real tool names and rejects unknown calls", () => {
  const catalog = loadCatalog()
  assert.ok(catalog.canonical_surface.includes("verify"))
  assert.equal(catalog.aliases.read_file, "look")
  assert.equal(catalog.aliases.create, "edit")
  const names = new Set([...catalog.canonical_surface, ...Object.keys(catalog.aliases)])
  assert.equal(toolRefCallsIn("x.harn", 'tool_ref("look")', names).length, 0)
  assert.equal(toolRefCallsIn("x.harn", 'tool_ref("read_file")', names).length, 0)
  for (const name of ["create", "invented_tool"]) {
    assert.equal(toolRefCallsIn("x.harn", `tool_ref("${name}")`, names).length, 1)
  }
  assert.equal(unknownPromptToolCallsIn("x.harn.prompt", 'look({ file: "x" })', names).length, 0)
  assert.ok(unknownPromptToolCallsIn("x.harn.prompt", 'invented_tool({ file: "x" })', names).some((issue) => issue.severity === "error"))
  assert.ok(unknownPromptToolCallsIn("x.harn.prompt", 'create({ path: "x" })', names).some((issue) => issue.severity === "error"))
})

check("missing, empty, malformed and dangling catalog output cannot pass", () => {
  for (const raw of ["", "not json", "null", "{}", '{"canonical_surface":[],"aliases":{}}',
    '{"canonical_surface":["look"],"aliases":{"read_file":"invented_tool"}}']) {
    assert.throws(() => decodeToolReferenceCatalog(raw), raw)
  }
})

check("whole-file ignore is an error", () => {
  const source = "{{# // tool-name-lint: ignore — prompt copy #}}\n`edit` is a tool\n"
  const { errors } = parseLintSuppressions("x.harn.prompt", source)
  assert.equal(errors.length, 1)
  assert.match(errors[0].message, /whole-file tool-name-lint ignore is forbidden/)
})

check("ignore-start without a reason is an error", () => {
  const source = "{{# // tool-name-lint: ignore-start #}}\n`edit`\n{{# // tool-name-lint: ignore-end #}}\n"
  const { errors } = parseLintSuppressions("x.harn.prompt", source)
  assert.ok(errors.some((e) => /requires a reason/.test(e.message)))
})

check("ignore-start/end suppresses the bounded lines", () => {
  const source = [
    "{{# // tool-name-lint: ignore-start — teaching syntax #}}",
    "`edit` is a tool",
    "{{# // tool-name-lint: ignore-end #}}",
    "`read` after the region",
  ].join("\n")
  const { suppressedLines, errors } = parseLintSuppressions("x.harn.prompt", source)
  assert.equal(errors.length, 0)
  assert.equal(suppressedLines.has(1), false, "the directive line itself is not content")
  assert.equal(suppressedLines.has(2), true)
  assert.equal(suppressedLines.has(3), false)
  assert.equal(suppressedLines.has(4), false)
})

check("ignore-next-line suppresses only the following line", () => {
  const source = [
    "{{# // tool-name-lint: ignore-next-line — one example #}}",
    "`edit`",
    "`read`",
  ].join("\n")
  const { suppressedLines, errors } = parseLintSuppressions("x.harn.prompt", source)
  assert.equal(errors.length, 0)
  assert.equal(suppressedLines.has(2), true)
  assert.equal(suppressedLines.has(3), false)
})

check("create({...}) is an unknown-tool error even with ignore-start", () => {
  const source = [
    "{{# // tool-name-lint: ignore-start — teaching syntax #}}",
    'create({ path: "x" })',
    "{{# // tool-name-lint: ignore-end #}}",
  ].join("\n")
  const issues = unknownPromptToolCallsIn("x.harn.prompt", source, registered)
  assert.ok(
    issues.some((i) => i.message.startsWith("create({...})")),
    `expected unknown-tool error, got: ${issues.map((i) => i.message).join("; ")}`,
  )
})

check("placeholder name({...}) is not an unknown tool", () => {
  const issues = unknownPromptToolCallsIn(
    "x.harn.prompt",
    "One `name({ key: value })` expression per block.",
    registered,
  )
  assert.equal(issues.length, 0)
})

check("edit({...}) is a registered tool call", () => {
  const issues = unknownPromptToolCallsIn(
    "x.harn.prompt",
    'edit({ action: "create", path: "x" })',
    registered,
  )
  assert.equal(issues.length, 0)
})

check("backtick create offered as a tool is an error", () => {
  const source =
    "If this stage exposes `scaffold` or `create` for missing files, use those tools"
  const issues = unknownPromptToolCallsIn("x.harn.prompt", source, registered)
  assert.ok(
    issues.some((i) => /`create` is an edit action/.test(i.message)),
    `expected action-as-tool error, got: ${issues.map((i) => i.message).join("; ")}`,
  )
})

check("action: \"create\" is not offering create as a tool", () => {
  const source = 'use `edit` with action: "create" when the file is missing'
  const issues = unknownPromptToolCallsIn("x.harn.prompt", source, registered)
  assert.equal(
    issues.filter((i) => /edit action/.test(i.message)).length,
    0,
    issues.map((i) => i.message).join("; "),
  )
})

check("catalog of edit actions next to the word tool is not an error", () => {
  const source =
    "Prefer `replace_body` when the target exists. When the tool list includes `delete`, use it."
  const issues = unknownPromptToolCallsIn("catalog.harn.prompt", source, registered)
  assert.equal(
    issues.filter((i) => /edit action/.test(i.message)).length,
    0,
    issues.map((i) => i.message).join("; "),
  )
})

check("Harn lambda filter({ line -> is not an unknown tool", () => {
  const issues = unknownPromptToolCallsIn(
    "examples.harn.prompt",
    'matches.split("\\n").filter({ line -> line.contains("tests/") })',
    registered,
  )
  assert.equal(
    issues.filter((i) => i.message.startsWith("filter({...})")).length,
    0,
    issues.map((i) => i.message).join("; "),
  )
})

check("Harn language partials skip unknown-callee checks", () => {
  const issues = unknownPromptToolCallsIn(
    "Sources/BurinCore/Resources/pipelines/partials/lang/harn-quickref.harn.prompt",
    "let xs = map({ n -> n * 2 })\nspawn_agent({ goal: \"x\" })",
    registered,
  )
  assert.equal(issues.filter((i) => /names a tool/.test(i.message)).length, 0)
})

if (failures > 0) {
  console.error(`${failures} test(s) failed`)
  process.exit(1)
}
console.log("test-check-tool-name-references: ok")
