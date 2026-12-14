#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import { spawnSync } from "node:child_process"
import path from "node:path"
import { fileURLToPath } from "node:url"
import {
  auditBoundaries,
  buildAudit,
  checkBoundaries,
  extractFunctions,
  extractPickFields,
  extractPublicStructFields,
  extractPublicTypeAliases,
  extractTopLevelDictKeys,
  parseBoundaryRegistry,
  renderAuditJson,
  renderMarkdown,
} from "../audit-harn-struct-hotspots.ts"

let failures = 0
const results: string[] = []
const TEST_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(TEST_DIR, "..", "..")
const host_opaque_payload = Symbol("fixture registry coverage")
void host_opaque_payload

function assert(condition: unknown, label: string, detail = ""): void {
  if (condition) {
    results.push(`  \x1b[32m✓\x1b[0m ${label}`)
    return
  }
  failures += 1
  const suffix = detail ? ` — ${detail}` : ""
  results.push(`  \x1b[31m✗\x1b[0m ${label}${suffix}`)
}

;(function testPickFieldReferences() {
  const fields = extractPickFields(`
    // Non-ASCII trivia must not shift source offsets: 😀
    json_stringify(pick(load_record({ nested: [1, 2] }), [
      "metadata", /* a real selector */ 'state',
      "output_schema",
    ]))
    pick /* trivia */ (entry, ["examples"] /* trailing trivia */)
  `)
  assert(
    [...fields].sort().join(",") === "examples,metadata,output_schema,state",
    "pick coverage recognizes literal fields through nesting and trivia",
  )
  for (const [label, source] of [
    ["comment", '// pick(entry, ["metadata"])'],
    ["block comment", '/* pick(entry, ["metadata"]) */'],
    ["string", "'pick(entry, [\"metadata\"])'"],
    ["template string", '`pick(entry, ["metadata"])`'],
    ["unrelated string", 'assert(value.contains("metadata"))'],
    ["member call", 'other. /* trivia */ pick(entry, ["metadata"])'],
    ["prefixed name", 'custom_pick(entry, ["metadata"])'],
    ["wrong argument", 'pick(["metadata"], entry)'],
    ["extra argument", 'pick(entry, ["metadata"], options)'],
    ["dynamic list", 'pick(entry, fields)'],
    ["mixed list", 'pick(entry, ["metadata", field])'],
    ["computed selector", 'pick(entry, ["metadata" + suffix])'],
    ["computed list", 'pick(entry, ["metadata"] + fields)'],
    ["unterminated call", 'pick(entry, ["metadata"]'],
    ["missing receiver", 'pick(/* missing */, ["metadata"])'],
  ]) {
    assert(extractPickFields(source).size === 0, `pick coverage rejects ${label}`)
  }
})()

;(function testExtractTopLevelDictKeys() {
  const keys = extractTopLevelDictKeys(`{
    task: task,
    budget: { max_tool_calls: 8, max_seconds: 45 },
    status: "pending",
    nested_list: [{ kind: "tool", args: { path: "x" } }],
  }`)
  assert(
    keys.join(",") === "task,budget,status,nested_list",
    "extractTopLevelDictKeys keeps only top-level keys",
    keys.join(","),
  )
})()

;(function testPublicStructFieldCensusResolvesAliases() {
  const source = `
pub type HostPayload = dict<string, unknown>
// pub struct Commented { rows: list }
pub struct HostEnvelope {
  rows: list
  payload: dict
  raw: HostPayload
  names: list<string>
  confidence: any
  crossed: string | dict
}
`
  const file = path.join(ROOT_DIR, "Sources/BurinCore/Resources/pipelines/lib/host/fixture.harn")
  const fields = extractPublicStructFields(source, file)
  const aliases = extractPublicTypeAliases(source)
  const boundaries = auditBoundaries([], fields, aliases)
  assert(fields.length === 6, "public struct field census ignores trivia")
  assert(
    boundaries.some((boundary) => boundary.id.endsWith("#HostEnvelope.rows:field")),
    "bare record fields enter the boundary census",
  )
  assert(
    boundaries.some(
      (boundary) =>
        boundary.id.endsWith("#HostEnvelope.raw:field") && boundary.shape === "typed_map",
    ),
    "public aliases resolve before field classification",
  )
  const report = checkBoundaries(boundaries, registry())
  assert(
    report.violations.some((violation) => violation.id.endsWith("#HostEnvelope.rows:field")),
    "named wrappers cannot launder bare list fields",
  )
  assert(
    report.violations.some((violation) => violation.id.endsWith("#HostEnvelope.raw:field")),
    "opaque aliases still require an explicit field decision",
  )
  assert(
    report.violations.some(
      (violation) => violation.id.endsWith("#HostEnvelope.confidence:field"),
    ),
    "any fields require an explicit opaque decision",
  )
  assert(
    report.violations.some((violation) => violation.id.endsWith("#HostEnvelope.crossed:field")),
    "union members cannot launder bare dictionaries",
  )
})()

