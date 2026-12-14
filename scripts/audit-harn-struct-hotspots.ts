#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import {isRecord} from "./lib/gh.ts"

const SCRIPT_PATH = fileURLToPath(import.meta.url)
const SCRIPT_DIR = path.dirname(SCRIPT_PATH)
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const LIB_DIR = path.join(ROOT_DIR, "Sources", "BurinCore", "Resources", "pipelines", "lib")
const REPORT_PATH = path.join(ROOT_DIR, "docs", "audits", "harn-struct-hotspot-audit.md")
const BOUNDARY_REGISTRY_PATH = path.join(ROOT_DIR, "scripts", "config", "harn-open-boundaries.json")

export interface DictParamAudit {
  name: string
  fieldNames: string[]
  optionalAccessCount: number
  dynamicKeySignals: string[]
}

export interface FunctionAudit {
  file: string
  line: number
  name: string
  signature: string
  returnType: string
  returnsDict: boolean
  optionalChainCount: number
  dictParams: DictParamAudit[]
  returnKeysets: string[][]
  returnMapSignals: string[]
  structLikeScore: number
  shapeKind: "struct_like" | "mixed" | "map_like"
}

export interface FileAudit {
  file: string
  functionCount: number
  dictFunctionCount: number
  structLikeFunctionCount: number
  optionalChainCount: number
  highestFieldFanout: number
  score: number
}

interface PriorityTarget {
  name: string
  description: string
  functionNames: string[]
  paramNames: string[]
  fileHints: string[]
}

interface PriorityTargetAudit {
  name: string
  description: string
  matches: FunctionAudit[]
  uniqueFields: string[]
  optionalChainCount: number
  returnKeysets: string[][]
}

export interface AuditResult {
  filesScanned: number
  functionCount: number
  dictFunctionCount: number
  structLikeFunctionCount: number
  optionalChainCount: number
  topFiles: FileAudit[]
  priorityTargets: PriorityTargetAudit[]
  /** Complete function census used by the public-boundary gate, including `unknown` returns. */
  boundaryFunctions: FunctionAudit[]
  /** Public record fields included in the same host/durable boundary gate. */
  boundaryStructFields: StructFieldAudit[]
  /** Public aliases resolved before field classification to prevent named-type laundering. */
  boundaryTypeAliases: TypeAliasAudit[]
  /** Dict-focused subset retained for the broad advisory hotspot report. */
  functions: FunctionAudit[]
}

export interface StructFieldAudit {
  file: string
  line: number
  structName: string
  fieldName: string
  fieldType: string
}

export interface TypeAliasAudit {
  name: string
  type: string
}

/**
 * A narrow, enforceable subset of the broad hotspot inventory: public pipeline
 * boundaries whose return type would otherwise erase a named result contract.
 *
 * This deliberately does not include local builder dictionaries. A `dict` used
 * as a real keyed collection belongs in `dict<string, T>`; a fixed-result
 * envelope belongs in a named struct; only an explicitly documented opaque
 * payload may cross as `unknown`.
 */
export type BoundaryScope = "host" | "durable"
export type BoundaryShape = "bare_dict" | "bare_list" | "typed_map" | "typed_list" | "opaque"
export type BoundaryClassification =
  "named_record" | "keyed_map" | "typed_collection" | "opaque_payload" | "ambiguous"

export interface BoundaryAudit {
  id: string
  file: string
  line: number
  name: string
  ownerName?: string
  memberKind: "return" | "field"
  scope: BoundaryScope
  returnType: string
  shape: BoundaryShape
  classification: BoundaryClassification
  returnKeysets: string[][]
  dynamicMapSignals: string[]
}

export interface BoundaryRegistryEntry {
  /** Stable `relative/path#symbol:return` identity from the audit. */
  id: string
  /** Opaque values are exceptional; ordinary maps state their value type in Harn. */
  kind: "keyed_map" | "opaque_payload"
  /** A generic map or unknown; bare dictionaries are never registry-exempted. */
  returnType: string
  /** Owning module or team; this is a decision record, not a suppress pragma. */
  owner: string
  /** Why this boundary cannot expose a closed product contract yet. */
  reason: string
  /** Focused test proving the opaque handoff is still intentional. */
  test: string
}

export interface BoundaryRegistry {
  schemaVersion: 1
  entries: BoundaryRegistryEntry[]
}

export interface BoundaryViolation {
  id: string
  message: string
}

export interface BoundaryCheckReport {
  total: number
  bare: number
  namedRecordCandidates: number
  keyedMapCandidates: number
  opaquePayloads: number
  violations: BoundaryViolation[]
}

const PRIORITY_TARGETS: PriorityTarget[] = [
  {
    name: "ExecutionFrame",
    description:
      "Hot-path execution state threaded through intake, context building, and agenda selection.",
    functionNames: ["execution_frame", "build_agenda", "run_agenda_loop", "build_agent_context"],
    paramNames: ["frame"],
    fileHints: ["runtime/pipeline.harn", "context/agenda.harn", "context/builder.harn"],
  },
  {
    name: "EvidenceItem",
    description:
      "Typed evidence records described in the `context/primitives/` subtree and consumed by agenda/context helpers.",
    functionNames: [
      "typed_evidence_item",
      "select_evidence",
      "agenda_evidence_id",
      "agenda_render_evidence_summary",
      "required_context_evidence",
    ],
    paramNames: ["item"],
    fileHints: ["context/primitives/", "context/agenda.harn", "context/builder.harn"],
  },
  {
    name: "LaneContract",
    description:
      "Execution contract / lane policy dicts that drive context, workflow, and drift checks.",
    functionNames: [
      "execution_contract_from_intake",
      "execution_contract",
      "check_lane_matches_shape",
      "check_target_present",
      "check_first_action_budget",
      "check_no_premature_discovery",
      "check_scoped_verification",
      "check_stage_sequence",
    ],
    paramNames: ["contract"],
    fileHints: ["runtime/pipeline.harn", "runtime/transcript-drift.harn", "context/builder.harn"],
  },
  {
    name: "InvestigationAgendaItem",
    description: "Agenda blocker/question items normalized and mutated inside `agenda.harn`.",
    functionNames: [
      "agenda_normalize_item",
      "agenda_synthesize_answer",
      "answer_next",
      "agenda_summary",
    ],
    paramNames: ["item"],
    fileHints: ["context/agenda.harn"],
  },
  {
    name: "CheckpointArtifact",
    description: "Persisted agenda / workflow artifact payloads used across run records.",
    functionNames: ["agenda_summary", "agenda_run_metadata"],
    paramNames: ["artifact", "item"],
    fileHints: ["context/agenda.harn", "runtime/workflow.harn", "runtime/transcript-drift.harn"],
  },
  {
    name: "ToolCallResult",
    description: "Structured tool-result envelopes reconstructed in bundle/reflection code paths.",
    functionNames: [
      "normalized_bundle_op",
      "run_child",
      "scan_tool_results_from_messages",
      "build_tool_summary_from_trace_spans",
    ],
    paramNames: ["op", "span", "result"],
    fileHints: ["index/bundle.harn", "runtime/reflection.harn", "host/tools.harn"],
  },
  {
    name: "LLMCallMetadata",
    description:
      "Harn-side representation parallel to Swift metadata for model calls and token budgets.",
    functionNames: ["selected_model_override", "apply_selected_model"],
    paramNames: ["options", "response"],
    fileHints: ["runtime/model-selection.harn", "context/agenda.harn", "runtime/reflection.harn"],
  },
  {
    name: "DriftScorecard",
    description: "Transcript drift check results and analyzer summary payloads.",
    functionNames: [
      "check_lane_matches_shape",
      "check_target_present",
      "check_no_unknown_tools",
      "check_tool_stability",
      "check_first_action_budget",
      "check_no_premature_discovery",
      "check_scoped_verification",
      "check_repair_from_verifier",
      "check_stage_sequence",
      "analyze_transcript_drift",
    ],
    paramNames: ["result"],
    fileHints: ["runtime/transcript-drift.harn"],
  },
  {
    name: "RubricScore",
    description: "Strict scoring payloads for rubric/eval-style reasoning.",
    functionNames: [],
    paramNames: ["score"],
    fileHints: ["runtime/transcript-drift.harn", "runtime/reflection.harn"],
  },
  {
    name: "SubAgentResult",
    description: "Nested-agent summary payloads returned from the subagent tool.",
    functionNames: ["subagent_handler"],
    paramNames: ["result"],
    fileHints: ["tools/surface.harn"],
  },
]

