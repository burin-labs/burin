#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// gh-state drift gate for spec/cross-surface-feature-matrix.json (#2225).
//
// The offline checker (scripts/check-cross-surface-matrix.harn) enforces that
// every partial/planned cell *references* a tracking issue, but it cannot see
// issue state — so the matrix can silently rot while staying green when those
// issues get closed. This script extracts every tracking-issue ref from
// partial/planned cells (plus the tracked_owner_issues registry), plus
// explicit "open/live/active owner" claims in companion docs, and verifies each
// one is still OPEN on GitHub, batching the lookups through a single `gh api
// graphql` call per repository.
//
// Requires an authenticated `gh` CLI; when gh is missing or unauthenticated it
// prints a loud SKIP notice and exits 0 so offline/local runs stay usable.
//
// Usage: pnpm run check:matrix-tracking-issues

import { execFileSync } from "node:child_process"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const SPEC_PATH = path.join(ROOT_DIR, "spec", "cross-surface-feature-matrix.json")
const DOC_OPEN_OWNER_PATHS = [
  path.join(ROOT_DIR, "docs", "competitive", "opencode-gap-map.md"),
]

const ISSUE_REF = /^([A-Za-z0-9-]+)\/([A-Za-z0-9._-]+)#(\d+)$/
const MARKDOWN_GITHUB_ISSUE_LINK =
  /\[#\d+\]\(https:\/\/github\.com\/([A-Za-z0-9-]+)\/([A-Za-z0-9._-]+)\/issues\/(\d+)\)/g
const DRIFT_STATUSES = new Set(["partial", "planned"])

interface IssueRef {
  owner: string
  repo: string
  number: number
}

/** ref string -> JSON-path-ish contexts where it appears */
type RefMap = Map<string, string[]>

function recordRef(refs: RefMap, ref: string, context: string): void {
  const contexts = refs.get(ref) ?? []
  contexts.push(context)
  refs.set(ref, contexts)
}

function labelFor(value: Record<string, unknown>, index: number): string {
  for (const key of ["id", "name", "ref"]) {
    const candidate = value[key]
    if (typeof candidate === "string" && candidate !== "") {
      return candidate
    }
  }
  return String(index)
}

function collectRefs(value: unknown, context: string, refs: RefMap): void {
  if (Array.isArray(value)) {
    value.forEach((item, index) => {
      const label =
        item !== null && typeof item === "object" && !Array.isArray(item)
          ? labelFor(item as Record<string, unknown>, index)
          : String(index)
      collectRefs(item, `${context}[${label}]`, refs)
    })
    return
  }
  if (value === null || typeof value !== "object") {
    return
  }
  const record = value as Record<string, unknown>
  const status = record.status
  const trackingIssue = record.tracking_issue
  if (
    typeof status === "string" &&
    DRIFT_STATUSES.has(status) &&
    typeof trackingIssue === "string" &&
    trackingIssue !== ""
  ) {
    recordRef(refs, trackingIssue, `${context} (status=${status})`)
  }
  // tracked_owner_issues registry rows: { ref, description }
  const registryRef = record.ref
  if (typeof registryRef === "string" && ISSUE_REF.test(registryRef)) {
    recordRef(refs, registryRef, context)
  }
  for (const [key, child] of Object.entries(record)) {
    collectRefs(child, `${context}.${key}`, refs)
  }
}

function sentenceLooksLikeOpenOwnerClaim(sentence: string): boolean {
  const words = String.raw`(?:[a-z0-9_-]+\W+){0,8}`
  const openThenOwner = new RegExp(String.raw`\b(?:open|live|active)\W+${words}(?:owner|tracking)\b`, "i")
  const ownerThenOpen = new RegExp(String.raw`\b(?:owner|tracking)\W+${words}(?:open|live|active)\b`, "i")
  return openThenOwner.test(sentence) || ownerThenOpen.test(sentence)
}

function collectMarkdownOpenOwnerClaims(filePath: string, refs: RefMap): void {
  const relativePath = path.relative(ROOT_DIR, filePath)
  const text = fs.readFileSync(filePath, "utf8")
  const sentences = text.replace(/\s+/g, " ").split(/(?<=[.!?])\s+/)
  for (const sentence of sentences) {
    if (!sentenceLooksLikeOpenOwnerClaim(sentence)) {
      continue
    }

    for (const match of sentence.matchAll(MARKDOWN_GITHUB_ISSUE_LINK)) {
      const owner = match[1]
      const repo = match[2]
      const number = Number(match[3])
      recordRef(refs, `${owner}/${repo}#${number}`, `${relativePath}: open-owner claim`)
    }
  }
}

function parseRef(ref: string): IssueRef | null {
  const match = ISSUE_REF.exec(ref)
  if (!match) {
    return null
  }
  return { owner: match[1], repo: match[2], number: Number(match[3]) }
}

function ghAvailable(): boolean {
  try {
    execFileSync("gh", ["auth", "status"], { stdio: "ignore" })
    return true
  } catch {
    return false
  }
}

/** Batch-resolve issue states for one repo via a single GraphQL query. */
function fetchStates(owner: string, repo: string, numbers: number[]): Map<number, string> {
  const fields = numbers
    .map(
      (n) =>
        `i${n}: issueOrPullRequest(number: ${n}) { ... on Issue { state } ... on PullRequest { state } }`,
    )
    .join("\n")
  const query = `query { repository(owner: ${JSON.stringify(owner)}, name: ${JSON.stringify(repo)}) {\n${fields}\n} }`
  let raw = ""
  try {
    raw = execFileSync("gh", ["api", "graphql", "-f", `query=${query}`], {
      encoding: "utf8",
    })
  } catch (error) {
    // gh exits non-zero when any alias resolves to a GraphQL error (e.g. a
    // deleted issue) but still prints the partial data envelope on stdout.
    const stdout =
      error !== null && typeof error === "object" && "stdout" in error
        ? (error as { stdout: unknown }).stdout
        : null
    if (typeof stdout !== "string" || stdout === "") {
      throw error
    }
    raw = stdout
  }
  const parsed: unknown = JSON.parse(raw)
  const states = new Map<number, string>()
  if (parsed === null || typeof parsed !== "object") {
    return states
  }
  const data = (parsed as Record<string, unknown>).data
  if (data === null || typeof data !== "object") {
    return states
  }
  const repository = (data as Record<string, unknown>).repository
  if (repository === null || typeof repository !== "object") {
    return states
  }
  for (const [alias, node] of Object.entries(repository as Record<string, unknown>)) {
    const number = Number(alias.slice(1))
    if (!Number.isFinite(number)) {
      continue
    }
    if (node !== null && typeof node === "object") {
      const state = (node as Record<string, unknown>).state
      if (typeof state === "string") {
        states.set(number, state)
      }
    }
  }
  return states
}

function chunk<T>(items: T[], size: number): T[][] {
  const out: T[][] = []
  for (let i = 0; i < items.length; i += size) {
    out.push(items.slice(i, i + size))
  }
  return out
}

/** Walk every nested record, counting those that satisfy `predicate`. */
function countRecords(value: unknown, predicate: (record: Record<string, unknown>) => boolean): number {
  if (Array.isArray(value)) {
    return value.reduce<number>((sum, item) => sum + countRecords(item, predicate), 0)
  }
  if (value === null || typeof value !== "object") {
    return 0
  }
  const record = value as Record<string, unknown>
  const self = predicate(record) ? 1 : 0
  return Object.values(record).reduce<number>((sum, child) => sum + countRecords(child, predicate), self)
}

function hasTrackingIssue(record: Record<string, unknown>): boolean {
  return typeof record.tracking_issue === "string" && record.tracking_issue !== ""
}

/**
 * Rows carrying a tracking_issue at all, found by FIELD NAME only.
 *
 * Deliberately blind to the status vocabulary, so it still sees the rows in the
 * one case that matters: when a status rename has made `collectRefs` skip them.
 */
function countTrackingIssueCarriers(value: unknown): number {
  return countRecords(value, hasTrackingIssue)
}

/** Rows `collectRefs` actually acts on — the same condition it applies. */
function countRecognizedDriftRows(value: unknown): number {
  return countRecords(
    value,
    (record) =>
      typeof record.status === "string" && DRIFT_STATUSES.has(record.status) && hasTrackingIssue(record),
  )
}

function main(): number {
  const spec: unknown = JSON.parse(fs.readFileSync(SPEC_PATH, "utf8"))
  const refs: RefMap = new Map()
  collectRefs(spec, "$", refs)

  // Positive control for the status-driven half of the walk.
  //
  // `carriers` counts rows holding a tracking_issue by FIELD NAME alone, so it
  // still sees them when the status vocabulary drifts. `recognized` counts the
  // rows collectRefs actually acted on, which is exactly the DRIFT_STATUSES-keyed
  // condition. Comparing the two is the point: structural evidence says the
  // matrix is tracking work, while the vocabulary-keyed reader found none of it.
  //
  // recognized < carriers is normal (a shipped row may keep its tracking_issue).
  // recognized == 0 while carriers > 0 is not: it means this gate went blind.
  //
  // Neither `refs.size` nor a post-merge check would do. Registry rows land refs
  // via a `ref` field regardless of status, and a single markdown claim also
  // keeps `refs` non-empty — either would mask an entirely blind status walk.
  const carriers = countTrackingIssueCarriers(spec)
  const recognized = countRecognizedDriftRows(spec)
  if (carriers > 0 && recognized === 0) {
    console.error(
      `check-matrix-tracking-issues: ${carriers} record(s) in `
        + `${path.relative(ROOT_DIR, SPEC_PATH)} carry a tracking_issue, but none had a status `
        + `this gate recognises, so it verified nothing from the matrix. The matrix has not gone `
        + `quiet — this gate stopped reading it. Expected statuses: `
        + `${[...DRIFT_STATUSES].join("/")}.`,
    )
    return 1
  }

  for (const docPath of DOC_OPEN_OWNER_PATHS) {
    collectMarkdownOpenOwnerClaims(docPath, refs)
  }

  if (refs.size === 0) {
    console.log(
      "check-matrix-tracking-issues: no tracking-issue refs or open-owner claims found.",
    )
    return 0
  }

  if (!ghAvailable()) {
    console.log(
      [
        "##############################################################",
        "# SKIPPED: check-matrix-tracking-issues needs an authenticated",
        "# `gh` CLI and network access. Tracking-issue state was NOT",
        "# verified — closed-issue drift in the cross-surface matrix",
        "# will not be detected by this run. Run `gh auth login` and",
        "# re-run `pnpm run check:matrix-tracking-issues` to verify.",
        "##############################################################",
      ].join("\n"),
    )
    return 0
  }

  // Group refs per repository so each repo costs one GraphQL round-trip.
  const byRepo = new Map<string, { ref: IssueRef; raw: string }[]>()
  const malformed: string[] = []
  for (const raw of refs.keys()) {
    const parsed = parseRef(raw)
    if (!parsed) {
      malformed.push(raw)
      continue
    }
    const key = `${parsed.owner}/${parsed.repo}`
    const rows = byRepo.get(key) ?? []
    rows.push({ ref: parsed, raw })
    byRepo.set(key, rows)
  }

  const failures: string[] = []
  for (const raw of malformed) {
    failures.push(`${raw}: malformed issue ref (expected owner/repo#number)`)
  }

  let checked = 0
  for (const [repoKey, rows] of byRepo) {
    const [owner, repo] = repoKey.split("/")
    const numbers = [...new Set(rows.map((row) => row.ref.number))]
    const states = new Map<number, string>()
    for (const batch of chunk(numbers, 50)) {
      for (const [number, state] of fetchStates(owner, repo, batch)) {
        states.set(number, state)
      }
    }
    for (const row of rows) {
      checked += 1
      const state = states.get(row.ref.number)
      if (state === undefined) {
        failures.push(`${row.raw}: not found in ${repoKey} (deleted or transferred?)`)
      } else if (state !== "OPEN") {
        failures.push(`${row.raw}: state=${state} — repoint to a live successor issue`)
      }
    }
  }

  if (failures.length > 0) {
    console.error(
      `check-matrix-tracking-issues: ${failures.length} rotted tracking-issue ref(s):`,
    )
    for (const failure of failures) {
      console.error(`  - ${failure}`)
      for (const context of refs.get(failure.split(":")[0]) ?? []) {
        console.error(`      at ${context}`)
      }
    }
    console.error(
      "Every partial/planned matrix cell and explicit open-owner doc claim must cite an OPEN tracking issue; see issue #2225 for the repoint protocol.",
    )
    return 1
  }

  console.log(
    `check-matrix-tracking-issues: ${checked} tracking-issue ref(s) verified OPEN across ${byRepo.size} repo(s).`,
  )
  return 0
}

process.exit(main())