;(function testPublicRecordAliasesCannotLaunderOpenBoundaries() {
  const source = `
pub type HostPayload = dict
pub type HostEnvelope = {payload: HostPayload, rows: list, metadata: dict<string, unknown>}
pub fn host_envelope() -> HostEnvelope { return {payload: {}, rows: [], metadata: {}} }
pub fn host_hidden_map() -> HostPayload { return {} }
`
  const file = path.join(
    ROOT_DIR,
    "Sources/BurinCore/Resources/pipelines/lib/host/alias-fixture.harn",
  )
  const functions = extractFunctions(source, file)
  const fields = extractPublicStructFields(source, file)
  const aliases = extractPublicTypeAliases(source)
  const boundaries = auditBoundaries(functions, fields, aliases)
  const ids = boundaries.map((boundary) => boundary.id)
  assert(
    ids.some((id) => id.endsWith("#HostEnvelope.payload:field")) &&
      ids.some((id) => id.endsWith("#HostEnvelope.rows:field")) &&
      ids.some((id) => id.endsWith("#HostEnvelope.metadata:field")),
    "public record aliases expose their reachable open fields",
    ids.join(","),
  )
  assert(
    boundaries.some(
      (boundary) =>
        boundary.id.endsWith("#host_hidden_map:return") && boundary.shape === "bare_dict",
    ),
    "a public function cannot hide a bare return behind an alias",
    JSON.stringify(boundaries),
  )
  const report = checkBoundaries(boundaries, registry())
  assert(
    report.violations.some((violation) =>
      violation.id.endsWith("#HostEnvelope.payload:field"),
    ) && report.violations.some((violation) => violation.id.endsWith("#host_hidden_map:return")),
    "aliased bare collections fail the live boundary rule",
  )
})()

;(function testFunctionExtractionIgnoresTriviaAndStrings() {
  const source = `
// pub fn host_commented() -> unknown { return nil }
/* pub fn host_blocked() -> dict { return {ok: true, message: "no"} } */
const sample = "pub fn host_string() -> list { return [] }"
pub fn host_real() -> list<string> { return [] }
pub fn host_inline_record() -> {ok: bool, message: string} {
  return {ok: true, message: "ready"}
}
`
  const names = extractFunctions(source).map((fn) => fn.name)
  assert(
    names.join(",") === "host_real,host_inline_record",
    "extractFunctions ignores trivia and locates bodies after inline record return types",
    names.join(","),
  )
})()

;(function testExtractFunctions() {
  const source = `
pub fn execution_frame(task: string, base_ctx: dict, input: dict = {}, raw_class = "") -> dict {
  let lane = input?.lane ?? base_ctx?.lane ?? "bounded_discovery"
  return {
    input: input ?? {},
    lane: lane,
    contract: base_ctx?.contract ?? {},
    paths: base_ctx?.paths ?? [],
  }
}
`
  const functions = extractFunctions(source)
  assert(functions.length === 1, "extractFunctions finds one function", `${functions.length}`)
  const fn = functions[0]
  assert(fn.name === "execution_frame", "extractFunctions captures the function name", fn.name)
  assert(
    fn.dictParams.length === 2,
    "extractFunctions finds dict params",
    `${fn.dictParams.length}`,
  )
  const baseCtx = fn.dictParams.find((param) => param.name === "base_ctx")
  assert(
    baseCtx?.fieldNames.join(",") === "contract,lane,paths",
    "extractFunctions records dict field accesses",
    baseCtx?.fieldNames.join(",") ?? "",
  )
  assert(
    fn.returnKeysets.some((keys) => keys.join(",") === "input,lane,contract,paths"),
    "extractFunctions records return dict keysets",
  )
})()