function rel(targetPath: string): string {
  return path.relative(ROOT_DIR, targetPath) || "."
}

function collectFiles(root: string, ext: string): string[] {
  const files: string[] = []
  const stack = [root]
  while (stack.length > 0) {
    const current = stack.pop()
    if (!current || !fs.existsSync(current)) {
      continue
    }
    const stat = fs.statSync(current)
    if (stat.isDirectory()) {
      for (const entry of fs.readdirSync(current)) {
        stack.push(path.join(current, entry))
      }
      continue
    }
    if (current.endsWith(ext)) {
      files.push(current)
    }
  }
  return files.sort()
}

function lineNumberFor(source: string, offset: number): number {
  let line = 1
  for (let index = 0; index < offset && index < source.length; index += 1) {
    if (source.charCodeAt(index) === 10) {
      line += 1
    }
  }
  return line
}

function isIdentStart(ch: string): boolean {
  return /[A-Za-z_]/.test(ch)
}

function isIdent(ch: string): boolean {
  return /[A-Za-z0-9_]/.test(ch)
}

function consumeString(source: string, start: number, quote: string): number {
  let index = start + 1
  let escaped = false
  while (index < source.length) {
    const ch = source[index]
    if (escaped) {
      escaped = false
    } else if (ch === "\\") {
      escaped = true
    } else if (ch === quote) {
      return index
    }
    index += 1
  }
  return source.length - 1
}

function skipTrivia(source: string, start: number): number {
  let index = start
  while (index < source.length) {
    if (/\s/.test(source[index])) {
      index += 1
      continue
    }
    if (source[index] === "/" && source[index + 1] === "/") {
      index += 2
      while (index < source.length && source[index] !== "\n") {
        index += 1
      }
      continue
    }
    if (source[index] === "/" && source[index + 1] === "*") {
      index += 2
      while (index + 1 < source.length && !(source[index] === "*" && source[index + 1] === "/")) {
        index += 1
      }
      index = Math.min(index + 2, source.length)
      continue
    }
    break
  }
  return index
}

function findMatching(source: string, openIndex: number, open: string, close: string): number {
  let depth = 0
  let index = openIndex
  while (index < source.length) {
    const ch = source[index]
    if (ch === '"' || ch === "'" || ch === "`") {
      index = consumeString(source, index, ch)
      index += 1
      continue
    }
    if (ch === "/" && source[index + 1] === "/") {
      index += 2
      while (index < source.length && source[index] !== "\n") {
        index += 1
      }
      continue
    }
    if (ch === "/" && source[index + 1] === "*") {
      index += 2
      while (index + 1 < source.length && !(source[index] === "*" && source[index + 1] === "/")) {
        index += 1
      }
      index = Math.min(index + 2, source.length)
      continue
    }
    if (ch === open) {
      depth += 1
    } else if (ch === close) {
      depth -= 1
      if (depth === 0) {
        return index
      }
    }
    index += 1
  }
  return -1
}

function splitTopLevel(text: string, delimiter: string): string[] {
  const parts: string[] = []
  let start = 0
  let roundDepth = 0
  let squareDepth = 0
  let curlyDepth = 0
  let index = 0
  while (index < text.length) {
    const ch = text[index]
    if (ch === '"' || ch === "'") {
      index = consumeString(text, index, ch)
      index += 1
      continue
    }
    if (ch === "/" && text[index + 1] === "/") {
      index += 2
      while (index < text.length && text[index] !== "\n") {
        index += 1
      }
      continue
    }
    if (ch === "/" && text[index + 1] === "*") {
      index += 2
      while (index + 1 < text.length && !(text[index] === "*" && text[index + 1] === "/")) {
        index += 1
      }
      index = Math.min(index + 2, text.length)
      continue
    }
    if (ch === "(") {
      roundDepth += 1
    } else if (ch === ")") {
      roundDepth -= 1
    } else if (ch === "[") {
      squareDepth += 1
    } else if (ch === "]") {
      squareDepth -= 1
    } else if (ch === "{") {
      curlyDepth += 1
    } else if (ch === "}") {
      curlyDepth -= 1
    } else if (ch === delimiter && roundDepth === 0 && squareDepth === 0 && curlyDepth === 0) {
      parts.push(text.slice(start, index).trim())
      start = index + 1
    }
    index += 1
  }
  const tail = text.slice(start).trim()
  if (tail) {
    parts.push(tail)
  }
  return parts
}

/** Split a record type without treating the comma inside `dict<K, V>` as a field boundary. */
function splitRecordTypeFields(text: string): string[] {
  const parts: string[] = []
  let start = 0
  let roundDepth = 0
  let squareDepth = 0
  let curlyDepth = 0
  let angleDepth = 0
  let index = 0
  while (index < text.length) {
    const ch = text[index]
    if (ch === '"' || ch === "'") {
      index = consumeString(text, index, ch) + 1
      continue
    }
    if (ch === "/" && text[index + 1] === "/") {
      index += 2
      while (index < text.length && text[index] !== "\n") index += 1
      continue
    }
    if (ch === "/" && text[index + 1] === "*") {
      index += 2
      while (index + 1 < text.length && !(text[index] === "*" && text[index + 1] === "/")) {
        index += 1
      }
      index = Math.min(index + 2, text.length)
      continue
    }
    if (ch === "(") roundDepth += 1
    else if (ch === ")") roundDepth -= 1
    else if (ch === "[") squareDepth += 1
    else if (ch === "]") squareDepth -= 1
    else if (ch === "{") curlyDepth += 1
    else if (ch === "}") curlyDepth -= 1
    else if (ch === "<") angleDepth += 1
    else if (ch === ">") angleDepth -= 1
    else if (
      ch === "," &&
      roundDepth === 0 &&
      squareDepth === 0 &&
      curlyDepth === 0 &&
      angleDepth === 0
    ) {
      parts.push(text.slice(start, index).trim())
      start = index + 1
    }
    index += 1
  }
  const tail = text.slice(start).trim()
  if (tail) parts.push(tail)
  return parts
}

export function extractTopLevelDictKeys(dictLiteral: string): string[] {
  const source = dictLiteral.trim()
  if (!source.startsWith("{")) {
    return []
  }
  const keys: string[] = []
  const seen = new Set<string>()
  let index = 1
  let depth = 1
  let roundDepth = 0
  let squareDepth = 0
  while (index < source.length - 1) {
    const ch = source[index]
    if (ch === '"' || ch === "'") {
      const end = consumeString(source, index, ch)
      const next = skipTrivia(source, end + 1)
      if (depth === 1 && roundDepth === 0 && squareDepth === 0 && source[next] === ":") {
        const key = source.slice(index + 1, end)
        if (key && !seen.has(key)) {
          seen.add(key)
          keys.push(key)
        }
      }
      index = end + 1
      continue
    }
    if (ch === "/" && source[index + 1] === "/") {
      index += 2
      while (index < source.length && source[index] !== "\n") {
        index += 1
      }
      continue
    }
    if (ch === "/" && source[index + 1] === "*") {
      index += 2
      while (index + 1 < source.length && !(source[index] === "*" && source[index + 1] === "/")) {
        index += 1
      }
      index = Math.min(index + 2, source.length)
      continue
    }
    if (ch === "{") {
      depth += 1
      index += 1
      continue
    }
    if (ch === "}") {
      depth -= 1
      index += 1
      continue
    }
    if (ch === "(") {
      roundDepth += 1
      index += 1
      continue
    }
    if (ch === ")") {
      roundDepth -= 1
      index += 1
      continue
    }
    if (ch === "[") {
      squareDepth += 1
      index += 1
      continue
    }
    if (ch === "]") {
      squareDepth -= 1
      index += 1
      continue
    }
    if (depth === 1 && roundDepth === 0 && squareDepth === 0 && isIdentStart(ch)) {
      let end = index + 1
      while (end < source.length && isIdent(source[end])) {
        end += 1
      }
      const next = skipTrivia(source, end)
      if (source[next] === ":") {
        const key = source.slice(index, end)
        if (!seen.has(key)) {
          seen.add(key)
          keys.push(key)
        }
      }
      index = end
      continue
    }
    index += 1
  }
  return keys
}

