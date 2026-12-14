#!/usr/bin/env -S node --experimental-strip-types --no-warnings
//
// audit-harn-dead-pub-exports.ts
//
// ADVISORY guard for cross-module-dead `pub fn` exports in the closed Harn
// pipeline app under `Sources/BurinCore/Resources/pipelines/lib`.
//
// WHY THIS EXISTS: `harn lint`'s unused-function rule (HARN-LNT-019) exempts
// `pub fn` because in an *open* library a public function is API surface that
// external callers reach. But this repo is a *closed pipeline application* —
// nothing imports these libs from outside the repo. So a `pub fn` that no
// production `.harn`, Rust, Swift, or JSON catalog references anywhere is dead
// code that LNT-019 is structurally blind to. We removed 65 such functions by
// hand; this guard keeps them from re-accumulating invisibly.
//
// This report is ADVISORY. It ALWAYS exits 0 and never breaks CI, mirroring the
// file-length ratchet's advisory mode. It is a signal, not a gate.
//
// Classification per pub fn:
//   LIVE      — >=1 real reference in a production `.harn` (outside
//               pipeline-tests/), Rust, Swift, or JSON catalog. String-literal
//               refs in Rust/Swift/JSON count: host/bridge entry points and
//               registries invoke pipeline functions by name.
//   TEST_ONLY — real references exist only under pipeline-tests/.
//   DEAD      — zero real references anywhere outside its own definition line.
//   EXEMPT    — matches a known intentional-API pattern (see EXEMPT_PATTERNS).
//
// A "real reference" is a whole-identifier token match that is NOT on the
// function's own definition line and NOT on a comment line (a line whose
// trimmed content starts with `//` or `*`, or that falls inside a `/* … */`
// block). This is a deliberately simple line-based approximation — it can
// over-count (an inline trailing `// foo()` comment) but that only risks a
// false LIVE, never a false DEAD, which is the safe direction for an advisory.

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

import { extractFunctions } from "./audit-harn-struct-hotspots.ts"

const SCRIPT_PATH = fileURLToPath(import.meta.url)
const SCRIPT_DIR = path.dirname(SCRIPT_PATH)
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")

const DEFAULT_LIB_DIR = path.join(
  ROOT_DIR,
  "Sources",
  "BurinCore",
  "Resources",
  "pipelines",
  "lib",
)

// Directories that never contain first-party source we care about.
const SKIP_DIRS = new Set([
  "node_modules",
  ".build",
  ".git",
  "dist",
  ".harn-runs",
  ".venv",
  "target",
])

// EXEMPT_PATTERNS — pub fns matching any of these are intentional API surface
// (host/bridge wrappers, serialization anchors, reflection constructors, flag
// catalog anchors) and are reported separately, NEVER as DEAD. The list is
// intentionally small and each entry is a documented, known-intentional
// pattern. The goal is zero false positives in the DEAD list; err toward
// exempting a whole category when it is a recognized intentional-API shape.
interface ExemptPattern {
  readonly label: string
  readonly test: (name: string) => boolean
}

const EXEMPT_PATTERNS: readonly ExemptPattern[] = [
  // Thin wrappers around host builtins — intended API surface reached from the
  // host/bridge layer, often by string name.
  { label: "host_* wrapper", test: (n) => n.startsWith("host_") },
  // Serialization / forward-compat anchors: version tags, namespace ids, and
  // discriminant ("kind") accessors that exist for wire/format stability.
  { label: "*_schema_version", test: (n) => n.endsWith("_schema_version") },
  { label: "*_prompt_version", test: (n) => n.endsWith("_prompt_version") },
  { label: "*_namespace", test: (n) => n.endsWith("_namespace") },
  { label: "*_kind", test: (n) => n.endsWith("_kind") },
  // Reflection constructors invoked generically by deserializers.
  { label: "*_from_value", test: (n) => n.endsWith("_from_value") },
  // Flag catalog anchors referenced dynamically by key.
  { label: "*_flag_key", test: (n) => n.endsWith("_flag_key") },
]

function exemptLabelFor(name: string): string | undefined {
  for (const pattern of EXEMPT_PATTERNS) {
    if (pattern.test(name)) {
      return pattern.label
    }
  }
  return undefined
}