;(function testLiveAudit() {
  const audit = buildAudit()
  assert(audit.filesScanned > 0, "buildAudit scans live Harn files")
  assert(audit.dictFunctionCount > 0, "buildAudit finds dict hotspot functions")
  assert(
    audit.boundaryFunctions.some((fn) => fn.returnType === "unknown"),
    "buildAudit keeps opaque returns in the boundary census",
  )
  const executionFrame = audit.priorityTargets.find((target) => target.name === "ExecutionFrame")
  assert(
    (executionFrame?.matches.length ?? 0) > 0,
    "priority target matching finds ExecutionFrame call sites",
  )
  const markdown = renderMarkdown(audit)
  assert(markdown.includes("# Harn Struct Hotspot Audit"), "renderMarkdown emits the report title")
  const json = JSON.parse(renderAuditJson(audit)) as {
    schemaVersion?: number
    boundaries?: { records?: unknown[] }
  }
  assert(json.schemaVersion === 1, "renderAuditJson emits a versioned envelope")
  assert(
    Array.isArray(json.boundaries?.records),
    "renderAuditJson emits machine-readable boundary records",
  )
})()

function fixtureFunctions(source: string, relativeFile: string) {
  return extractFunctions(source, path.join(ROOT_DIR, relativeFile))
}

function registry(entries: unknown[] = []) {
  return parseBoundaryRegistry({ schemaVersion: 1, entries })
}

;(function testBoundaryCensusDistinguishesRecordsMapsAndCollections() {
  const hostFunctions = fixtureFunctions(
    `
pub fn host_named_result() -> dict {
  return {ok: true, message: "ready"}
}

pub fn host_count_map(names: list<string>) -> dict<string, int> {
  let counts: dict<string, int> = {}
  for name in names {
    counts[name] = 1
  }
  return counts
}

pub fn host_rows() -> list<string> {
  return []
}

pub fn host_opaque_payload() -> unknown {
  return nil
}

pub fn host_fixed_key_map() -> dict<string, unknown> {
  return {ok: true, message: "not a map"}
}

pub fn host_spaced_static_map() -> dict<string, string> {
  let output: dict<string, string> = {}
  output[ "ok"] = "yes"
  output["message"] = "ready"
  return output
}

pub fn host_unrelated_input_map(input: dict<string, string>) -> dict<string, string> {
  const ignored = keys(input)
  return {ok: "yes", message: "ready"}
}

pub fn host_open_rows() -> list<dict> { return [] }

pub fn host_optional_opaque() -> unknown? { return nil }

pub fn host_opaque_map(names: list<string>) -> dict<string, unknown> {
  let output: dict<string, unknown> = {}
  for name in names { output[name] = name }
  return output
}
`,
    "Sources/BurinCore/Resources/pipelines/lib/host/boundary-fixture.harn",
  )
  const durableFunctions = fixtureFunctions(
    `
pub fn write_checkpoint_summary() -> list {
  return []
}
`,
    "Sources/BurinCore/Resources/pipelines/lib/eval/checkpoint-fixture.harn",
  )
  const boundaries = auditBoundaries([...hostFunctions, ...durableFunctions])
  const byName = new Map(boundaries.map((boundary) => [boundary.name, boundary]))
  assert(
    byName.get("host_named_result")?.classification === "named_record",
    "fixed return keys classify as a named record",
  )
  assert(
    byName.get("host_count_map")?.classification === "keyed_map",
    "computed result keys classify as a keyed map",
  )
  assert(
    byName.get("host_rows")?.shape === "typed_list",
    "generic list is an explicitly typed collection",
  )
  assert(
    byName.get("host_spaced_static_map")?.classification === "ambiguous",
    "spaced quoted keys are not computed-map evidence",
  )
  assert(
    byName.get("host_unrelated_input_map")?.classification === "named_record",
    "dynamic access on an unrelated parameter does not classify the return as a map",
  )
  assert(
    byName.get("host_optional_opaque")?.shape === "opaque",
    "optional opaque returns enter the boundary census",
  )
  assert(
    byName.get("write_checkpoint_summary")?.scope === "durable",
    "durable artifact names enter the same boundary census",
  )

  const allowedOpaqueId = byName.get("host_opaque_payload")?.id ?? ""
  const report = checkBoundaries(
    boundaries,
    registry([
      {
        id: allowedOpaqueId,
        kind: "opaque_payload",
        returnType: "unknown",
        owner: "test-owner",
        reason: "fixture exercises the explicit opaque handoff",
        test: "scripts/tests/test-harn-struct-hotspots.ts",
      },
    ]),
  )
  const messages = report.violations.map((violation) => violation.message).join("\n")
  assert(
    messages.includes("fixed-key result crosses a public boundary as dict"),
    "bare fixed-key dict fails toward a named struct",
    messages,
  )
  assert(
    messages.includes("bare list crosses a public boundary"),
    "bare durable list fails toward list<T>",
    messages,
  )
  assert(
    messages.includes("generic map has fixed return keys"),
    "generic dict cannot disguise a named record",
    messages,
  )
  assert(
    messages.includes("typed list contains a bare or opaque element"),
    "nested bare collection elements fail the gate",
    messages,
  )
  assert(
    messages.includes("typed map contains a bare or opaque value"),
    "computed maps with opaque values require an explicit decision",
    messages,
  )
  assert(
    !report.violations.some(
      (violation) =>
        violation.id === byName.get("host_count_map")?.id ||
        violation.id === byName.get("host_rows")?.id,
    ),
    "typed computed-key map and typed list pass without an exemption",
    messages,
  )
})()

