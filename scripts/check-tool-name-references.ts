#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Fails when tool-name references drift from the registered canonical surface.
//
// Read the validated runtime catalog and invocation aliases from their Harn owner.
//
// Rules:
//   1. tool_ref("X") literals in .harn/.harn.prompt must reference a
//      registered tool name (canonical_surface ∪ aliases).
//   2. (retired) CoreToolExecutor.toolHandlers was deleted when the last
//      host-dispatched tools (web_search/web_fetch) moved into
//      lib/tools/web.harn; there is no Swift dispatch table left to check.
//   3. Canonical tool names backtick-formatted as an exact code token
//      (`edit`) in prompt-facing text (prompt files + description: strings in
//      tool_define) emit a WARNING suggesting tool_ref(). Plain-prose mentions
//      ("git history") are not flagged. Opt out per-line with
//      `// tool-name-lint: ignore-next-line — reason` or a bounded
//      `ignore-start`/`ignore-end` region. Whole-file `ignore` is an error.
//      Suppressions apply only to this bare-ref warning.
//   4. name({key: value}) examples inside tool_define description strings
//      must reference keys declared in that tool's `parameters` literal.
//   5. The same check for name({key: value}) examples in .harn.prompt assets,
//      which rule 4 never reads. Heredoc payloads are skipped. Never
//      suppressible: a parameter the runtime cannot bind is not "prompt copy".
//   6. `name({...})` calls in prompt assets must name a registered tool
//      (placeholder `name` excepted). Edit-action tokens (`create`, …) offered
//      as tools on a line that says "tool(s)" are errors. Never suppressible.

import fs from "node:fs"
import { spawnSync } from "node:child_process"
import path from "node:path"
import { fileURLToPath } from "node:url"

import { gateReadFile, gateReadRoots, gateReadsName, requireEvidence } from "./lib/gate-evidence.ts"

const GATE = "check-tool-name-references"
const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const CATALOG_LAUNCHER = path.resolve(ROOT_DIR, gateReadFile(GATE, "runtimeLauncher"))
const CATALOG_PRODUCER = path.resolve(ROOT_DIR, gateReadFile(GATE, "toolCatalogProducer"))
const [PIPELINES_REL] = gateReadRoots(GATE)
const PIPELINES_DIR = path.resolve(ROOT_DIR, PIPELINES_REL)
/** Every suffix this gate declared it reads under the pipelines tree. */
const readsPipelineFile = (name: string): boolean => gateReadsName(GATE, PIPELINES_REL, name)

interface Catalog {
  canonical_surface: string[]
  aliases: Record<string, string>
}

export function decodeToolReferenceCatalog(raw: string): Catalog {
  const catalog = JSON.parse(raw) as Catalog
  if (!Array.isArray(catalog?.canonical_surface) || catalog.canonical_surface.some((name) => typeof name !== "string" || !name)
    || !catalog.aliases || typeof catalog.aliases !== "object" || Array.isArray(catalog.aliases)) {
    throw new Error("invalid tool reference catalog")
  }
  requireEvidence(catalog.canonical_surface.length, "tool-name-references", "advertised tools")
  const names = new Set(catalog.canonical_surface)
  if (names.size !== catalog.canonical_surface.length
    || Object.entries(catalog.aliases).some(([alias, target]) => !alias || typeof target !== "string" || !names.has(target))) {
    throw new Error("invalid tool reference catalog names or aliases")
  }
  return catalog
}

export function loadCatalog(): Catalog {
  const child = spawnSync(CATALOG_LAUNCHER, ["run", CATALOG_PRODUCER, "--", "--catalog-json"], {
    cwd: ROOT_DIR, encoding: "utf8", maxBuffer: 2_000_000, timeout: 120_000,
  })
  if (child.error || child.status !== 0) throw new Error(`tool reference catalog producer failed: ${child.error?.message ?? child.stderr}`)
  return decodeToolReferenceCatalog(child.stdout)
}