type Bucket = "prodHarn" | "testHarn" | "rust" | "swift" | "json"

interface RefCounts {
  prodHarn: number
  testHarn: number
  rust: number
  swift: number
  json: number
}

function emptyCounts(): RefCounts {
  return { prodHarn: 0, testHarn: 0, rust: 0, swift: 0, json: 0 }
}

type Classification = "LIVE" | "TEST_ONLY" | "DEAD" | "EXEMPT"

interface PubFnDef {
  name: string
  file: string // repo-relative for display
  absFile: string
  line: number
}

interface PubFnResult extends PubFnDef {
  classification: Classification
  exemptLabel?: string
  refs: RefCounts
}

interface Options {
  json: boolean
  libDir: string
  scanRoot: string
}

function parseArgs(argv: string[]): Options {
  let json = false
  let libDir = DEFAULT_LIB_DIR
  let scanRoot = ROOT_DIR
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === "--json") {
      json = true
    } else if (arg === "--lib-dir") {
      i += 1
      libDir = path.resolve(argv[i] ?? "")
    } else if (arg === "--scan-root") {
      i += 1
      scanRoot = path.resolve(argv[i] ?? "")
    }
  }
  return { json, libDir, scanRoot }
}

// Recursive readdir walker (replicated from audit-harn-struct-hotspots.ts's
// private collectFiles, generalized to collect every file so we can bucket by
// extension/path).
function collectAllFiles(root: string): string[] {
  const files: string[] = []
  const stack = [root]
  while (stack.length > 0) {
    const current = stack.pop()
    if (!current || !fs.existsSync(current)) {
      continue
    }
    const stat = fs.statSync(current)
    if (stat.isDirectory()) {
      const base = path.basename(current)
      if (SKIP_DIRS.has(base)) {
        continue
      }
      for (const entry of fs.readdirSync(current)) {
        stack.push(path.join(current, entry))
      }
      continue
    }
    files.push(current)
  }
  return files
}

function bucketFor(absPath: string): Bucket | undefined {
  const normalized = absPath.split(path.sep).join("/")
  if (normalized.endsWith(".harn")) {
    return normalized.includes("/pipeline-tests/") ? "testHarn" : "prodHarn"
  }
  if (normalized.endsWith(".rs")) {
    return "rust"
  }
  if (normalized.endsWith(".swift")) {
    return "swift"
  }
  if (normalized.endsWith(".json")) {
    return "json"
  }
  return undefined
}

const IDENT_RE = /[A-Za-z_][A-Za-z0-9_]*/g

// Invoke `cb(line, lineNumber)` for every code line, with same-line `/* … */`
// block comments stripped and full-line comment lines (`//`, `*` continuation,
// `/*`/`/**` openers) skipped.
//
// CRITICAL SAFETY PROPERTY: this scanner must never UNDER-count references (a
// missed reference => a live function misclassified DEAD => a broken removal).
// It therefore does NOT carry an unterminated `/*` into a multi-line block
// comment state: the scanner is not string-aware, and a `/*` or `*/` inside a
// Harn string literal (globs like `**/*`, code templates, prompt bodies) would
// otherwise open a phantom block that swallows real code lines and hides their
// references. Leaving a stray `/*` tail scannable can only OVER-count (a name
// inside a genuine multi-line comment reads as a reference => the fn stays
// LIVE), which is the safe direction for a removal-driving guard. Real Harn
// multi-line comments are `//` runs or `/** … */` docstrings whose interior
// lines start with `*` and are skipped below, so over-counting is rare.
function forEachCodeLine(
  content: string,
  cb: (line: string, lineNumber: number) => void,
): void {
  const lines = content.split("\n")
  for (let i = 0; i < lines.length; i += 1) {
    let line = lines[i]
    // Strip block comments whose open and close are on the SAME line. An
    // unterminated `/*` is intentionally left in place (no multi-line carry).
    for (;;) {
      const start = line.indexOf("/*")
      if (start === -1) {
        break
      }
      const end = line.indexOf("*/", start + 2)
      if (end === -1) {
        break
      }
      line = `${line.slice(0, start)} ${line.slice(end + 2)}`
    }
    const trimmed = line.trim()
    if (
      trimmed === "" ||
      trimmed.startsWith("//") ||
      trimmed.startsWith("*") ||
      trimmed.startsWith("/*")
    ) {
      continue
    }
    cb(line, i + 1)
  }
}