;(function testDurableOwnerScopeSurvivesSymbolRename() {
  const functions = fixtureFunctions(
    `pub fn serialize_result() -> dict { return {ok: true, message: "ready"} }`,
    "Sources/BurinCore/Resources/pipelines/lib/eval/verdict-envelope.harn",
  )
  const boundaries = auditBoundaries(functions)
  assert(
    boundaries[0]?.scope === "durable",
    "durable owner modules remain scoped even when a symbol lacks a durable keyword",
  )
})()

;(function testNamedDurableRecordsCannotFallOutOfScope() {
  const workflowFile = path.join(
    ROOT_DIR,
    "Sources/BurinCore/Resources/pipelines/lib/types/host-adapter.harn",
  )
  const decisionFile = path.join(
    ROOT_DIR,
    "Sources/BurinCore/Resources/pipelines/lib/grounding/symbol-grounding-liveness.harn",
  )
  const workflowFields = extractPublicStructFields(
    `pub struct WorkflowRunRecord { stages: list }`,
    workflowFile,
  )
  const decisionFields = extractPublicStructFields(
    `pub struct SymbolGroundingDecision { requested: list }`,
    decisionFile,
  )
  const boundaries = auditBoundaries([], [...workflowFields, ...decisionFields])
  const report = checkBoundaries(boundaries, registry())
  assert(
    boundaries.some((boundary) => boundary.id.endsWith("#WorkflowRunRecord.stages:field")),
    "durable workflow run records remain in the field census",
  )
  assert(
    boundaries.some((boundary) =>
      boundary.id.endsWith("#SymbolGroundingDecision.requested:field"),
    ),
    "durable decision receipts remain in the field census",
  )
  assert(
    report.violations.length === 2,
    "both named durable records reject a bare-list regression",
    report.violations.map((violation) => violation.id).join(","),
  )
})()