function collectFiles(
  root: string,
  predicate: (name: string) => boolean,
  corpus: string,
): string[] {
  const files: string[] = []
  const stack = [root]
  while (stack.length > 0) {
    const current = stack.pop()
    if (!current || !fs.existsSync(current)) continue
    const stat = fs.statSync(current)
    if (stat.isDirectory()) {
      for (const entry of fs.readdirSync(current)) {
        stack.push(path.join(current, entry))
      }
      continue
    }
    if (predicate(path.basename(current))) files.push(current)
  }
  // The catalog side of this gate already refuses to parse zero tool names; the
  // file side is the same claim about the other corpus. Guarding here rather
  // than at each call site keeps the three walks honest as one.
  requireEvidence(files.length, "tool-name-references", `${corpus} under ${relPath(root)}`)
  return files.sort()
}

function lineNumberFor(source: string, offset: number): number {
  let line = 1
  for (let i = 0; i < offset && i < source.length; i++) {
    if (source.charCodeAt(i) === 10) line++
  }
  return line
}

interface Issue {
  severity: "error" | "warning"
  file: string
  line: number
  message: string
}

function relPath(p: string): string {
  return path.relative(ROOT_DIR, p)
}

/** Edit actions that are not tools. Offering one as a tool is the #6871 class. */
const EDIT_ACTIONS_THAT_ARE_NOT_TOOLS = new Set([
  "create",
  "append",
  "replace_body",
  "replace_symbol",
  "insert_function",
  "insert_method",
  "add_import",
  "remove_symbol",
  "replace_range",
  "insert_after",
  "insert_before",
  "delete_range",
  "exact_patch",
])

const TOOL_CALL_PLACEHOLDERS = new Set(["name"])