function extractDictLiterals(body: string): string[][] {
  const keysets: string[][] = []
  const seen = new Set<string>()
  let index = 0
  while (index < body.length) {
    const ch = body[index]
    if (ch === '"' || ch === "'") {
      index = consumeString(body, index, ch)
      index += 1
      continue
    }
    if (ch === "/" && body[index + 1] === "/") {
      index += 2
      while (index < body.length && body[index] !== "\n") {
        index += 1
      }
      continue
    }
    if (ch === "/" && body[index + 1] === "*") {
      index += 2
      while (index + 1 < body.length && !(body[index] === "*" && body[index + 1] === "/")) {
        index += 1
      }
      index = Math.min(index + 2, body.length)
      continue
    }
    if (ch === "{") {
      const end = findMatching(body, index, "{", "}")
      if (end < 0) {
        break
      }
      const literal = body.slice(index, end + 1)
      const keys = extractTopLevelDictKeys(literal)
      if (keys.length > 0) {
        const id = keys.join("|")
        if (!seen.has(id)) {
          seen.add(id)
          keysets.push(keys)
        }
      }
      index = end + 1
      continue
    }
    index += 1
  }
  return keysets
}

function maskTriviaAndStrings(source: string): string {
  // Keep UTF-16 offsets aligned with source.slice(), including after emoji.
  const chars = source.split("")
  let index = 0
  while (index < source.length) {
    const ch = source[index]
    if (ch === '"' || ch === "'" || ch === "`") {
      const end = consumeString(source, index, ch)
      for (let cursor = index; cursor <= end && cursor < chars.length; cursor += 1) {
        if (chars[cursor] !== "\n") chars[cursor] = " "
      }
      index = end + 1
      continue
    }
    if (ch === "/" && source[index + 1] === "/") {
      let end = index + 2
      while (end < source.length && source[end] !== "\n") end += 1
      for (let cursor = index; cursor < end; cursor += 1) chars[cursor] = " "
      index = end
      continue
    }
    if (ch === "/" && source[index + 1] === "*") {
      let end = index + 2
      while (end + 1 < source.length && !(source[end] === "*" && source[end + 1] === "/")) {
        end += 1
      }
      end = Math.min(end + 2, source.length)
      for (let cursor = index; cursor < end; cursor += 1) {
        if (chars[cursor] !== "\n") chars[cursor] = " "
      }
      index = end
      continue
    }
    index += 1
  }
  return chars.join("")
}

function extractReturnKeysets(body: string, maskedBody = maskTriviaAndStrings(body)): string[][] {
  const keysets: string[][] = []
  const seen = new Set<string>()
  for (const match of maskedBody.matchAll(/\breturn\b/g)) {
    let index = skipTrivia(body, (match.index ?? 0) + match[0].length)
    const searchLimit = Math.min(body.length, index + 400)
    while (index < searchLimit) {
      const ch = body[index]
      if (ch === '"' || ch === "'") {
        index = consumeString(body, index, ch)
        index += 1
        continue
      }
      if (ch === "/" && body[index + 1] === "/") {
        index += 2
        while (index < body.length && body[index] !== "\n") {
          index += 1
        }
        continue
      }
      if (ch === "/" && body[index + 1] === "*") {
        index += 2
        while (index + 1 < body.length && !(body[index] === "*" && body[index + 1] === "/")) {
          index += 1
        }
        index = Math.min(index + 2, body.length)
        continue
      }
      if (ch === "{") {
        const end = findMatching(body, index, "{", "}")
        if (end < 0) {
          break
        }
        const keys = extractTopLevelDictKeys(body.slice(index, end + 1))
        if (keys.length > 0) {
          const id = keys.join("|")
          if (!seen.has(id)) {
            seen.add(id)
            keysets.push(keys)
          }
        }
        break
      }
      index += 1
    }
  }
  return keysets
}

/**
 * Static return keysets identify records. When a function instead returns a
 * named accumulator, detect the ordinary map operations that make it a real
 * keyed collection. This is intentionally conservative: an undecidable source
 * shape remains `ambiguous` and has to be made explicit by the owner.
 */
function extractReturnMapSignals(body: string, maskedBody = maskTriviaAndStrings(body)): string[] {
  const returnedNames = new Set<string>()
  for (const match of maskedBody.matchAll(/\breturn\s+([A-Za-z_][A-Za-z0-9_]*)\b/g)) {
    const name = match[1]
    if (!["true", "false", "nil"].includes(name)) {
      returnedNames.add(name)
    }
  }
  const signals = new Set<string>()
  for (const name of returnedNames) {
    // A quoted subscript is a record field spelled with brackets; a computed
    // subscript is the evidence required for a typed keyed map.
    for (const match of maskedBody.matchAll(new RegExp(`\\b${name}\\s*\\[`, "g"))) {
      const bracket = (match.index ?? 0) + match[0].lastIndexOf("[")
      let cursor = bracket + 1
      while (cursor < body.length && /\s/.test(body[cursor])) cursor += 1
      if (body[cursor] !== '"' && body[cursor] !== "'") {
        signals.add("dynamic_subscript")
      }
    }
    if (new RegExp(`\\bkeys\\s*\\(\\s*${name}\\s*\\)`).test(maskedBody)) {
      signals.add("keys()")
    }
    if (new RegExp(`\\b${name}\\s*=\\s*${name}\\s*\\+\\s*\\{\\s*\\[`).test(maskedBody)) {
      signals.add("computed_merge")
    }
  }
  return [...signals].sort()
}

function countRegexMatches(source: string, pattern: RegExp): number {
  let count = 0
  for (const _match of source.matchAll(pattern)) {
    count += 1
  }
  return count
}

function normalizeSignature(signature: string): string {
  return signature.replace(/\s+/g, " ").trim()
}

function findFunctionBodyOpen(maskedSource: string, closeParen: number): number {
  let cursor = closeParen + 1
  while (cursor < maskedSource.length && /\s/.test(maskedSource[cursor])) cursor += 1
  if (maskedSource.slice(cursor, cursor + 2) === "->") {
    cursor += 2
    while (cursor < maskedSource.length && /\s/.test(maskedSource[cursor])) cursor += 1
    if (maskedSource[cursor] === "{") {
      const recordTypeClose = findMatching(maskedSource, cursor, "{", "}")
      if (recordTypeClose < 0) return -1
      cursor = recordTypeClose + 1
    }
  }
  return maskedSource.indexOf("{", cursor)
}

