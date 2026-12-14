#!/usr/bin/env node

import { execFile, execFileSync } from "node:child_process"
import { readFileSync, readdirSync, statSync } from "node:fs"
import { extname, relative, resolve } from "node:path"
import { promisify } from "node:util"

import { gateReadRoots, gateReadScope, requireEvidence } from "./lib/gate-evidence.ts"
import {isRecord} from "./lib/gh.ts"
import { readCpuCapacity } from "./lib/cpu-capacity.ts"

const GATE = "check-fixture-verdict-authority"
const execFileAsync = promisify(execFile)

type JsonObject = { [key: string]: JsonValue }
type JsonValue = null | boolean | number | string | JsonObject | JsonValue[]

interface AstNode {
  fields?: unknown
  kind?: string
  span?: { end: number; line: number; start: number }
}

interface Violation {
  file: string
  line: number
  message: string
}

const sourceRepoRoot = resolve(import.meta.dirname, "..")
const args = process.argv.slice(2)
const repoRootFlag = args.indexOf("--repo-root")
if (repoRootFlag >= 0 && (repoRootFlag + 1 >= args.length || args[repoRootFlag + 1].startsWith("--"))) {
  throw new Error("--repo-root requires a path")
}
const repoRoot = repoRootFlag >= 0 ? resolve(args[repoRootFlag + 1]) : sourceRepoRoot
const requestedPaths = repoRootFlag >= 0
  ? args.filter((_, index) => index !== repoRootFlag && index !== repoRootFlag + 1)
  : args
const defaultRoots = gateReadRoots(GATE)
const verificationField = "verification"
// The names a schema may give the boolean that carries a verification's
// authority. `verified` is the review receipt's: `parseReviewReceipt` in
// scripts/lib/burin-review.ts refuses a finding whose `verified` is not a
// boolean, so a captured receipt used as a fixture already propagates one
// under that name. The rule is unchanged either way, since a boolean is still
// required to be present beside the verification.
const authorityFields = ["verificationPassed", "verification_passed", "verified"] as const
const missingAuthorityExpectationField = "expectMissingVerificationAuthority"
// Every declared root reads the same fixture suffixes; the union is what a
// caller-supplied `--repo-root` path is filtered by too.
const fixtureExtensions = new Set(
  gateReadScope(GATE).reads.flatMap((entry) => entry.extensions),
)
const roots = (requestedPaths.length > 0 ? requestedPaths : defaultRoots).map((path) => resolve(repoRoot, path))

/**
 * Default repository scans use Git's candidate set rather than recursively
 * walking mutable runtime directories. Tracked fixtures remain authoritative,
 * new non-ignored fixtures remain visible before their first commit, and owned
 * ignored output such as `.harn-tmp/` can be created and removed concurrently
 * without entering this check's input set.
 */
function repositoryFixtureFiles(): string[] {
  const output = execFileSync(
    "git",
    ["ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", ...defaultRoots],
    { cwd: repoRoot, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 },
  )
  return output
    .split("\0")
    .filter((path) => path !== "" && fixtureExtensions.has(extname(path)))
    .map((path) => resolve(repoRoot, path))
}

function filesUnder(path: string): string[] {
  const stat = statSync(path)
  if (stat.isFile()) {
    return fixtureExtensions.has(extname(path)) ? [path] : []
  }
  return readdirSync(path, { withFileTypes: true }).flatMap((entry) => {
    const child = resolve(path, entry.name)
    return entry.isDirectory() ? filesUnder(child) : fixtureExtensions.has(extname(entry.name)) ? [child] : []
  })
}

function hasBooleanAuthority(value: Record<string, unknown>): boolean {
  return authorityFields.some((field) => typeof value[field] === "boolean")
}

function expectsMissingAuthority(value: Record<string, unknown>): boolean {
  return value[missingAuthorityExpectationField] === true
}

function inspectJsonValue(value: unknown, file: string, location: string, violations: Violation[]): void {
  if (Array.isArray(value)) {
    value.forEach((item, index) => inspectJsonValue(item, file, `${location}[${index}]`, violations))
    return
  }
  if (!isRecord(value)) {
    return
  }
  if (
    typeof value[verificationField] === "string" &&
    !hasBooleanAuthority(value) &&
    !expectsMissingAuthority(value)
  ) {
    violations.push({ file, line: 1, message: `${location} has verification without a boolean authority field` })
  }
  for (const [key, child] of Object.entries(value)) {
    inspectJsonValue(child, file, `${location}.${key}`, violations)
  }
}

function inspectJson(file: string, violations: Violation[]): void {
  const text = readFileSync(file, "utf8")
  if (extname(file) === ".json") {
    inspectJsonValue(JSON.parse(text), file, "$", violations)
    return
  }
  text.split(/\r?\n/u).forEach((line, index) => {
    if (line.trim() === "") {
      return
    }
    const before = violations.length
    inspectJsonValue(JSON.parse(line), file, `$line[${index + 1}]`, violations)
    for (const violation of violations.slice(before)) {
      violation.line = index + 1
    }
  })
}

async function parseHarn(file: string): Promise<AstNode> {
  const { stdout } = await execFileAsync(resolve(sourceRepoRoot, "scripts/harnw"), ["parse", "--json", file], {
    cwd: repoRoot,
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  })
  const envelope: unknown = JSON.parse(stdout)
  if (!isRecord(envelope) || envelope.ok !== true || !isRecord(envelope.data)) {
    throw new Error(`harn parse did not return an AST for ${file}`)
  }
  return envelope.data
}