// Read the raw source line (1-based) for a comment check when indexing defs.
function lineIsComment(sourceLines: string[], lineNumber: number): boolean {
  const raw = sourceLines[lineNumber - 1] ?? ""
  const trimmed = raw.trim()
  return trimmed.startsWith("//") || trimmed.startsWith("*")
}

function indexPubFns(libDir: string, scanRoot: string): PubFnDef[] {
  const defs: PubFnDef[] = []
  const harnFiles = collectAllFiles(libDir).filter((f) => f.endsWith(".harn"))
  for (const absFile of harnFiles.sort()) {
    const source = fs.readFileSync(absFile, "utf8")
    const sourceLines = source.split("\n")
    for (const fn of extractFunctions(source, absFile)) {
      if (!/^pub\s/.test(fn.signature)) {
        continue
      }
      // Guard against commented-out defs: extractFunctions does not skip
      // comments, so `// pub fn foo()` would otherwise be indexed.
      if (lineIsComment(sourceLines, fn.line)) {
        continue
      }
      defs.push({
        name: fn.name,
        file: path.relative(scanRoot, absFile).split(path.sep).join("/"),
        absFile,
        line: fn.line,
      })
    }
  }
  return defs
}

function countReferences(
  defs: PubFnDef[],
  scanRoot: string,
): Map<string, RefCounts> {
  const pubNames = new Set(defs.map((d) => d.name))
  // Own-definition locations, keyed by "absFile#line", grouped by name so a
  // name defined in several files excludes each of its own def lines.
  const defLocationsByName = new Map<string, Set<string>>()
  for (const def of defs) {
    let set = defLocationsByName.get(def.name)
    if (!set) {
      set = new Set<string>()
      defLocationsByName.set(def.name, set)
    }
    set.add(`${def.absFile}#${def.line}`)
  }

  const counts = new Map<string, RefCounts>()
  for (const name of pubNames) {
    counts.set(name, emptyCounts())
  }

  const files = collectAllFiles(scanRoot)
  for (const absFile of files) {
    const bucket = bucketFor(absFile)
    if (!bucket) {
      continue
    }
    let content: string
    try {
      content = fs.readFileSync(absFile, "utf8")
    } catch {
      continue
    }
    const isProdHarn = bucket === "prodHarn"
    forEachCodeLine(content, (line, lineNumber) => {
      IDENT_RE.lastIndex = 0
      let match: RegExpExecArray | null
      while ((match = IDENT_RE.exec(line)) !== null) {
        const token = match[0]
        if (!pubNames.has(token)) {
          continue
        }
        if (isProdHarn) {
          const ownDefs = defLocationsByName.get(token)
          if (ownDefs && ownDefs.has(`${absFile}#${lineNumber}`)) {
            continue
          }
        }
        const bucketCounts = counts.get(token)
        if (bucketCounts) {
          bucketCounts[bucket] += 1
        }
      }
    })
  }
  return counts
}

function classify(name: string, refs: RefCounts): {
  classification: Classification
  exemptLabel?: string
} {
  const exemptLabel = exemptLabelFor(name)
  if (exemptLabel) {
    return { classification: "EXEMPT", exemptLabel }
  }
  const liveRefs = refs.prodHarn + refs.rust + refs.swift + refs.json
  if (liveRefs > 0) {
    return { classification: "LIVE" }
  }
  if (refs.testHarn > 0) {
    return { classification: "TEST_ONLY" }
  }
  return { classification: "DEAD" }
}

function audit(options: Options): PubFnResult[] {
  const defs = indexPubFns(options.libDir, options.scanRoot)
  const counts = countReferences(defs, options.scanRoot)
  const results: PubFnResult[] = []
  for (const def of defs) {
    const refs = counts.get(def.name) ?? emptyCounts()
    const { classification, exemptLabel } = classify(def.name, refs)
    results.push({ ...def, classification, exemptLabel, refs })
  }
  return results
}