export function extractFunctions(source: string, filePath = "inline.harn"): FunctionAudit[] {
  const results: FunctionAudit[] = []
  const maskedSource = maskTriviaAndStrings(source)
  const fnRegex = /\b(?:pub\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/g
  for (const match of maskedSource.matchAll(fnRegex)) {
    const name = match[1]
    const fnStart = match.index ?? 0
    const openParen = source.indexOf("(", fnStart)
    if (openParen < 0) {
      continue
    }
    const closeParen = findMatching(source, openParen, "(", ")")
    if (closeParen < 0) {
      continue
    }
    const bodyOpen = findFunctionBodyOpen(maskedSource, closeParen)
    if (bodyOpen < 0) {
      continue
    }
    const bodyClose = findMatching(source, bodyOpen, "{", "}")
    if (bodyClose < 0) {
      continue
    }
    const signatureText = normalizeSignature(source.slice(fnStart, bodyOpen).trim())
    const paramsText = source.slice(openParen + 1, closeParen)
    const body = source.slice(bodyOpen + 1, bodyClose)
    const maskedBody = maskedSource.slice(bodyOpen + 1, bodyClose)
    const params = splitTopLevel(paramsText, ",")
    const dictParams: DictParamAudit[] = []
    for (const part of params) {
      const paramMatch = part.match(/^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([^=]+?)(?:\s*=\s*(.+))?$/s)
      if (!paramMatch) {
        continue
      }
      const paramName = paramMatch[1]
      const typeText = paramMatch[2].trim()
      if (!/\bdict\b/.test(typeText)) {
        continue
      }
      const fieldMatches = maskedBody.matchAll(
        new RegExp(`\\b${paramName}\\?\\.([A-Za-z_][A-Za-z0-9_]*)`, "g"),
      )
      const fieldNames = [
        ...new Set([...fieldMatches].map((entry) => entry[1]).filter(Boolean)),
      ].sort()
      const optionalAccessCount = countRegexMatches(
        maskedBody,
        new RegExp(`\\b${paramName}\\?\\.([A-Za-z_][A-Za-z0-9_]*)`, "g"),
      )
      const dynamicKeySignals: string[] = []
      if (new RegExp(`\\b${paramName}\\s*\\[`, "m").test(maskedBody)) {
        dynamicKeySignals.push("subscript")
      }
      if (new RegExp(`\\bkeys\\s*\\(\\s*${paramName}\\s*\\)`, "m").test(maskedBody)) {
        dynamicKeySignals.push("keys()")
      }
      if (new RegExp(`\\b${paramName}\\s*=\\s*${paramName}\\s*\\+\\s*\\{`, "m").test(maskedBody)) {
        dynamicKeySignals.push("merged_literal")
      }
      dictParams.push({
        name: paramName,
        fieldNames,
        optionalAccessCount,
        dynamicKeySignals,
      })
    }
    const returnTypeMatch = signatureText.match(/\)\s*->\s*(.+)$/)
    const returnType = returnTypeMatch?.[1]?.trim() ?? ""
    const returnsDict = /\bdict\b/.test(returnType)
    const dictLiterals = extractDictLiterals(body)
    const returnKeysets = extractReturnKeysets(body, maskedBody).filter(
      (keyset) => keyset.length >= 2,
    )
    const returnMapSignals = extractReturnMapSignals(body, maskedBody)
    const fieldFanout = Math.max(0, ...dictParams.map((param) => param.fieldNames.length))
    const structLikeSignals =
      dictParams.filter((param) => param.fieldNames.length >= 3).length +
      returnKeysets.filter((keys) => keys.length >= 4).length
    const dynamicSignals = dictParams.filter((param) => param.dynamicKeySignals.length > 0).length
    const structLikeScore =
      fieldFanout * 4 +
      returnKeysets.reduce((sum, keys) => sum + keys.length, 0) +
      countRegexMatches(body, /\?\.[A-Za-z_][A-Za-z0-9_]*/g)
    let shapeKind: "struct_like" | "mixed" | "map_like" = "map_like"
    if (structLikeSignals > 0 || fieldFanout >= 4) {
      shapeKind = dynamicSignals > 0 ? "mixed" : "struct_like"
    } else if (fieldFanout >= 2 || returnKeysets.some((keys) => keys.length >= 2)) {
      shapeKind = dynamicSignals > 0 ? "mixed" : "struct_like"
    } else if (dynamicSignals > 0) {
      shapeKind = "map_like"
    }
    results.push({
      file: rel(filePath),
      line: lineNumberFor(source, fnStart),
      name,
      signature: signatureText,
      returnType,
      returnsDict,
      optionalChainCount: countRegexMatches(maskedBody, /\?\.[A-Za-z_][A-Za-z0-9_]*/g),
      dictParams,
      returnKeysets,
      returnMapSignals,
      structLikeScore,
      shapeKind,
    })
  }
  return results
}

function extractPublicRecordAliasFields(
  source: string,
  filePath: string,
): StructFieldAudit[] {
  const results: StructFieldAudit[] = []
  const maskedSource = maskTriviaAndStrings(source)
  const aliasRegex = /\bpub\s+type\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*\{/g
  for (const match of maskedSource.matchAll(aliasRegex)) {
    const structName = match[1]
    const aliasStart = match.index ?? 0
    const bodyOpen = maskedSource.indexOf("{", aliasStart)
    if (bodyOpen < 0) continue
    const bodyClose = findMatching(maskedSource, bodyOpen, "{", "}")
    if (bodyClose < 0) continue
    const body = source.slice(bodyOpen + 1, bodyClose)
    let searchOffset = 0
    for (const rawPart of splitRecordTypeFields(body)) {
      const partOffset = body.indexOf(rawPart, searchOffset)
      if (partOffset >= 0) searchOffset = partOffset + rawPart.length
      const fieldStart = skipTrivia(rawPart, 0)
      const part = rawPart.slice(fieldStart).trim()
      const field = part.match(/^([A-Za-z_][A-Za-z0-9_]*)\??\s*:\s*(.+)$/s)
      if (!field) continue
      results.push({
        file: rel(filePath),
        line: lineNumberFor(source, bodyOpen + 1 + Math.max(0, partOffset) + fieldStart),
        structName,
        fieldName: field[1],
        fieldType: normalizeSignature(field[2]),
      })
    }
  }
  return results
}

/**
 * Extract public record fields without treating commented/string examples as
 * declarations. Harn's canonical record spelling is `pub type Name = {...}`;
 * `pub struct` remains supported for older modules.
 */
export function extractPublicStructFields(
  source: string,
  filePath = "inline.harn",
): StructFieldAudit[] {
  const results: StructFieldAudit[] = []
  const maskedSource = maskTriviaAndStrings(source)
  const structRegex = /\bpub\s+struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*\{/g
  for (const match of maskedSource.matchAll(structRegex)) {
    const structName = match[1]
    const structStart = match.index ?? 0
    const bodyOpen = maskedSource.indexOf("{", structStart)
    if (bodyOpen < 0) continue
    const bodyClose = findMatching(maskedSource, bodyOpen, "{", "}")
    if (bodyClose < 0) continue
    const body = source.slice(bodyOpen + 1, bodyClose)
    let offset = bodyOpen + 1
    for (const line of body.split("\n")) {
      const field = line.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)\??\s*:\s*(.+?)\s*,?\s*$/)
      if (field) {
        results.push({
          file: rel(filePath),
          line: lineNumberFor(source, offset),
          structName,
          fieldName: field[1],
          fieldType: normalizeSignature(field[2]),
        })
      }
      offset += line.length + 1
    }
  }
  results.push(...extractPublicRecordAliasFields(source, filePath))
  return results
}

/** Public type aliases are resolved when they wrap an otherwise open field shape. */
export function extractPublicTypeAliases(source: string): TypeAliasAudit[] {
  const maskedSource = maskTriviaAndStrings(source)
  const aliases: TypeAliasAudit[] = []
  const aliasRegex = /\bpub\s+type\s+([A-Za-z_][A-Za-z0-9_]*)\s*=/g
  for (const match of maskedSource.matchAll(aliasRegex)) {
    const equals = maskedSource.indexOf("=", match.index ?? 0)
    if (equals < 0) continue
    const typeStart = skipTrivia(source, equals + 1)
    let typeEnd = source.indexOf("\n", typeStart)
    if (typeEnd < 0) typeEnd = source.length
    if (source[typeStart] === "{") {
      const recordEnd = findMatching(source, typeStart, "{", "}")
      if (recordEnd < 0) continue
      typeEnd = recordEnd + 1
    }
    aliases.push({
      name: match[1],
      type: normalizeSignature(source.slice(typeStart, typeEnd)),
    })
  }
  return aliases
}

function auditFiles(functions: FunctionAudit[]): FileAudit[] {
  const byFile = new Map<string, FunctionAudit[]>()
  for (const fn of functions) {
    if (!byFile.has(fn.file)) {
      byFile.set(fn.file, [])
    }
    byFile.get(fn.file)?.push(fn)
  }
  const audits: FileAudit[] = []
  for (const [file, entries] of byFile.entries()) {
    const dictFunctionCount = entries.filter(
      (entry) => entry.returnsDict || entry.dictParams.length > 0,
    ).length
    const structLikeFunctionCount = entries.filter((entry) => entry.shapeKind !== "map_like").length
    const optionalChainCount = entries.reduce((sum, entry) => sum + entry.optionalChainCount, 0)
    const highestFieldFanout = Math.max(
      0,
      ...entries.flatMap((entry) => entry.dictParams.map((param) => param.fieldNames.length)),
    )
    const score = optionalChainCount + structLikeFunctionCount * 6 + highestFieldFanout * 3
    audits.push({
      file,
      functionCount: entries.length,
      dictFunctionCount,
      structLikeFunctionCount,
      optionalChainCount,
      highestFieldFanout,
      score,
    })
  }
  return audits.sort(
    (left, right) => right.score - left.score || left.file.localeCompare(right.file),
  )
}

function uniqueKeysets(keysets: string[][]): string[][] {
  const seen = new Set<string>()
  const unique: string[][] = []
  for (const keyset of keysets) {
    const id = keyset.join("|")
    if (seen.has(id)) {
      continue
    }
    seen.add(id)
    unique.push(keyset)
  }
  return unique
}