function walkAst(value: unknown, visit: (node: AstNode) => void): void {
  if (Array.isArray(value)) {
    value.forEach((child) => walkAst(child, visit))
    return
  }
  if (!isRecord(value)) {
    return
  }
  visit(value)
  Object.values(value).forEach((child) => walkAst(child, visit))
}

function dictEntries(node: AstNode): Array<{ key: AstNode; value: AstNode }> {
  if (node.kind !== "DictLiteral" || !Array.isArray(node.fields)) {
    return []
  }
  return node.fields.filter(
    (entry): entry is { key: AstNode; value: AstNode } =>
      isRecord(entry) && isRecord(entry.key) && isRecord(entry.value),
  )
}

function literalKey(node: AstNode): string | undefined {
  return node.kind === "StringLiteral" && typeof node.fields === "string" ? node.fields : undefined
}

function boolLiteral(node: AstNode): boolean | undefined {
  return node.kind === "BoolLiteral" && typeof node.fields === "boolean" ? node.fields : undefined
}

function identifierName(node: AstNode): string | undefined {
  return node.kind === "Identifier" && typeof node.fields === "string" ? node.fields : undefined
}

function optionalPropertyName(node: AstNode): string | undefined {
  if (node.kind !== "OptionalPropertyAccess" || !isRecord(node.fields)) {
    return undefined
  }
  return typeof node.fields.property === "string" ? node.fields.property : undefined
}

function isAuthorityName(name: string | undefined): boolean {
  return name !== undefined && authorityFields.some((field) => field === name)
}

function isAuthorityExpression(node: AstNode): boolean {
  if (boolLiteral(node) !== undefined) {
    return true
  }
  if (isAuthorityName(identifierName(node)) || isAuthorityName(optionalPropertyName(node))) {
    return true
  }
  if (node.kind === "BinaryOp" && isRecord(node.fields) && node.fields.op === "??") {
    return isRecord(node.fields.left) && isRecord(node.fields.right)
      ? isAuthorityExpression(node.fields.left) && isAuthorityExpression(node.fields.right)
      : false
  }
  return false
}

function entryWithLiteralKey(
  entries: Array<{ key: AstNode; value: AstNode }>,
  key: string,
): { key: AstNode; value: AstNode } | undefined {
  return entries.find((entry) => literalKey(entry.key) === key)
}

async function inspectHarn(file: string, violations: Violation[]): Promise<void> {
  const ast = await parseHarn(file)
  walkAst(ast, (node) => {
    const entries = dictEntries(node)
    const verification = entryWithLiteralKey(entries, verificationField)
    if (verification === undefined) {
      return
    }
    if (verification.value.kind === "DictLiteral" || verification.value.kind === "ListLiteral") {
      return
    }
    const authority = entries.find((entry) => authorityFields.some((field) => literalKey(entry.key) === field))
    const missingAuthorityExpectation = entryWithLiteralKey(entries, missingAuthorityExpectationField)
    if (authority === undefined && boolLiteral(missingAuthorityExpectation?.value ?? {}) === true) {
      return
    }
    if (authority !== undefined && isAuthorityExpression(authority.value)) {
      return
    }
    const line = node.span?.line ?? 1
    if (authority !== undefined) {
      violations.push({ file, line, message: "verification authority field must be a bool" })
      return
    }
    violations.push({
      file,
      line,
      message: "verification requires an explicitly propagated bool authority field",
    })
  })
}

const files = (requestedPaths.length > 0 ? roots.flatMap(filesUnder) : repositoryFixtureFiles()).sort()
requireEvidence(files.length, "fixture-verdict-authority", `fixture files under ${roots.join(", ")}`)
const violationsByFile = files.map((): Violation[] => [])
const harnFileIndexes = files.flatMap((file, index) => extname(file) === ".harn" ? [index] : [])

for (const [index, file] of files.entries()) {
  if (extname(file) === ".harn") {
    continue
  }
  try {
    inspectJson(file, violationsByFile[index])
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    violationsByFile[index].push({ file, line: 1, message })
  }
}

let nextHarnFile = 0
const parseConcurrency = Math.min(8, readCpuCapacity().cpus, harnFileIndexes.length)
async function parseWorker(): Promise<void> {
  while (nextHarnFile < harnFileIndexes.length) {
    const fileIndex = harnFileIndexes[nextHarnFile]
    nextHarnFile += 1
    const file = files[fileIndex]
    try {
      await inspectHarn(file, violationsByFile[fileIndex])
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error)
      violationsByFile[fileIndex].push({ file, line: 1, message })
    }
  }
}
await Promise.all(Array.from({ length: parseConcurrency }, parseWorker))

const violations = violationsByFile.flat()

for (const violation of violations) {
  console.error(`${relative(repoRoot, violation.file)}:${violation.line}: ${violation.message}`)
}
console.log(
  `fixture-verdict-authority: files=${files.length} harn=${harnFileIndexes.length} ` +
    `json=${files.length - harnFileIndexes.length} parse_jobs=${parseConcurrency} violations=${violations.length}`,
)
process.exitCode = violations.length === 0 ? 0 : 1