const LINT_DIRECTIVE_RE =
  /tool-name-lint:\s*(ignore-start|ignore-end|ignore-next-line|ignore)\b(?:\s*[—–-]\s*([^#]*))?/

/**
 * Per-line suppressions for the bare-ref warning only.
 *
 * Whole-file `ignore` is an error: it also hid unknown-tool and unknown-param
 * checks, which is how `create` shipped as a tool next to `scaffold` (#6902).
 */
function parseLintSuppressions(
  file: string,
  source: string,
): { suppressedLines: Set<number>; errors: Issue[] } {
  const errors: Issue[] = []
  const suppressedLines = new Set<number>()
  const lines = source.split("\n")
  let blockStart: { line: number } | null = null
  let pendingNextLine: { line: number } | null = null

  for (let i = 0; i < lines.length; i++) {
    const lineNo = i + 1
    const match = lines[i].match(LINT_DIRECTIVE_RE)
    if (!match) {
      if (pendingNextLine) {
        suppressedLines.add(lineNo)
        pendingNextLine = null
      }
      if (blockStart) suppressedLines.add(lineNo)
      continue
    }
    const kind = match[1]
    const reason = (match[2] ?? "").trim()
    if (kind === "ignore") {
      errors.push({
        severity: "error",
        file,
        line: lineNo,
        message:
          "whole-file tool-name-lint ignore is forbidden. Use ignore-next-line or " +
          "ignore-start/ignore-end with a reason. Unknown tool names and parameters " +
          "stay checked regardless.",
      })
      continue
    }
    if (kind === "ignore-end") {
      if (!blockStart) {
        errors.push({
          severity: "error",
          file,
          line: lineNo,
          message: "tool-name-lint: ignore-end has no matching ignore-start.",
        })
      }
      blockStart = null
      continue
    }
    if (!reason) {
      errors.push({
        severity: "error",
        file,
        line: lineNo,
        message: `tool-name-lint: ${kind} requires a reason after "—".`,
      })
    }
    if (kind === "ignore-start") {
      if (blockStart) {
        errors.push({
          severity: "error",
          file,
          line: lineNo,
          message: `tool-name-lint: ignore-start nests another ignore-start (line ${blockStart.line}).`,
        })
      }
      blockStart = { line: lineNo }
      continue
    }
    pendingNextLine = { line: lineNo }
  }

  if (blockStart) {
    errors.push({
      severity: "error",
      file,
      line: blockStart.line,
      message: "tool-name-lint: ignore-start is never closed by ignore-end.",
    })
  }
  if (pendingNextLine) {
    errors.push({
      severity: "error",
      file,
      line: pendingNextLine.line,
      message: "tool-name-lint: ignore-next-line has no following line.",
    })
  }
  return { suppressedLines, errors }
}

// ---- Rule 1 ----------------------------------------------------------------

function isPromptToolName(name: string, registered: Set<string>): boolean {
  return registered.has(name) && !EDIT_ACTIONS_THAT_ARE_NOT_TOOLS.has(name)
}

export function toolRefCallsIn(file: string, source: string, registered: Set<string>): Issue[] {
  const issues: Issue[] = []
  const callRegex = /\btool_ref\s*\(\s*"([^"\\]*)"\s*\)/g
  for (const match of source.matchAll(callRegex)) {
    const name = match[1]
    if (!isPromptToolName(name, registered)) {
      const line = lineNumberFor(source, match.index ?? 0)
      issues.push({
        severity: "error",
        file,
        line,
        message: EDIT_ACTIONS_THAT_ARE_NOT_TOOLS.has(name)
          ? `tool_ref("${name}") names an edit action; reference edit instead.`
          : `tool_ref("${name}") references a tool not in the registered surface. ` +
            `Register "${name}" in the owning Harn tool registry or invocation aliases, ` +
            `or use a registered name.`,
      })
    }
  }
  return issues
}

function checkToolRefCalls(registered: Set<string>): Issue[] {
  return collectFiles(PIPELINES_DIR, readsPipelineFile, ".harn and .harn.prompt files")
    .flatMap((file) => toolRefCallsIn(relPath(file), fs.readFileSync(file, "utf8"), registered))
}

// ---- tool_define block extraction (for rules 3 and 4) ----------------------

interface ToolDefineBlock {
  file: string
  source: string
  lineOfName: number
  name: string
  description: string
  descriptionOffset: number
  parameters: Set<string> | null
}

function matchBalanced(source: string, openOffset: number, open: string, close: string): number {
  let depth = 0
  let i = openOffset
  let inString = false
  let stringChar = ""
  while (i < source.length) {
    const ch = source[i]
    if (inString) {
      if (ch === "\\") {
        i += 2
        continue
      }
      if (ch === stringChar) inString = false
    } else if (ch === '"' || ch === "'") {
      inString = true
      stringChar = ch
    } else if (ch === open) {
      depth++
    } else if (ch === close) {
      depth--
      if (depth === 0) return i
    }
    i++
  }
  return -1
}

function extractStringLiteral(source: string, start: number): { value: string; end: number } | null {
  if (source[start] !== '"') return null
  let i = start + 1
  let value = ""
  while (i < source.length) {
    const ch = source[i]
    if (ch === "\\" && i + 1 < source.length) {
      const next = source[i + 1]
      const escapes: Record<string, string> = { n: "\n", t: "\t", r: "\r", '"': '"', "\\": "\\" }
      value += escapes[next] ?? next
      i += 2
      continue
    }
    if (ch === '"') return { value, end: i + 1 }
    value += ch
    i++
  }
  return null
}

function skipWhitespaceAndCommas(source: string, start: number): number {
  let i = start
  while (i < source.length) {
    const ch = source[i]
    if (ch === " " || ch === "\t" || ch === "\n" || ch === "\r" || ch === ",") {
      i++
      continue
    }
    // line comment
    if (ch === "/" && source[i + 1] === "/") {
      while (i < source.length && source[i] !== "\n") i++
      continue
    }
    break
  }
  return i
}

/**
 * Parameter names from a `parameters: build_them(...)` builder function.
 *
 * The biggest tool surfaces — `edit` above all — assemble their schema in a
 * helper rather than an inline literal, so the inline reader below returns null
 * for exactly the tools whose examples are worth checking. Every entry in such
 * a builder is a dict carrying a `type:` field, which is what makes it findable
 * without evaluating the function.
 */
function extractBuilderParameterKeys(source: string, builder: string): Set<string> | null {
  const declaration = source.match(new RegExp(`\\bfn\\s+${builder}\\s*\\(`))
  if (!declaration) return null
  // Step over the parameter list before looking for the body. A default value
  // such as `options: dict = {}` puts a brace inside the signature, and reading
  // from there scans an empty dict and reports no parameters at all.
  const signatureOpen = (declaration.index ?? 0) + declaration[0].length - 1
  const signatureClose = matchBalanced(source, signatureOpen, "(", ")")
  if (signatureClose < 0) return null
  const open = source.indexOf("{", signatureClose)
  if (open < 0) return null
  const close = matchBalanced(source, open, "{", "}")
  if (close < 0) return null
  const keys = new Set<string>()
  for (const entry of source
    .slice(open, close)
    .matchAll(/([A-Za-z_][A-Za-z0-9_]*)\s*:\s*\{[^{}]*\btype\s*:/g)) {
    keys.add(entry[1])
  }
  return keys.size > 0 ? keys : null
}

function extractParametersKeys(source: string, configStart: number, configEnd: number): Set<string> | null {
  const body = source.slice(configStart + 1, configEnd)
  const builderMatch = body.match(/\bparameters\s*:\s*([a-z_][a-z0-9_]*)\s*\(/)
  if (builderMatch) return extractBuilderParameterKeys(source, builderMatch[1])
  const paramsMatch = body.match(/\bparameters\s*:\s*\{/)
  if (!paramsMatch) return null
  const openOffset = configStart + 1 + (paramsMatch.index ?? 0) + paramsMatch[0].length - 1
  const closeOffset = matchBalanced(source, openOffset, "{", "}")
  if (closeOffset < 0) return null
  const paramsBody = source.slice(openOffset + 1, closeOffset)
  const keys = new Set<string>()
  // Match `key:` at top level of the params dict.
  let depth = 0
  let i = 0
  let inString = false
  let stringChar = ""
  while (i < paramsBody.length) {
    const ch = paramsBody[i]
    if (inString) {
      if (ch === "\\") {
        i += 2
        continue
      }
      if (ch === stringChar) inString = false
      i++
      continue
    }
    if (ch === '"' || ch === "'") {
      inString = true
      stringChar = ch
      i++
      continue
    }
    if (ch === "{" || ch === "[" || ch === "(") {
      depth++
      i++
      continue
    }
    if (ch === "}" || ch === "]" || ch === ")") {
      depth--
      i++
      continue
    }
    if (depth === 0) {
      const keyMatch = paramsBody.slice(i).match(/^([A-Za-z_][A-Za-z0-9_]*)\s*:/)
      if (keyMatch) {
        keys.add(keyMatch[1])
        i += keyMatch[0].length
        continue
      }
    }
    i++
  }
  return keys
}

function collectToolDefineBlocks(): ToolDefineBlock[] {
  const blocks: ToolDefineBlock[] = []
  const files = collectFiles(PIPELINES_DIR, (name) => name.endsWith(".harn"), ".harn files")
  const callRegex = /\btool_define\s*\(/g
  for (const filePath of files) {
    const source = fs.readFileSync(filePath, "utf8")
    for (const match of source.matchAll(callRegex)) {
      const callOpen = (match.index ?? 0) + match[0].length - 1
      const callClose = matchBalanced(source, callOpen, "(", ")")
      if (callClose < 0) continue
      // Arg 1: registry identifier (skip)
      let cursor = skipWhitespaceAndCommas(source, callOpen + 1)
      // Walk until we hit a comma at depth 0.
      cursor = skipIdentifierOrExpr(source, cursor, callClose)
      cursor = skipWhitespaceAndCommas(source, cursor)
      // Arg 2: tool name literal.
      const nameLiteral = extractStringLiteral(source, cursor)
      if (!nameLiteral) continue
      const nameOffset = cursor
      cursor = skipWhitespaceAndCommas(source, nameLiteral.end)
      // Arg 3: description literal.
      const descLiteral = extractStringLiteral(source, cursor)
      let descriptionValue = ""
      let descriptionOffset = -1
      if (descLiteral) {
        descriptionValue = descLiteral.value
        descriptionOffset = cursor
        cursor = skipWhitespaceAndCommas(source, descLiteral.end)
      } else {
        // A description built above the call and passed by name, as `edit` does.
        // Without stepping over it the cursor never reaches the config dict, so
        // the largest tool surfaces silently carried no parameters at all.
        cursor = skipWhitespaceAndCommas(
          source,
          skipIdentifierOrExpr(source, cursor, source.length),
        )
      }
      // Arg 4: config dict `{ ... }`.
      let parameters: Set<string> | null = null
      if (source[cursor] === "{") {
        const configClose = matchBalanced(source, cursor, "{", "}")
        if (configClose > 0) {
          parameters = extractParametersKeys(source, cursor, configClose)
        }
      }
      blocks.push({
        file: filePath,
        source,
        lineOfName: lineNumberFor(source, nameOffset),
        name: nameLiteral.value,
        description: descriptionValue,
        descriptionOffset: descriptionOffset,
        parameters,
      })
    }
  }
  return blocks
}

function skipIdentifierOrExpr(source: string, start: number, limit: number): number {
  let depth = 0
  let i = start
  let inString = false
  let stringChar = ""
  while (i < limit) {
    const ch = source[i]
    if (inString) {
      if (ch === "\\") {
        i += 2
        continue
      }
      if (ch === stringChar) inString = false
    } else if (ch === '"' || ch === "'") {
      inString = true
      stringChar = ch
    } else if (ch === "(" || ch === "[" || ch === "{") {
      depth++
    } else if (ch === ")" || ch === "]" || ch === "}") {
      depth--
    } else if (ch === "," && depth === 0) {
      return i
    }
    i++
  }
  return i
}

// ---- Rule 3 ----------------------------------------------------------------

function collectPipelineSources(): string[] {
  return collectFiles(
    PIPELINES_DIR,
    readsPipelineFile,
    ".harn and .harn.prompt files",
  )
}

function checkLintDirectives(): Issue[] {
  const issues: Issue[] = []
  for (const filePath of collectPipelineSources()) {
    const { errors } = parseLintSuppressions(relPath(filePath), fs.readFileSync(filePath, "utf8"))
    issues.push(...errors)
  }
  return issues
}

function checkBareToolNameReferences(canonical: Set<string>): Issue[] {
  const issues: Issue[] = []
  const maskedCallRegex = /\btool_(?:ref|def|define)\s*\([^)]*\)/g

  const promptFiles = collectFiles(
    PIPELINES_DIR,
    (name) => name.endsWith(".harn.prompt"),
    ".harn.prompt files",
  )
  for (const filePath of promptFiles) {
    const raw = fs.readFileSync(filePath, "utf8")
    const rel = relPath(filePath)
    const { suppressedLines } = parseLintSuppressions(rel, raw)
    const masked = raw.replace(maskedCallRegex, (m) => " ".repeat(m.length))
    for (const issue of scanTextForBareNames(rel, raw, masked, canonical, 1)) {
      if (suppressedLines.has(issue.line)) continue
      issues.push(issue)
    }
  }

  const suppressionByFile = new Map<string, Set<number>>()
  const blocks = collectToolDefineBlocks()
  for (const block of blocks) {
    if (block.descriptionOffset < 0) continue
    const rel = relPath(block.file)
    let suppressedLines = suppressionByFile.get(rel)
    if (!suppressedLines) {
      suppressedLines = parseLintSuppressions(rel, block.source).suppressedLines
      suppressionByFile.set(rel, suppressedLines)
    }
    const descStart = block.descriptionOffset + 1
    const descText = block.source.slice(descStart, descStart + block.description.length)
    const masked = descText.replace(maskedCallRegex, (m) => " ".repeat(m.length))
    const baseLine = lineNumberFor(block.source, descStart)
    for (const issue of scanTextForBareNames(rel, descText, masked, canonical, baseLine, block.name)) {
      if (suppressedLines.has(issue.line)) continue
      issues.push(issue)
    }
  }

  return issues
}

function scanTextForBareNames(
  file: string,
  original: string,
  masked: string,
  canonical: Set<string>,
  baseLine: number,
  selfName?: string,
): Issue[] {
  const issues: Issue[] = []
  const wordRegex = /\b([a-z_][a-z0-9_]{2,19})\b/g
  for (const match of masked.matchAll(wordRegex)) {
    const name = match[1]
    if (!canonical.has(name)) continue
    if (selfName && name === selfName) continue
    // Skip tool_X builtin names (tool_ref, tool_def, tool_define, etc.) — they
    // live in the same lexical space as candidate tool names but are never
    // meant as tool references.
    if (name.startsWith("tool_") && name !== "tool_schema") continue
    // Only flag a canonical name that the author has backtick-formatted as an
    // exact code token (`edit`) — that signals a deliberate tool reference that
    // should be rename-safe. Plain-prose occurrences ("git history", "a long
    // run") are ordinary English and stay unflagged, so the rule needs no
    // curated stop-word list. `match.index` indexes `masked`, which is the same
    // length as `original`, so the surrounding characters align.
    const start = match.index ?? 0
    const end = start + name.length
    if (original[start - 1] !== "`" || original[end] !== "`") continue
    const lineStart = original.lastIndexOf("\n", start - 1) + 1
    const lineEnd = original.indexOf("\n", start)
    const line =
      lineEnd < 0 ? original.slice(lineStart) : original.slice(lineStart, lineEnd)
    // Directive lines name tools in the reason (`look` below is the genuine
    // token). They are not prompt copy.
    if (LINT_DIRECTIVE_RE.test(line)) continue
    const localLine = (original.slice(0, start).match(/\n/g) ?? []).length
    issues.push({
      severity: "warning",
      file,
      line: baseLine + localLine,
      message:
        `bare tool name "${name}" formatted as code — in a .harn string interpolate ` +
        `\${tool_ref("${name}")} so renames fail loud; .harn.prompt templates cannot call ` +
        `tool_ref, so suppress that line with "// tool-name-lint: ignore-next-line — reason" ` +
        `or a bounded ignore-start/ignore-end region.`,
    })
  }
  return issues
}

// ---- Rule 4 ----------------------------------------------------------------

function checkDescriptionExamples(): Issue[] {
  const issues: Issue[] = []
  const blocks = collectToolDefineBlocks()
  for (const block of blocks) {
    if (!block.parameters || block.parameters.size === 0) continue
    const exampleRegex = /\b([a-z_][a-z0-9_]*)\s*\(\s*\{([^{}]*)\}\s*\)/g
    for (const exampleMatch of block.description.matchAll(exampleRegex)) {
      const calledName = exampleMatch[1]
      if (calledName !== block.name) continue
      const argsBody = exampleMatch[2]
      const keyRegex = /([A-Za-z_][A-Za-z0-9_]*)\s*:/g
      for (const keyMatch of argsBody.matchAll(keyRegex)) {
        const key = keyMatch[1]
        if (!block.parameters.has(key)) {
          issues.push({
            severity: "error",
            file: relPath(block.file),
            line: block.lineOfName,
            message:
              `tool_define("${block.name}") description example references parameter "${key}" ` +
              `that isn't declared in parameters { ${[...block.parameters].join(", ")} }.`,
          })
        }
      }
    }
  }
  return issues
}

// ---- Rule 5 ----------------------------------------------------------------

/**
 * Top-level `key:` names in a call's argument object, skipping heredoc payloads.
 *
 * A heredoc body is opaque text that may hold unbalanced braces or colons, so
 * reading keys out of one produces noise, not findings. Jumping to its
 * terminator is what keeps this rule quiet enough to gate on.
 */
function topLevelArgumentKeys(body: string): string[] {
  const keys: string[] = []
  let depth = 0
  let inString = false
  let stringChar = ""
  let expectKey = true
  let i = 0
  while (i < body.length) {
    const ch = body[i]
    if (inString) {
      if (ch === "\\") {
        i += 2
        continue
      }
      if (ch === stringChar) inString = false
      i++
      continue
    }
    if (ch === '"' || ch === "'") {
      inString = true
      stringChar = ch
      i++
      continue
    }
    if (depth === 0 && ch === "<" && body[i + 1] === "<") {
      const opener = body.slice(i).match(/^<<-?\s*([A-Za-z_][A-Za-z0-9_]*)/)
      if (opener) {
        const end = body.indexOf(`\n${opener[1]}`, i)
        i = end < 0 ? body.length : end + opener[1].length + 1
        expectKey = false
        continue
      }
    }
    if (ch === "{" || ch === "[" || ch === "(") {
      depth++
      i++
      continue
    }
    if (ch === "}" || ch === "]" || ch === ")") {
      depth--
      i++
      continue
    }
    if (depth === 0 && ch === ",") {
      expectKey = true
      i++
      continue
    }
    if (depth === 0 && expectKey && /[A-Za-z_]/.test(ch)) {
      const key = body.slice(i).match(/^([A-Za-z_][A-Za-z0-9_]*)\s*:/)
      if (key) {
        keys.push(key[1])
        i += key[0].length
      } else {
        i++
      }
      expectKey = false
      continue
    }
    if (depth === 0 && !/\s/.test(ch)) expectKey = false
    i++
  }
  return keys
}

/**
 * `.harn.prompt` example calls must use declared parameter names.
 *
 * Rule 4 checks examples that live inside a `tool_define` description. The
 * language partials teach the same call shapes from prompt assets, which rule 4
 * never reads — which is how six of them came to teach
 * `edit({ anchor_symbol, new_function })`, two fields the `edit` schema has
 * never declared. An example the runtime cannot bind is worse than no example.
 */
function checkPromptAssetExamples(): Issue[] {
  const declared = new Map<string, Set<string>>()
  for (const block of collectToolDefineBlocks()) {
    if (block.parameters && block.parameters.size > 0) declared.set(block.name, block.parameters)
  }
  const issues: Issue[] = []
  const promptFiles = collectFiles(
    PIPELINES_DIR,
    (name) => name.endsWith(".harn.prompt"),
    ".harn.prompt files",
  )
  for (const filePath of promptFiles) {
    const source = fs.readFileSync(filePath, "utf8")
    for (const call of source.matchAll(/\b([a-z_][a-z0-9_]*)\s*\(\s*\{/g)) {
      const parameters = declared.get(call[1])
      if (!parameters) continue
      const open = source.indexOf("{", call.index + call[1].length)
      const close = matchBalanced(source, open, "{", "}")
      if (close < 0) continue
      for (const key of topLevelArgumentKeys(source.slice(open + 1, close))) {
        if (parameters.has(key)) continue
        issues.push({
          severity: "error",
          file: relPath(filePath),
          line: (source.slice(0, call.index).match(/\n/g) ?? []).length + 1,
          message:
            `${call[1]}({...}) example references parameter "${key}" that isn't declared ` +
            `in parameters { ${[...parameters].sort().join(", ")} }.`,
        })
      }
    }
  }
  return issues
}

/**
 * Prompt-asset `ident({...})` calls must name a registered tool.
 *
 * Rule 5 only checks parameters of tools it already knows. An unknown callee
 * was skipped, which is how a model-facing `create({...})` example would
 * never have been asked "is this a real tool?".
 *
 * Harn language docs (`harn-quickref.harn.prompt`) teach `map({`, `filter({`,
 * and `spawn_agent({` as language/stdlib — not Burin agent tools. Skip that
 * generated file. Also skip lambda/HOF shape `{ ident ->` so a glob
 * `.filter({ line ->` example is not a fake tool.
 */
function isHarnLanguagePrompt(file: string): boolean {
  return file.endsWith("harn-quickref.harn.prompt")
}

function looksLikeToolCallArgs(source: string, callIndex: number, matched: string): boolean {
  const brace = callIndex + matched.length - 1
  const bodyStart = source.slice(brace + 1)
  return /^\s*[A-Za-z_][A-Za-z0-9_]*\s*:/.test(bodyStart)
}

function unknownPromptToolCallsIn(
  file: string,
  source: string,
  registered: Set<string>,
): Issue[] {
  const issues: Issue[] = []
  if (!isHarnLanguagePrompt(file)) {
    for (const call of source.matchAll(/\b([a-z_][a-z0-9_]*)\s*\(\s*\{/g)) {
      const ident = call[1]
      const editAction = EDIT_ACTIONS_THAT_ARE_NOT_TOOLS.has(ident)
      if (isPromptToolName(ident, registered) || TOOL_CALL_PLACEHOLDERS.has(ident)) continue
      if (!looksLikeToolCallArgs(source, call.index ?? 0, call[0])) continue
      issues.push({
        severity: "error",
        file,
        line: (source.slice(0, call.index).match(/\n/g) ?? []).length + 1,
        message: editAction
          ? `${ident}({...}) is an edit action; call edit with action: "${ident}" instead.`
          : `${ident}({...}) names a tool that is not in the registered surface. ` +
            `This check is not suppressible: prompt copy may mention tools, not invent them.`,
      })
    }
  }
  issues.push(...checkEditActionOfferedAsTool(file, source, registered))
  return issues
}

function checkUnknownPromptToolCalls(registered: Set<string>): Issue[] {
  const issues: Issue[] = []
  const promptFiles = collectFiles(
    PIPELINES_DIR,
    (name) => name.endsWith(".harn.prompt"),
    ".harn.prompt files",
  )
  for (const filePath of promptFiles) {
    issues.push(
      ...unknownPromptToolCallsIn(relPath(filePath), fs.readFileSync(filePath, "utf8"), registered),
    )
  }
  return issues
}

/**
 * `create` is an edit action. Pairing it with a registered tool (`scaffold` or
 * `create`, "use those tools") is the #6871 defect. Catalog lines that list
 * actions next to the word "tool" (`Prefer replace_body … When the tool list
 * includes delete`) are not that class.
 */
function checkEditActionOfferedAsTool(
  file: string,
  source: string,
  registered: Set<string>,
): Issue[] {
  const issues: Issue[] = []
  const lines = source.split("\n")
  const orPair = /`([a-z_][a-z0-9_]+)`\s+or\s+`([a-z_][a-z0-9_]+)`/g
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i]
    if (!/\btools?\b/i.test(line)) continue
    for (const pair of line.matchAll(orPair)) {
      const left = pair[1]
      const right = pair[2]
      const leftTool = registered.has(left)
      const rightTool = registered.has(right)
      const leftAction = EDIT_ACTIONS_THAT_ARE_NOT_TOOLS.has(left)
      const rightAction = EDIT_ACTIONS_THAT_ARE_NOT_TOOLS.has(right)
      if (!((leftTool && rightAction) || (rightTool && leftAction))) continue
      const name = leftAction && !leftTool ? left : right
      issues.push({
        severity: "error",
        file,
        line: i + 1,
        message:
          `\`${name}\` is an edit action, not a registered tool. Name the ` +
          `\`edit\` tool and pass action: "${name}". This check is not suppressible.`,
      })
    }
  }
  return issues
}

// ---- main ------------------------------------------------------------------

function main(): void {
  const catalog = loadCatalog()
  const canonical = new Set(catalog.canonical_surface)
  const aliasKeys = new Set(Object.keys(catalog.aliases))
  const registered = new Set<string>([...canonical, ...aliasKeys])

  const issues: Issue[] = [
    ...checkLintDirectives(),
    ...checkToolRefCalls(registered),
    ...checkBareToolNameReferences(canonical),
    ...checkDescriptionExamples(),
    ...checkPromptAssetExamples(),
    ...checkUnknownPromptToolCalls(registered),
  ]

  const errors = issues.filter((i) => i.severity === "error")
  const warnings = issues.filter((i) => i.severity === "warning")

  for (const issue of issues) {
    const prefix = issue.severity === "error" ? "error" : "warning"
    process.stderr.write(`${issue.file}:${issue.line}: ${prefix}: ${issue.message}\n`)
  }

  if (errors.length > 0) {
    process.stderr.write(
      `tool-name-references: ${errors.length} error(s), ${warnings.length} warning(s)\n`,
    )
    process.exit(1)
  }

  process.stdout.write(
    `tool-name-references ok: ${canonical.size} canonical, ${aliasKeys.size} aliases registered; ` +
      `${warnings.length} warning(s).\n`,
  )
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main()
}

export {
  parseLintSuppressions,
  checkEditActionOfferedAsTool,
  unknownPromptToolCallsIn,
  EDIT_ACTIONS_THAT_ARE_NOT_TOOLS,
  TOOL_CALL_PLACEHOLDERS,
}