function auditPriorityTargets(functions: FunctionAudit[]): PriorityTargetAudit[] {
  return PRIORITY_TARGETS.map((target) => {
    const matches = functions
      .filter((fn) => {
        const nameHit = target.functionNames.includes(fn.name)
        const fileHit = target.fileHints.some((hint) => fn.file.endsWith(hint))
        const paramHit = fn.dictParams.some((param) => target.paramNames.includes(param.name))
        return nameHit || (fileHit && paramHit)
      })
      .sort(
        (left, right) =>
          right.structLikeScore - left.structLikeScore || left.file.localeCompare(right.file),
      )
    const uniqueFields = [
      ...new Set(
        matches.flatMap((fn) =>
          fn.dictParams
            .filter((param) => target.paramNames.includes(param.name))
            .flatMap((param) => param.fieldNames),
        ),
      ),
    ].sort()
    const optionalChainCount = matches.reduce((sum, fn) => sum + fn.optionalChainCount, 0)
    const returnKeysets = uniqueKeysets(matches.flatMap((fn) => fn.returnKeysets))
    return {
      name: target.name,
      description: target.description,
      matches,
      uniqueFields,
      optionalChainCount,
      returnKeysets,
    }
  })
}

export function buildAudit(): AuditResult {
  const files = collectFiles(LIB_DIR, ".harn")
  const sources = files.map((filePath) => ({ filePath, source: fs.readFileSync(filePath, "utf8") }))
  const functions = sources.flatMap(({ filePath, source }) => {
    return extractFunctions(source, filePath)
  })
  const structFields = sources.flatMap(({ filePath, source }) =>
    extractPublicStructFields(source, filePath),
  )
  const typeAliases = sources.flatMap(({ source }) => extractPublicTypeAliases(source))
  const dictFunctions = functions.filter((fn) => fn.returnsDict || fn.dictParams.length > 0)
  const topFiles = auditFiles(functions).slice(0, 15)
  const priorityTargets = auditPriorityTargets(dictFunctions)
  return {
    filesScanned: files.length,
    functionCount: functions.length,
    dictFunctionCount: dictFunctions.length,
    structLikeFunctionCount: dictFunctions.filter((fn) => fn.shapeKind !== "map_like").length,
    optionalChainCount: dictFunctions.reduce((sum, fn) => sum + fn.optionalChainCount, 0),
    topFiles,
    priorityTargets,
    boundaryFunctions: functions,
    boundaryStructFields: structFields,
    boundaryTypeAliases: typeAliases,
    functions: dictFunctions.sort(
      (left, right) =>
        right.structLikeScore - left.structLikeScore || left.file.localeCompare(right.file),
    ),
  }
}

function normalizedType(type: string): string {
  return type.replace(/\s+/g, "")
}

function boundaryScopeForOwner(file: string, name: string): BoundaryScope | undefined {
  if (file.includes("Sources/BurinCore/Resources/pipelines/lib/host/")) {
    return "host"
  }
  const durableOwner =
    /(?:artifact|checkpoint|receipt|envelope|manifest|sidecar|provenance|verdict)/
  if (durableOwner.test(name) || durableOwner.test(file)) {
    return "durable"
  }
  return undefined
}

function boundaryScopeFor(fn: FunctionAudit): BoundaryScope | undefined {
  if (!fn.signature.startsWith("pub fn ")) return undefined
  return boundaryScopeForOwner(fn.file, fn.name)
}

function resolveTypeAliases(type: string, aliases: TypeAliasAudit[]): string {
  const byName = new Map<string, string>()
  const conflicts = new Set<string>()
  for (const alias of aliases) {
    const existing = byName.get(alias.name)
    if (existing && normalizedType(existing) !== normalizedType(alias.type)) {
      conflicts.add(alias.name)
      continue
    }
    byName.set(alias.name, alias.type)
  }
  for (const conflict of conflicts) byName.delete(conflict)
  let resolved = type
  for (let pass = 0; pass < 8; pass += 1) {
    let changed = false
    resolved = resolved.replace(/\b[A-Za-z_][A-Za-z0-9_]*\b/g, (token) => {
      const replacement = byName.get(token)
      if (!replacement) return token
      changed = true
      return replacement
    })
    if (!changed) break
  }
  return resolved
}

/**
 * Resolve only a boundary's outer alias. Expanding named record elements inside
 * `list<Record>` would incorrectly make the collection itself opaque; the
 * reachable-record walk audits those nested fields at their actual owner.
 */
function resolveBoundaryType(type: string, aliases: TypeAliasAudit[]): string {
  const byName = new Map<string, string>()
  const conflicts = new Set<string>()
  for (const alias of aliases) {
    const existing = byName.get(alias.name)
    if (existing && normalizedType(existing) !== normalizedType(alias.type)) {
      conflicts.add(alias.name)
      continue
    }
    byName.set(alias.name, alias.type)
  }
  for (const conflict of conflicts) byName.delete(conflict)
  let resolved = type.trim()
  for (let pass = 0; pass < 8; pass += 1) {
    const match = resolved.match(/^([A-Za-z_][A-Za-z0-9_]*)(\?)?$/)
    if (!match) break
    const replacement = byName.get(match[1])
    if (!replacement) break
    resolved = `${replacement}${match[2] ?? ""}`
  }
  return resolved
}

const PRIORITY_CONTRACT_STRUCTS = new Set([
  "ExecutionFrame",
  "LaneContract",
  "InvestigationAgendaItem",
  "CheckpointArtifact",
  "ToolCallResult",
  "DriftScorecard",
  "EditDispatchRequest",
  "WorkflowRunRecord",
  "SymbolGroundingDecision",
  "HostVerificationResult",
  "HostVerificationWriteEpoch",
  "HostVerifyFailedClause",
])

function reachableStructScopes(
  functions: FunctionAudit[],
  fields: StructFieldAudit[],
  aliases: TypeAliasAudit[],
): Map<string, BoundaryScope> {
  const structNames = new Set(fields.map((field) => field.structName))
  const scopes = new Map<string, BoundaryScope>()
  const seed = (name: string, scope: BoundaryScope): void => {
    if (structNames.has(name) && !scopes.has(name)) scopes.set(name, scope)
  }
  for (const name of PRIORITY_CONTRACT_STRUCTS) seed(name, "durable")
  for (const field of fields) {
    const scope = boundaryScopeForOwner(field.file, field.structName)
    if (scope) seed(field.structName, scope)
  }
  for (const fn of functions) {
    const scope = boundaryScopeFor(fn)
    if (!scope) continue
    const resolved = resolveTypeAliases(fn.returnType, aliases)
    for (const type of [fn.returnType, resolved]) {
      for (const token of type.match(/\b[A-Za-z_][A-Za-z0-9_]*\b/g) ?? []) seed(token, scope)
    }
  }
  let changed = true
  while (changed) {
    changed = false
    for (const field of fields) {
      const scope = scopes.get(field.structName)
      if (!scope) continue
      const resolved = resolveTypeAliases(field.fieldType, aliases)
      for (const type of [field.fieldType, resolved]) {
        for (const token of type.match(/\b[A-Za-z_][A-Za-z0-9_]*\b/g) ?? []) {
          if (!structNames.has(token) || scopes.has(token)) continue
          scopes.set(token, scope)
          changed = true
        }
      }
    }
  }
  return scopes
}

function boundaryShapeFor(returnType: string): BoundaryShape | undefined {
  const normalized = normalizedType(returnType)
  // Named/inline record aliases are traversed field-by-field by the reachable
  // record census. Do not classify an opaque nested field as the whole return.
  if (normalized.startsWith("{") && (normalized.endsWith("}") || normalized.endsWith("}?"))) {
    return undefined
  }
  if (normalized === "dict" || normalized === "dict?") {
    return "bare_dict"
  }
  if (normalized === "list" || normalized === "list?") {
    return "bare_list"
  }
  if (/^dict<.+>\??$/.test(normalized)) {
    return "typed_map"
  }
  if (/^list<.+>\??$/.test(normalized)) {
    return "typed_list"
  }
  const hasBareDict = /(^|[<,|])dict\??(?=$|[>,|])/.test(normalized)
  const hasBareList = /(^|[<,|])list\??(?=$|[>,|])/.test(normalized)
  if (hasBareDict) {
    return "bare_dict"
  }
  if (hasBareList) {
    return "bare_list"
  }
  if (/(^|[<,|])(?:unknown|any)\??(?=$|[>,|])/.test(normalized)) {
    return "opaque"
  }
  return undefined
}

