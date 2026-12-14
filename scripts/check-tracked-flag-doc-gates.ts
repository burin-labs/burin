#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Fails when a pipeline doc comment names `agent.<key>` as a live gate but
// that key is not in tracked_flags().
//
// Retired flags leave prose behind that still says "gated by `agent.foo`".
// Audits then score the missing gate as a defect and nearly reverse the
// retirement (#6626). This gate makes the invariant structural: a comment
// that claims a flag is a gate must name a flag that still exists.
//
// Mentions that the flag was retired / is NOT flag-gated are left alone —
// those are the honest residue of the retirement, not a claim that the
// gate is live.

import { readdirSync, readFileSync, lstatSync } from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

import { loadEvalFlagCatalog } from "./lib/eval-flag-catalog.ts"
import { gateInputDirs, gateReadRoots, gateReadsName, requireEvidence } from "./lib/gate-evidence.ts"

const GATE = "check-tracked-flag-doc-gates"
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const [PIPELINES_REL] = gateReadRoots(GATE)
const SKIP_DIRS = new Set([".build", "node_modules", "dist", ".git"])

const FLAG_RE = /`agent\.([a-z][a-z0-9_.]*)`/g

const GATE_PHRASE_RE =
  /\b(?:gated by|flag-gated|flag gated|tracked flag|feature flag|=off overlay|on by default|off by default|default-on|default on|default-off|default off|flag is on|flag is off)\b/i

const HONEST_RESIDUE_RE =
  /\b(?:retired|not flag-gated|no longer|was gated|vestigial|unconditional(?: floor)?|no feature flag|not gated|cut over from|upgrade of the)\b/i

export type DocGateHit = {
  file: string
  line: number
  key: string
  excerpt: string
}

function toRepoPath(absolutePath: string): string {
  return path.relative(ROOT, absolutePath).split(path.sep).join("/")
}

function listPipelineSources(): string[] {
  const files: string[] = []
  const [root] = gateInputDirs(ROOT, GATE)
  function visit(dir: string): void {
    for (const name of readdirSync(dir).sort()) {
      const abs = path.join(dir, name)
      const stat = lstatSync(abs)
      if (stat.isSymbolicLink()) continue
      if (stat.isDirectory()) {
        if (!SKIP_DIRS.has(name)) visit(abs)
        continue
      }
      if (!stat.isFile()) continue
      if (!gateReadsName(GATE, PIPELINES_REL, name)) continue
      files.push(abs)
    }
  }
  visit(root)
  requireEvidence(files.length, GATE, `.harn sources under ${PIPELINES_REL}`)
  return files.sort()
}

/**
 * Collect comment/doc text with originating line numbers.
 * String-aware so `//` inside a string is not a comment.
 */
export function commentLinesOf(source: string): { line: number; text: string }[] {
  const out: { line: number; text: string }[] = []
  let i = 0
  let line = 1
  let inString = false
  let stringChar = ""
  let inLineComment = false
  let inBlockComment = false
  let commentStartLine = 1
  let commentBuf = ""

  const flush = (): void => {
    if (commentBuf.trim()) out.push({ line: commentStartLine, text: commentBuf })
    commentBuf = ""
  }

  while (i < source.length) {
    const ch = source[i]
    const next = source[i + 1]
    if (inLineComment) {
      if (ch === "\n") {
        flush()
        inLineComment = false
        line++
      } else {
        commentBuf += ch
      }
      i++
      continue
    }
    if (inBlockComment) {
      if (ch === "*" && next === "/") {
        flush()
        inBlockComment = false
        i += 2
        continue
      }
      commentBuf += ch
      if (ch === "\n") line++
      i++
      continue
    }
    if (inString) {
      if (ch === "\\") {
        i += 2
        continue
      }
      if (ch === stringChar) inString = false
      if (ch === "\n") line++
      i++
      continue
    }
    if (ch === '"' || ch === "'") {
      inString = true
      stringChar = ch
      i++
      continue
    }
    if (ch === "/" && next === "/") {
      inLineComment = true
      commentStartLine = line
      commentBuf = ""
      i += 2
      continue
    }
    if (ch === "/" && next === "*") {
      inBlockComment = true
      commentStartLine = line
      commentBuf = ""
      i += 2
      continue
    }
    if (ch === "{" && next === "{" && source[i + 2] === "#") {
      let j = i + 3
      let commentLine = line
      let buf = ""
      while (j < source.length) {
        if (source[j] === "#" && source[j + 1] === "}" && source[j + 2] === "}") {
          if (buf.trim()) out.push({ line: commentLine, text: buf })
          i = j + 3
          break
        }
        buf += source[j]
        if (source[j] === "\n") line++
        j++
      }
      if (j >= source.length) {
        if (buf.trim()) out.push({ line: commentLine, text: buf })
        break
      }
      continue
    }
    if (ch === "\n") line++
    i++
  }
  if (inLineComment || inBlockComment) flush()
  return out
}

export function findStaleDocGates(
  comments: { line: number; text: string }[],
  tracked: Set<string>,
  file: string,
): DocGateHit[] {
  const hits: DocGateHit[] = []
  for (const comment of comments) {
    if (HONEST_RESIDUE_RE.test(comment.text)) continue
    if (!GATE_PHRASE_RE.test(comment.text)) continue
    for (const match of comment.text.matchAll(FLAG_RE)) {
      const key = `agent.${match[1]}`
      if (tracked.has(key)) continue
      hits.push({
        file,
        line: comment.line,
        key,
        excerpt: comment.text.replace(/\s+/g, " ").trim().slice(0, 160),
      })
    }
  }
  return hits
}

function main(): void {
  const tracked = new Set(loadEvalFlagCatalog().flags)
  const files = listPipelineSources()
  const hits: DocGateHit[] = []
  for (const abs of files) {
    const rel = toRepoPath(abs)
    const comments = commentLinesOf(readFileSync(abs, "utf8"))
    hits.push(...findStaleDocGates(comments, tracked, rel))
  }
  if (hits.length === 0) {
    console.log(
      `${GATE}: OK — every agent.* gate named in a pipeline doc comment exists in tracked_flags().`,
    )
    return
  }
  console.error(
    `${GATE}: these doc comments name a flag as a live gate, but the key is ` +
      "not in tracked_flags(). Restore the gate or fix the prose:\n",
  )
  for (const hit of hits) {
    console.error(`    ${hit.file}:${hit.line}: ${hit.key} — ${hit.excerpt}`)
  }
  process.exit(1)
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main()
}

export { listPipelineSources }