;(function testHostVerificationAuthorityRecordsCannotFallOutOfScope() {
  const file = path.join(
    ROOT_DIR,
    "Sources/BurinCore/Resources/pipelines/lib/types/host-verification.harn",
  )
  const fields = extractPublicStructFields(
    `
pub struct HostVerificationResult { body: dict }
pub struct HostVerificationWriteEpoch { messages: list }
pub struct HostVerifyFailedClause { clause: unknown }
`,
    file,
  )
  const boundaries = auditBoundaries([], fields)
  const report = checkBoundaries(boundaries, registry())
  assert(
    boundaries.every((boundary) => boundary.scope === "durable"),
    "completion-verification authority records remain durable census seeds",
  )
  assert(
    report.violations.length === 3,
    "verification result, write epoch, and failed clause reject opaque-field regressions",
    report.violations.map((violation) => violation.id).join(","),
  )
})()

;(function testBoundaryRegistryRejectsStaleAndVacuousEntries() {
  const functions = fixtureFunctions(
    `
pub fn host_opaque_payload() -> unknown {
  return nil
}

pub fn host_count_map(names: list<string>) -> dict<string, int> {
  let counts: dict<string, int> = {}
  for name in names {
    counts[name] = 1
  }
  return counts
}
`,
    "Sources/BurinCore/Resources/pipelines/lib/host/registry-fixture.harn",
  )
  const boundaries = auditBoundaries(functions)
  const opaque = boundaries.find((boundary) => boundary.name === "host_opaque_payload")
  const map = boundaries.find((boundary) => boundary.name === "host_count_map")
  const baseEntry = {
    kind: "opaque_payload",
    returnType: "unknown",
    owner: "test-owner",
    reason: "fixture exercises stale registry checks",
    test: "scripts/tests/test-harn-struct-hotspots.ts",
  }
  const stale = checkBoundaries(
    boundaries,
    registry([{ ...baseEntry, id: "Sources/missing.harn#host_missing:return" }]),
  )
  assert(
    stale.violations.some((violation) => violation.message.includes("registry entry is stale")),
    "stale registry entries fail the gate",
  )
  const vacuous = checkBoundaries(
    boundaries,
    registry([
      { ...baseEntry, id: opaque?.id ?? "" },
      {
        id: map?.id ?? "",
        kind: "keyed_map",
        returnType: "dict<string, int>",
        owner: "test-owner",
        reason: "this should be unnecessary",
        test: "scripts/tests/test-harn-struct-hotspots.ts",
      },
    ]),
  )
  assert(
    vacuous.violations.some((violation) => violation.message.includes("registry entry is vacuous")),
    "registry cannot suppress a map already proven by static source",
  )
  let rejectedBareExemption = false
  try {
    registry([
      {
        id: "Sources/x.harn#host_x:return",
        kind: "keyed_map",
        returnType: "dict",
        owner: "test-owner",
        reason: "bare dictionaries are not exemptible",
        test: "scripts/tests/test-harn-struct-hotspots.ts",
      },
    ])
  } catch {
    rejectedBareExemption = true
  }
  assert(rejectedBareExemption, "registry parser refuses a bare-dict exemption")

  const missingTest = checkBoundaries(
    boundaries,
    registry([
      {
        ...baseEntry,
        id: opaque?.id ?? "",
        test: "scripts/tests/does-not-exist.ts",
      },
    ]),
  )
  assert(
    missingTest.violations.some((violation) => violation.message.includes("existing file")),
    "registry entries require an existing authoritative test",
  )
})()

;(function testRemovedCheckModeCannotReportAnUnearnedGreen() {
  const result = spawnSync(
    process.execPath,
    [
      "--experimental-strip-types",
      "--no-warnings",
      path.join(ROOT_DIR, "scripts", "audit-harn-struct-hotspots.ts"),
      "--check",
    ],
    { cwd: ROOT_DIR, encoding: "utf8" },
  )
  assert(
    result.status !== 0,
    "the removed baseline check cannot report success without a checked-in baseline",
    `status=${result.status} stdout=${result.stdout} stderr=${result.stderr}`,
  )
})()

process.stdout.write(`${results.join("\n")}\n`)
if (failures > 0) {
  process.stderr.write(`\n\x1b[31m${failures} test(s) failed\x1b[0m\n`)
  process.exit(1)
}
process.stdout.write(`\n\x1b[32mAll ${results.length} checks passed.\x1b[0m\n`)