function isGenericDictType(returnType: string): boolean {
  return /^dict<.+>\??$/.test(normalizedType(returnType))
}

function isOpaqueMapType(returnType: string): boolean {
  const normalized = normalizedType(returnType)
  return normalized === "dict<string,unknown>" || normalized === "dict<string,unknown>?"
}

function isOpaqueListType(returnType: string): boolean {
  const normalized = normalizedType(returnType)
  return normalized === "list<unknown>" || normalized === "list<unknown>?"
}

function typedListHasOpenElement(returnType: string): boolean {
  const normalized = normalizedType(returnType).replace(/\?$/, "")
  if (!normalized.startsWith("list<") || !normalized.endsWith(">")) return false
  const element = normalized.slice(5, -1)
  return (
    /(^|[<,|])(?:dict|list)\??(?=$|[>,|])/.test(element) ||
    /(^|[<,|])unknown\??(?=$|[>,|])/.test(element)
  )
}

function typedMapHasOpenValue(returnType: string): boolean {
  const normalized = normalizedType(returnType).replace(/\?$/, "")
  if (!normalized.startsWith("dict<") || !normalized.endsWith(">")) return false
  const body = normalized.slice(5, -1)
  const comma = body.indexOf(",")
  if (comma < 0) return true
  const value = body.slice(comma + 1)
  return (
    /(^|[<,|])(?:dict|list)\??(?=$|[>,|])/.test(value) ||
    /(^|[<,|])(?:unknown|any)\??(?=$|[>,|])/.test(value)
  )
}

function boundaryClassificationFor(
  fn: FunctionAudit,
  shape: BoundaryShape,
): BoundaryClassification {
  if (shape === "opaque") {
    return "opaque_payload"
  }
  if (shape === "bare_list" || shape === "typed_list") {
    return "typed_collection"
  }
  if (fn.returnKeysets.length > 0) {
    return "named_record"
  }
  if (fn.returnMapSignals.length > 0) {
    return "keyed_map"
  }
  return "ambiguous"
}

/**
 * Inventory the product-boundary subset that the broad hotspot report cannot
 * safely ratchet: public host facts and durable artifact projections.
 */
export function auditBoundaries(
  functions: FunctionAudit[],
  structFields: StructFieldAudit[] = [],
  typeAliases: TypeAliasAudit[] = [],
): BoundaryAudit[] {
  const boundaries: BoundaryAudit[] = []
  const structScopes = reachableStructScopes(functions, structFields, typeAliases)
  for (const fn of functions) {
    const scope = boundaryScopeFor(fn)
    const resolvedType = resolveBoundaryType(fn.returnType, typeAliases)
    const shape = boundaryShapeFor(resolvedType)
    if (!scope || !shape) {
      continue
    }
    const dynamicMapSignals = [...new Set(fn.returnMapSignals)].sort()
    boundaries.push({
      id: `${fn.file}#${fn.name}:return`,
      file: fn.file,
      line: fn.line,
      name: fn.name,
      memberKind: "return",
      scope,
      returnType: resolvedType,
      shape,
      classification: boundaryClassificationFor(fn, shape),
      returnKeysets: fn.returnKeysets,
      dynamicMapSignals,
    })
  }
  for (const field of structFields) {
    const scope = structScopes.get(field.structName)
    const resolvedType = resolveBoundaryType(field.fieldType, typeAliases)
    const shape = boundaryShapeFor(resolvedType)
    if (!scope || !shape) continue
    boundaries.push({
      id: `${field.file}#${field.structName}.${field.fieldName}:field`,
      file: field.file,
      line: field.line,
      name: field.fieldName,
      ownerName: field.structName,
      memberKind: "field",
      scope,
      returnType: resolvedType,
      shape,
      classification:
        shape === "opaque"
          ? "opaque_payload"
          : shape === "bare_dict" || shape === "bare_list"
            ? "ambiguous"
            : shape === "typed_list"
              ? "typed_collection"
              : "ambiguous",
      returnKeysets: [],
      dynamicMapSignals: [],
    })
  }
  return boundaries.sort((left, right) => left.id.localeCompare(right.id))
}

function requiredString(value: unknown, label: string): string {
  if (typeof value !== "string" || value.trim() === "") {
    throw `${label} must be a non-empty string`
  }
  return value
}

function requireOnlyKeys(value: Record<string, unknown>, allowed: string[], label: string): void {
  const unknown = Object.keys(value).filter((key) => !allowed.includes(key))
  if (unknown.length > 0) {
    throw `${label} has unknown field(s): ${unknown.join(", ")}`
  }
}

/** Parse the narrow exception registry; malformed policy is a hard failure. */
export function parseBoundaryRegistry(value: unknown): BoundaryRegistry {
  if (!isRecord(value)) {
    throw "boundary registry must contain a JSON object"
  }
  requireOnlyKeys(value, ["schemaVersion", "entries"], "boundary registry")
  if (value.schemaVersion !== 1) {
    throw "boundary registry schemaVersion must be 1"
  }
  if (!Array.isArray(value.entries)) {
    throw "boundary registry entries must be an array"
  }
  const entries: BoundaryRegistryEntry[] = []
  const seen = new Set<string>()
  for (const [index, rawEntry] of value.entries.entries()) {
    const label = `boundary registry entries[${index}]`
    if (!isRecord(rawEntry)) {
      throw `${label} must be an object`
    }
    requireOnlyKeys(rawEntry, ["id", "kind", "returnType", "owner", "reason", "test"], label)
    const id = requiredString(rawEntry.id, `${label}.id`)
    if (seen.has(id)) {
      throw `${label}.id duplicates ${id}`
    }
    seen.add(id)
    const rawKind = requiredString(rawEntry.kind, `${label}.kind`)
    if (rawKind !== "keyed_map" && rawKind !== "opaque_payload") {
      throw `${label}.kind must be keyed_map or opaque_payload`
    }
    const kind: BoundaryRegistryEntry["kind"] = rawKind
    const returnType = requiredString(rawEntry.returnType, `${label}.returnType`)
    const normalizedReturn = normalizedType(returnType)
    if (kind === "keyed_map" && !isGenericDictType(normalizedReturn)) {
      throw `${label}.returnType must be a generic dict for a keyed_map`
    }
    if (
      kind === "opaque_payload" &&
      normalizedReturn !== "unknown" &&
      normalizedReturn !== "unknown?" &&
      !isOpaqueMapType(normalizedReturn) &&
      !isOpaqueListType(normalizedReturn)
    ) {
      throw `${label}.returnType must be unknown, unknown?, dict<string, unknown>, or list<unknown> for opaque_payload`
    }
    entries.push({
      id,
      kind,
      returnType,
      owner: requiredString(rawEntry.owner, `${label}.owner`),
      reason: requiredString(rawEntry.reason, `${label}.reason`),
      test: requiredString(rawEntry.test, `${label}.test`),
    })
  }
  return { schemaVersion: 1, entries }
}

export function readBoundaryRegistry(registryPath = BOUNDARY_REGISTRY_PATH): BoundaryRegistry {
  return parseBoundaryRegistry(JSON.parse(fs.readFileSync(registryPath, "utf8")) as unknown)
}

function bareBoundaryMessage(boundary: BoundaryAudit): string {
  const member = boundary.memberKind === "field" ? "public struct field" : "public boundary"
  if (boundary.shape === "bare_list") {
    return `bare list crosses a ${member}; declare list<T>`
  }
  if (boundary.classification === "named_record") {
    return "fixed-key result crosses a public boundary as dict; return a named struct"
  }
  if (boundary.classification === "keyed_map") {
    return "computed-key result crosses a public boundary as dict; return dict<string, T>"
  }
  return `bare dict crosses a ${member}; choose a named struct or dict<string, T>`
}