interface Summary {
  total: number
  live: number
  testOnly: number
  dead: number
  exempt: number
}

function summarize(results: PubFnResult[]): Summary {
  const summary: Summary = { total: results.length, live: 0, testOnly: 0, dead: 0, exempt: 0 }
  for (const r of results) {
    if (r.classification === "LIVE") {
      summary.live += 1
    } else if (r.classification === "TEST_ONLY") {
      summary.testOnly += 1
    } else if (r.classification === "DEAD") {
      summary.dead += 1
    } else {
      summary.exempt += 1
    }
  }
  return summary
}

function byLocation(a: PubFnResult, b: PubFnResult): number {
  if (a.file !== b.file) {
    return a.file < b.file ? -1 : 1
  }
  return a.line - b.line
}

function renderText(results: PubFnResult[]): string {
  const summary = summarize(results)
  const dead = results.filter((r) => r.classification === "DEAD").sort(byLocation)
  const testOnly = results.filter((r) => r.classification === "TEST_ONLY").sort(byLocation)
  const exempt = results.filter((r) => r.classification === "EXEMPT").sort(byLocation)

  const out: string[] = []
  out.push("Harn dead pub-fn export audit (ADVISORY)")
  out.push("=========================================")
  out.push("")
  out.push("ADVISORY ONLY — this never fails CI (always exits 0). It surfaces a")
  out.push("HARN-LNT-019 blind spot: the linter's unused-function rule exempts")
  out.push("`pub fn` as public API, but in this closed pipeline app a pub fn that")
  out.push("nothing references is dead code. Prune DEAD entries or, if a function")
  out.push("is genuine intentional API, add it to EXEMPT_PATTERNS.")
  out.push("")
  out.push(`  total pub fns : ${summary.total}`)
  out.push(`  LIVE          : ${summary.live}`)
  out.push(`  TEST_ONLY     : ${summary.testOnly}`)
  out.push(`  DEAD          : ${summary.dead}`)
  out.push(`  EXEMPT        : ${summary.exempt}`)
  out.push("")
  out.push(`DEAD (${dead.length}) — zero references outside their own definition:`)
  if (dead.length === 0) {
    out.push("  (none)")
  } else {
    for (const r of dead) {
      out.push(`  ${r.file}:${r.line}  ${r.name}`)
    }
  }
  out.push("")
  out.push(`TEST_ONLY (${testOnly.length}) — referenced only under pipeline-tests/:`)
  if (testOnly.length === 0) {
    out.push("  (none)")
  } else {
    for (const r of testOnly) {
      out.push(`  ${r.file}:${r.line}  ${r.name}`)
    }
  }
  out.push("")
  out.push(`EXEMPT (${exempt.length}) — intentional-API patterns, never counted as DEAD:`)
  if (exempt.length === 0) {
    out.push("  (none)")
  } else {
    for (const r of exempt) {
      out.push(`  ${r.file}:${r.line}  ${r.name}  [${r.exemptLabel}]`)
    }
  }
  out.push("")
  return out.join("\n")
}

function renderJson(results: PubFnResult[]): string {
  const summary = summarize(results)
  const toEntry = (r: PubFnResult) => ({
    name: r.name,
    file: r.file,
    line: r.line,
    classification: r.classification,
    exemptLabel: r.exemptLabel ?? null,
    refs: r.refs,
  })
  return JSON.stringify(
    {
      advisory: true,
      summary,
      dead: results.filter((r) => r.classification === "DEAD").sort(byLocation).map(toEntry),
      testOnly: results
        .filter((r) => r.classification === "TEST_ONLY")
        .sort(byLocation)
        .map(toEntry),
      exempt: results.filter((r) => r.classification === "EXEMPT").sort(byLocation).map(toEntry),
      live: results.filter((r) => r.classification === "LIVE").sort(byLocation).map(toEntry),
    },
    null,
    2,
  )
}

function main(): void {
  const options = parseArgs(process.argv.slice(2))
  const results = audit(options)
  const output = options.json ? renderJson(results) : renderText(results)
  process.stdout.write(`${output}\n`)
  // ADVISORY: always succeed. This guard must never break CI.
  process.exit(0)
}

main()