/** Field references in canonical pick calls survive the coverage check's string masking. */
export function extractPickFields(source: string): Set<string> {
  const masked = maskTriviaAndStrings(source)
  const fields = new Set<string>()
  for (const match of masked.matchAll(/\bpick\s*\(/g)) {
    // A member with the same name is not the language builtin.
    if (masked.slice(0, match.index).trimEnd().endsWith(".")) continue
    const open = match.index + match[0].lastIndexOf("(")
    const close = findMatching(source, open, "(", ")")
    if (close < 0) continue
    const args = splitTopLevel(source.slice(open + 1, close), ",")
    if (args.length !== 2 || !maskTriviaAndStrings(args[0]).trim()) continue
    const selectors = args[1]
    const arrayStart = skipTrivia(selectors, 0)
    if (selectors[arrayStart] !== "[") continue
    const arrayEnd = findMatching(selectors, arrayStart, "[", "]")
    if (arrayEnd < 0 || skipTrivia(selectors, arrayEnd + 1) !== selectors.length) continue
    const names: string[] = []
    let literal = true
    for (const item of splitTopLevel(selectors.slice(arrayStart + 1, arrayEnd), ",")) {
      const start = skipTrivia(item, 0)
      const name = item.slice(start).match(/^(["'])([A-Za-z_][A-Za-z0-9_]*)\1/)
      if (!name || skipTrivia(item, start + name[0].length) !== item.length) {
        literal = false
        break
      }
      names.push(name[2])
    }
    if (literal) for (const name of names) fields.add(name)
  }
  return fields
}

function registryTestViolation(
  entry: BoundaryRegistryEntry,
  boundary: BoundaryAudit,
): string | undefined {
  const testPath = path.resolve(ROOT_DIR, entry.test)
  const relative = path.relative(ROOT_DIR, testPath)
  const inAuthoritativeRoot =
    !relative.startsWith("..") &&
    (relative.startsWith("Sources/BurinCore/Resources/pipeline-tests/tests/") ||
      relative.startsWith("scripts/tests/"))
  if (!inAuthoritativeRoot || !fs.existsSync(testPath) || !fs.statSync(testPath).isFile()) {
    return "registry test must name an existing file in an authoritative test root"
  }
  const rawSource = fs.readFileSync(testPath, "utf8")
  const source = maskTriviaAndStrings(rawSource)
  const pickFields =
    boundary.memberKind === "field" ? extractPickFields(rawSource) : new Set<string>()
  const names = [boundary.ownerName, boundary.name].filter((name): name is string => Boolean(name))
  const missing = names.filter((name) => {
    const escapedName = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
    return (
      !new RegExp(`\\b${escapedName}\\b`).test(source) &&
      !(name === boundary.name && name !== boundary.ownerName && pickFields.has(name))
    )
  })
  if (missing.length > 0) {
    return `registry test does not name the covered boundary ${boundary.name}`
  }
  return undefined
}

/**
 * Validate the zero-bare-boundary rule and its deliberately tiny exception
 * registry. Registrations cannot waive a bare `dict`: they only document an
 * otherwise opaque or statically-unprovable generic map.
 */
export function checkBoundaries(
  boundaries: BoundaryAudit[],
  registry: BoundaryRegistry,
): BoundaryCheckReport {
  const violations: BoundaryViolation[] = []
  const byId = new Map(boundaries.map((boundary) => [boundary.id, boundary]))
  const registryById = new Map(registry.entries.map((entry) => [entry.id, entry]))

  for (const entry of registry.entries) {
    const boundary = byId.get(entry.id)
    if (!boundary) {
      violations.push({
        id: entry.id,
        message: "registry entry is stale: no scoped public boundary matches",
      })
      continue
    }
    if (normalizedType(boundary.returnType) !== normalizedType(entry.returnType)) {
      violations.push({
        id: entry.id,
        message: `registry return type ${entry.returnType} does not match live ${boundary.returnType}`,
      })
      continue
    }
    const testViolation = registryTestViolation(entry, boundary)
    if (testViolation) {
      violations.push({ id: entry.id, message: testViolation })
    }
    if (boundary.shape === "bare_dict" || boundary.shape === "bare_list") {
      violations.push({
        id: entry.id,
        message: "registry entries cannot exempt bare collections",
      })
      continue
    }
    if (entry.kind === "keyed_map") {
      if (boundary.shape !== "typed_map") {
        violations.push({
          id: entry.id,
          message: "keyed_map registry entry must target dict<string, T>",
        })
      } else if (boundary.classification !== "ambiguous") {
        violations.push({
          id: entry.id,
          message:
            "registry entry is vacuous: static source already proves this is not an ambiguous map",
        })
      }
      continue
    }
    if (
      boundary.shape !== "opaque" &&
      !isOpaqueMapType(boundary.returnType) &&
      !isOpaqueListType(boundary.returnType)
    ) {
      violations.push({
        id: entry.id,
        message: "opaque_payload must target unknown, dict<string, unknown>, or list<unknown>",
      })
    }
  }

  for (const boundary of boundaries) {
    const entry = registryById.get(boundary.id)
    if (boundary.shape === "bare_dict" || boundary.shape === "bare_list") {
      violations.push({
        id: boundary.id,
        message: bareBoundaryMessage(boundary),
      })
      continue
    }
    if (boundary.shape === "typed_list") {
      if (typedListHasOpenElement(boundary.returnType) && !entry) {
        violations.push({
          id: boundary.id,
          message:
            "typed list contains a bare or opaque element; use a named element type, closed generic collection, or register an owning opaque payload",
        })
      }
      continue
    }
    if (boundary.shape === "typed_map") {
      if (typedMapHasOpenValue(boundary.returnType) && !entry) {
        violations.push({
          id: boundary.id,
          message:
            "typed map contains a bare or opaque value; use a closed value type or register the owning opaque/keyed map",
        })
        continue
      }
      if (boundary.classification === "named_record") {
        violations.push({
          id: boundary.id,
          message: "generic map has fixed return keys; return a named struct instead",
        })
      } else if (isOpaqueMapType(boundary.returnType) && !entry) {
        violations.push({
          id: boundary.id,
          message:
            "map has opaque values; add an opaque_payload registry entry or return a closed value type",
        })
      } else if (boundary.classification === "ambiguous" && !entry) {
        violations.push({
          id: boundary.id,
          message:
            "generic map has no computed-key evidence; add a keyed_map registry entry or return a named struct",
        })
      }
      continue
    }
    if (boundary.shape === "opaque" && !entry) {
      violations.push({
        id: boundary.id,
        message: "opaque public payload requires an explicit registry entry with an owning test",
      })
    }
  }

  violations.sort(
    (left, right) => left.id.localeCompare(right.id) || left.message.localeCompare(right.message),
  )
  return {
    total: boundaries.length,
    bare: boundaries.filter(
      (boundary) => boundary.shape === "bare_dict" || boundary.shape === "bare_list",
    ).length,
    namedRecordCandidates: boundaries.filter(
      (boundary) => boundary.classification === "named_record",
    ).length,
    keyedMapCandidates: boundaries.filter((boundary) => boundary.classification === "keyed_map")
      .length,
    opaquePayloads: boundaries.filter((boundary) => boundary.classification === "opaque_payload")
      .length,
    violations,
  }
}

export function buildBoundaryCheckReport(
  audit = buildAudit(),
  registry = readBoundaryRegistry(),
): BoundaryCheckReport {
  return checkBoundaries(
    auditBoundaries(audit.boundaryFunctions, audit.boundaryStructFields, audit.boundaryTypeAliases),
    registry,
  )
}

function markdownForPriorityTarget(target: PriorityTargetAudit): string {
  const lines: string[] = []
  lines.push(`### ${target.name}`)
  lines.push("")
  lines.push(`- ${target.description}`)
  if (target.matches.length === 0) {
    lines.push(
      "- No concrete struct-like Harn function was detected yet in `lib/`; this remains an audit placeholder.",
    )
    lines.push("")
    return lines.join("\n")
  }
  lines.push(`- Candidate functions: ${target.matches.length}`)
  lines.push(`- Optional-chain reads across matches: ${target.optionalChainCount}`)
  if (target.uniqueFields.length > 0) {
    lines.push(`- Observed fields: \`${target.uniqueFields.join("`, `")}\``)
  }
  if (target.returnKeysets.length > 0) {
    const shapes = target.returnKeysets
      .slice(0, 4)
      .map((keys) => `\`${keys.join("`, `")}\``)
      .join("; ")
    lines.push(`- Return-shape keysets: ${shapes}`)
  }
  lines.push("- Primary call sites:")
  for (const fn of target.matches.slice(0, 6)) {
    const paramBits = fn.dictParams
      .filter((param) => param.fieldNames.length > 0)
      .map((param) => `${param.name}={${param.fieldNames.join(", ")}}`)
    const detail = paramBits.length > 0 ? ` — ${paramBits.join("; ")}` : ""
    lines.push(`  - \`${fn.file}:${fn.line}\` \`${fn.name}\`${detail}`)
  }
  lines.push("")
  return lines.join("\n")
}

export function renderMarkdown(audit: AuditResult): string {
  const boundaries = auditBoundaries(
    audit.boundaryFunctions,
    audit.boundaryStructFields,
    audit.boundaryTypeAliases,
  )
  const lines: string[] = []
  lines.push("# Harn Struct Hotspot Audit")
  lines.push("")
  lines.push("Audit scope: `Sources/BurinCore/Resources/pipelines/lib/**/*.harn`.")
  lines.push("")
  lines.push("This report inventories remaining dict-shaped hot paths, identifies likely")
  lines.push("struct candidates, and names where migration pressure is highest.")
  lines.push("")
  lines.push("## Snapshot")
  lines.push("")
  lines.push(`- Harn library files scanned: ${audit.filesScanned}`)
  lines.push(`- Functions scanned: ${audit.functionCount}`)
  lines.push(`- Functions with dict params and/or dict returns: ${audit.dictFunctionCount}`)
  lines.push(`- Struct-like or mixed dict hotspots: ${audit.structLikeFunctionCount}`)
  lines.push(
    `- Optional-chain field reads inside dict hotspot functions: ${audit.optionalChainCount}`,
  )
  lines.push("")
  lines.push("## Enforceable Boundary Census")
  lines.push("")
  lines.push(`- Public host/durable dict, list, map, or opaque returns: ${boundaries.length}`)
  lines.push(
    `- Bare dict/list returns requiring a typed cutover: ${boundaries.filter((boundary) => boundary.shape === "bare_dict" || boundary.shape === "bare_list").length}`,
  )
  lines.push(
    `- Fixed-key named-record candidates: ${boundaries.filter((boundary) => boundary.classification === "named_record").length}`,
  )
  lines.push(
    `- Computed-key map candidates: ${boundaries.filter((boundary) => boundary.classification === "keyed_map").length}`,
  )
  lines.push("")
  lines.push("## Priority Targets")
  lines.push("")
  for (const target of audit.priorityTargets) {
    lines.push(markdownForPriorityTarget(target).trimEnd())
    lines.push("")
  }
  lines.push("## File Hotspots")
  lines.push("")
  for (const file of audit.topFiles) {
    lines.push(
      `- \`${file.file}\` — score=${file.score}, dict_functions=${file.dictFunctionCount}, ` +
        `struct_like=${file.structLikeFunctionCount}, optional_reads=${file.optionalChainCount}, ` +
        `max_field_fanout=${file.highestFieldFanout}`,
    )
  }
  lines.push("")
  lines.push("## Struct-Like Function Inventory")
  lines.push("")
  for (const fn of audit.functions.filter((entry) => entry.shapeKind !== "map_like")) {
    const params = fn.dictParams
      .filter((param) => param.fieldNames.length > 0 || param.dynamicKeySignals.length > 0)
      .map((param) => {
        const fields = param.fieldNames.length > 0 ? `{${param.fieldNames.join(", ")}}` : "{}"
        const dynamic =
          param.dynamicKeySignals.length > 0 ? ` dynamic=${param.dynamicKeySignals.join("+")}` : ""
        return `${param.name}=${fields}${dynamic}`
      })
      .join("; ")
    const keysets = fn.returnKeysets
      .slice(0, 3)
      .map((keys) => `{${keys.join(", ")}}`)
      .join(" | ")
    const bits: string[] = [`kind=${fn.shapeKind}`, `score=${fn.structLikeScore}`]
    if (params) {
      bits.push(`params=${params}`)
    }
    if (keysets) {
      bits.push(`returns=${keysets}`)
    }
    lines.push(`- \`${fn.file}:${fn.line}\` \`${fn.name}\` — ${bits.join(", ")}`)
  }
  lines.push("")
  lines.push("## Migration Notes")
  lines.push("")
  lines.push(
    "- `ExecutionFrame`, `LaneContract`, and `InvestigationAgendaItem` have the clearest static keysets and the broadest fan-out.",
  )
  lines.push(
    "- `typed_evidence_item` already behaves like a constructor; the remaining risk is downstream direct dict access on evidence items.",
  )
  lines.push(
    "- Several `dict` values are true maps (`seen`, `tool_counts`, grounded-token stores). Those should stay maps and are intentionally separated by the shape classifier.",
  )
  lines.push(
    "- The most migration-sensitive files are `runtime/pipeline.harn`, `context/agenda.harn`, `context/builder.harn`, `runtime/transcript-drift.harn`, and `runtime/reflection.harn`.",
  )
  lines.push("")
  return lines.join("\n")
}

export function renderAuditJson(audit: AuditResult, boundaryCheck?: BoundaryCheckReport): string {
  const boundaries = auditBoundaries(
    audit.boundaryFunctions,
    audit.boundaryStructFields,
    audit.boundaryTypeAliases,
  )
  return JSON.stringify(
    {
      schemaVersion: 1,
      snapshot: {
        filesScanned: audit.filesScanned,
        functionCount: audit.functionCount,
        dictFunctionCount: audit.dictFunctionCount,
        structLikeFunctionCount: audit.structLikeFunctionCount,
        optionalChainCount: audit.optionalChainCount,
      },
      boundaries: {
        total: boundaries.length,
        records: boundaries,
        check: boundaryCheck,
      },
    },
    null,
    2,
  )
}

interface AuditArgs {
  write: boolean
  json: boolean
  checkBoundaries: boolean
  registryPath: string
}

function parseArgs(argv: string[]): AuditArgs {
  let write = false
  let json = false
  let checkBoundaries = false
  let registryPath = BOUNDARY_REGISTRY_PATH
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]
    if (arg === "--write") {
      write = true
      continue
    }
    if (arg === "--json") {
      json = true
      continue
    }
    if (arg === "--check-boundaries") {
      checkBoundaries = true
      continue
    }
    if (arg === "--registry") {
      const candidate = argv[index + 1]
      if (!candidate || candidate.startsWith("--")) {
        throw new Error("--registry requires a path")
      }
      registryPath = path.resolve(ROOT_DIR, candidate)
      index += 1
      continue
    }
    throw new Error(`unknown argument: ${arg}`)
  }
  return { write, json, checkBoundaries, registryPath }
}

function writeReport(markdown: string): void {
  fs.mkdirSync(path.dirname(REPORT_PATH), { recursive: true })
  fs.writeFileSync(REPORT_PATH, `${markdown.trimEnd()}\n`, "utf8")
}

function renderBoundaryCheckSummary(audit: AuditResult, report: BoundaryCheckReport): string {
  const boundaries = auditBoundaries(
    audit.boundaryFunctions,
    audit.boundaryStructFields,
    audit.boundaryTypeAliases,
  )
  const bare = boundaries.filter(
    (boundary) => boundary.shape === "bare_dict" || boundary.shape === "bare_list",
  ).length
  return [
    "Harn boundary contract gate",
    `boundaries=${boundaries.length} bare=${bare} violations=${report.violations.length}`,
  ].join("\n")
}

function main(): void {
  const args = parseArgs(process.argv.slice(2))
  const audit = buildAudit()
  const markdown = renderMarkdown(audit)
  const boundaryCheck = args.checkBoundaries
    ? checkBoundaries(
        auditBoundaries(
          audit.boundaryFunctions,
          audit.boundaryStructFields,
          audit.boundaryTypeAliases,
        ),
        readBoundaryRegistry(args.registryPath),
      )
    : undefined
  if (args.write) {
    writeReport(markdown)
  }
  const output = args.json
    ? renderAuditJson(audit, boundaryCheck)
    : boundaryCheck
      ? renderBoundaryCheckSummary(audit, boundaryCheck)
      : markdown
  process.stdout.write(`${output.trimEnd()}\n`)
  if (boundaryCheck && boundaryCheck.violations.length > 0) {
    process.stderr.write(
      `\nBoundary contract gate failed with ${boundaryCheck.violations.length} violation(s):\n` +
        boundaryCheck.violations
          .map((violation) => `- ${violation.id}: ${violation.message}`)
          .join("\n") +
        "\n",
    )
    process.exitCode = 1
  }
}

if (path.resolve(process.argv[1] ?? "") === SCRIPT_PATH) {
  main()
}
