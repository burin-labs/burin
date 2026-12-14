#!/usr/bin/env node

// Merging a pull request must not SHRINK a shared registry.
//
// Every other gate in scripts/ judges one tree. This one judges a merge, because
// the defect it exists to catch is invisible in any single tree: a branch whose
// diff silently discards work that landed on the target after the branch forked.
// A clean revert is a perfectly valid tree, so it compiles, it lints, the
// ratchets pass, and the suite is green — while the repository comes out the
// other side with one fewer gate than it went in with (bc#5737).
//
// The observed instance: `git reset --soft origin/main && git commit` moves HEAD
// but KEEPS the index, so the index still held the tree from the branch's
// original base and the resulting commit recorded a diff from the newer base
// back to the older tree. Nothing anywhere noticed. The same shape comes out of
// a conflict resolved by taking "our" side wholesale, a squash or cherry-pick
// against the wrong base, or `git apply` of a patch generated from an older base
// — all routine in a parallel-lane workflow.
//
// Scope is deliberately narrow: the three registries below, where an entry
// disappearing REMOVES A GATE and nothing else objects. That silence is measured
// per registry, not assumed — see `docs/design/registry-shrink-guard.md` for the
// probe and its results, and for the registries deliberately left out because
// shrinking them is the goal (burndown ledgers) or is already self-detecting.
//
// The predicate is `keys(mergeBase) ∩ keys(base) \ keys(head)`: the entry
// existed when this branch forked, the target still has it, and the branch no
// longer does. All three conjuncts are load-bearing.
//
// The tempting simplification — `keys(base) \ keys(head)` — is WRONG, and
// expensively so. It fires on any branch that is merely behind the target,
// because entries added to the target after the fork are trivially "missing"
// from the branch. Those are not lost at merge: a three-way merge (and a squash,
// which applies `mergeBase..head` onto the target) keeps an addition the branch
// never touched. In a repo with dozens of concurrent lanes that gate would be
// red almost always, and a gate that cries wolf gets switched off — a worse
// outcome than not shipping one. This was not reasoned out in advance; the first
// implementation used the wrong predicate and went red against real `origin/main`
// on its own branch, which is how the flaw surfaced.
//
// Intersecting with `keys(mergeBase)` keeps the incident in scope rather than
// narrowing it away, because `git reset --soft <base>` rewrites the branch to
// claim the base tip as its parent — so the merge base BECOMES the base tip, the
// intersection is the whole of `keys(base)`, and every entry the stale index
// dropped is caught.
//
// A legitimate removal stays possible, but only by SAYING SO: one
// `Allow-registry-removal: <registry> <key>` trailer per key, in a commit on the
// branch. Per-key rather than a blanket `--force` so that waving one entry past
// cannot wave the next one past too, and a trailer naming a key that is not
// actually being removed is itself an error, so the allowance cannot be
// copy-pasted forward. Branch commits are squashed away at merge, so
// push CI recovers them from the exact merged PR's original commits.

import { execFileSync } from "node:child_process"
import path from "node:path"
import process from "node:process"
import { load } from "js-yaml"

import { requireEvidence } from "./lib/gate-evidence.ts"
import { integratedSourceReader, mergedCommitMessages } from "./lib/registry-merge-provenance.ts"
import { jobs } from "./lint-harn.ts"

const SELF_ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..")
const GATE = "check-registry-shrink"
const TRAILER = "Allow-registry-removal"

type Registry = {
  id: string
  file: string
  // What one key buys, in the reader's terms — this lands in the failure
  // message, where the question is always "so what did I just delete?"
  protects: string
  extract: (content: string) => string[]
}

// ---------------------------------------------------------------------------
// Extractors
//
// These read FILE CONTENT rather than calling the real resolver, because the
// gate has to read both sides of the merge and the base side only exists as a
// blob (`git show <sha>:<path>`). Running base-revision code to enumerate it
// would mean executing a checkout we do not have.
//
// The cost of parsing instead of resolving is drift, so `assertExtractorsMatchResolvers`
// below pins the one registry that has a real resolver against it at HEAD.
// ---------------------------------------------------------------------------

// `export const jobs: Job[] = [ ... ]` in scripts/lint-harn.ts. This registry IS
// what CI runs — the file says so itself — so a label dropped here is a check
// that stops running.
function extractLintHarnJobs(content: string): string[] {
  const start = content.indexOf("export const jobs: Job[] = [")
  if (start < 0) {
    throw new Error(
      `${GATE}: scripts/lint-harn.ts no longer declares 'export const jobs: Job[] = ['. `
        + `The extractor cannot find the registry, so it would report zero jobs and pass `
        + `vacuously. Repoint it at the new declaration.`,
    )
  }
  // The array ends at the first `]` that begins a line, which is how the file is
  // formatted; nested arrays inside entries are indented.
  const end = content.indexOf("\n]", start)
  if (end < 0) {
    throw new Error(`${GATE}: could not find the end of the jobs array in scripts/lint-harn.ts`)
  }
  const block = content.slice(start, end)
  return [...block.matchAll(/\blabel:\s*"([^"]+)"/g)].map((m) => m[1])
}

// `--job <label>` inside the package.json aggregates. `test` alone fans out to
// over a hundred suites; an entry dropped there is a suite that runs nowhere,
// and the coverage ratchet does not notice because the script is still DEFINED,
// just no longer INVOKED.
function extractPackageJsonJobs(content: string): string[] {
  const parsed: unknown = JSON.parse(content)
  const scripts = (parsed as { scripts?: Record<string, string> })?.scripts ?? {}
  const keys: string[] = []
  for (const [scriptName, initialBody] of Object.entries(scripts)) {
    if (typeof initialBody !== "string") {
      continue
    }
    let body = initialBody
    const visited = new Set([scriptName])
    // This anchored command executes the named body through admission. Merely
    // mentioning a script (for example in echo output) proves no reachability.
    // Keep the public aggregate's identity when its fan-out moves behind it.
    for (;;) {
      const delegated = body.match(/^scripts\/actions-runner-window-guard\.sh run -- pnpm run ([\w:.-]+)$/)?.[1]
      if (delegated === undefined) break
      if (visited.has(delegated) || typeof scripts[delegated] !== "string") {
        throw new Error(`${GATE}: cannot measure package script delegation from ${scriptName} to ${delegated}`)
      }
      visited.add(delegated)
      body = scripts[delegated]
    }
    for (const match of body.matchAll(/--job\s+(\S+)/g)) {
      keys.push(`${scriptName} ${match[1]}`)
    }
  }
  return keys
}

// The external path-filter registry consumed by the `changes` job. A glob
// dropped from a filter is how a gate stops running on exactly the change it
// exists to judge.
function extractCiPathFilters(content: string): string[] {
  const record = (value: unknown, label: string): Record<string, unknown> => {
    if (value === null || typeof value !== "object" || Array.isArray(value)) {
      throw new Error(`${GATE}: ${label} must be a YAML mapping; refusing an unmeasured registry`)
    }
    return value as Record<string, unknown>
  }
  // Use the action's YAML library so anchors and aliases have the same meaning
  // in the measurement as they do when CI selects a job.
  const filters = record(load(content), "path filters")
  const keys: string[] = []
  for (const [name, globs] of Object.entries(filters)) {
    if (!Array.isArray(globs) || !globs.every((glob) => typeof glob === "string")) {
      throw new Error(`${GATE}: filter ${name} must be a list of path strings`)
    }
    for (const glob of globs) keys.push(`${name} ${glob}`)
  }
  if (keys.length === 0) throw new Error(`${GATE}: path filters contain no measured entries`)
  return keys
}

const REGISTRIES: Registry[] = [
  {
    id: "lint-harn-jobs",
    file: "scripts/lint-harn.ts",
    protects: "a lint:harn check that CI runs",
    extract: extractLintHarnJobs,
  },
  {
    id: "package-json-jobs",
    file: "package.json",
    protects: "a suite an aggregate script fans out to",
    extract: extractPackageJsonJobs,
  },
  {
    id: "ci-path-filters",
    file: ".github/ci-path-filters.yml",
    protects: "a path that makes a CI job run",
    extract: extractCiPathFilters,
  },
]

// ---------------------------------------------------------------------------
// git
// ---------------------------------------------------------------------------

// The repository under test. Defaults to the repo this script lives in; the
// behavioral suite points it at throwaway fixture repos so the assertions are
// about the shipped exit code rather than a re-implementation.
let repoRoot = SELF_ROOT

function git(args: string[]): string {
  return execFileSync("git", args, { cwd: repoRoot, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 })
}

function resolveCommit(ref: string): string {
  try {
    return git(["rev-parse", "--verify", `${ref}^{commit}`]).trim()
  } catch {
    throw new Error(
      `${GATE}: cannot resolve '${ref}' to a commit. This gate compares two revisions and has `
        + `nothing to say without both, so it fails rather than skipping — a skip here would be `
        + `indistinguishable from a pass.`,
    )
  }
}

// Absent file reads as empty rather than throwing: a registry file that does not
// exist yet on one side is a legitimate state (the file was added), and a file
// that vanished entirely is the maximal shrink, which the key diff reports in
// full rather than as one opaque error.
function showFile(rev: string, file: string): string | null {
  try {
    return git(["show", `${rev}:${file}`])
  } catch {
    return null
  }
}

// The commit on the target that introduced the entry now going missing, for the
// reader who has to work out what they deleted and when.
//
// No "did this land after your fork?" claim is attempted, and the reason is
// worth recording: under the predicate above, a reported entry is always present
// at the merge base, so it is always an ancestor of it, so the question always
// answers the same way. An `afterFork` flag here could never be true — dead
// weight that would read like real information.
function attributeEntry(baseSha: string, key: string, file: string): string {
  // `-S` takes the raw string. A composite key is "<registry-side name> <value>";
  // the value is what actually appears in the file.
  const needle = key.includes(" ") ? key.slice(key.indexOf(" ") + 1) : key
  try {
    return git([
      "log",
      "--max-count=1",
      "--format=%h %s",
      `-S${needle}`,
      baseSha,
      "--",
      file,
    ]).trim()
  } catch {
    return ""
  }
}

function collectAllowances(body: string): { registry: string; key: string; raw: string }[] {
  const allowances: { registry: string; key: string; raw: string }[] = []
  for (const line of body.split("\n")) {
    const trimmed = line.trim()
    if (!trimmed.startsWith(`${TRAILER}:`)) {
      continue
    }
    const value = trimmed.slice(TRAILER.length + 1).trim()
    const space = value.indexOf(" ")
    if (space < 0) {
      throw new Error(
        `${GATE}: malformed trailer '${trimmed}'. Expected `
          + `'${TRAILER}: <registry> <key>', e.g. `
          + `'${TRAILER}: lint-harn-jobs tool-name-references'.`,
      )
    }
    allowances.push({
      registry: value.slice(0, space),
      key: value.slice(space + 1).trim(),
      raw: trimmed,
    })
  }
  return allowances
}

// ---------------------------------------------------------------------------
// Non-vacuity
// ---------------------------------------------------------------------------

// The one registry with a real resolver is pinned against it. If someone
// reformats the jobs array in a way the regex cannot read, this fails loudly
// instead of quietly extracting a shorter list and reporting "nothing removed"
// on a tree that removed something.
export function assertExtractorMatchesResolver(headContent: string): void {
  const extracted = extractLintHarnJobs(headContent).slice().sort()
  const resolved = jobs.map((job) => job.label).slice().sort()
  const onlyExtracted = extracted.filter((label) => !resolved.includes(label))
  const onlyResolved = resolved.filter((label) => !extracted.includes(label))
  if (onlyExtracted.length === 0 && onlyResolved.length === 0) {
    return
  }
  throw new Error(
    `${GATE}: the lint-harn-jobs extractor has drifted from the real registry.\n`
      + `  parsed from the file but not in jobs: ${onlyExtracted.join(", ") || "(none)"}\n`
      + `  in jobs but not parsed from the file: ${onlyResolved.join(", ") || "(none)"}\n`
      + `The gate reads file text so it can read both sides of a merge, and that text parse must `
      + `keep agreeing with what scripts/lint-harn.ts actually resolves. Fix the extractor in `
      + `scripts/check-registry-shrink.ts; do not relax this assertion.`,
  )
}

// ---------------------------------------------------------------------------

type Removal = { registry: Registry; key: string; commit: string }

export function findRemovals(
  baseSha: string,
  headSha: string,
  mergeBaseSha: string,
): { removals: Removal[]; headContents: Map<string, string> } {
  const removals: Removal[] = []
  const headContents = new Map<string, string>()
  for (const registry of REGISTRIES) {
    const baseContent = showFile(baseSha, registry.file)
    const headContent = showFile(headSha, registry.file)
    if (baseContent === null) {
      // Not yet on the target branch: nothing there can be lost.
      if (headContent !== null) {
        headContents.set(registry.file, headContent)
      }
      continue
    }
    const baseKeys = registry.extract(baseContent)
    requireEvidence(baseKeys.length, GATE, `${registry.id} entries at the merge target`)
    const headKeys = headContent === null ? [] : registry.extract(headContent)
    const headSet = new Set(headKeys)
    if (headContent !== null) {
      headContents.set(registry.file, headContent)
    }
    // A registry file absent at the merge base is new on the target; the branch
    // cannot have deleted anything from it.
    const mergeBaseContent = showFile(mergeBaseSha, registry.file)
    const mergeBaseSet = new Set(mergeBaseContent === null ? [] : registry.extract(mergeBaseContent))
    for (const key of new Set(baseKeys)) {
      // Present at the fork, still on the target, gone from the branch.
      if (headSet.has(key) || !mergeBaseSet.has(key)) {
        continue
      }
      removals.push({ registry, key, commit: attributeEntry(baseSha, key, registry.file) })
    }
  }
  return { removals, headContents }
}

function report(removals: Removal[], allowances: { registry: string; key: string; raw: string }[]): number {
  const allowed = new Set(allowances.map((a) => `${a.registry} ${a.key}`))
  const unallowed = removals.filter((r) => !allowed.has(`${r.registry.id} ${r.key}`))
  const observed = new Set(removals.map((r) => `${r.registry.id} ${r.key}`))
  const stale = allowances.filter((a) => !observed.has(`${a.registry} ${a.key}`))

  const lines: string[] = []
  if (unallowed.length > 0) {
    lines.push(
      `${GATE}: merging this branch would remove ${unallowed.length} registry `
        + `${unallowed.length === 1 ? "entry" : "entries"} that the merge target still has.`,
      "",
    )
    for (const removal of unallowed) {
      lines.push(`  ${removal.registry.id}: ${removal.key}`)
      lines.push(`    in ${removal.registry.file} — this entry is ${removal.registry.protects}`)
      if (removal.commit !== "") {
        lines.push(`    introduced on the target in ${removal.commit}`)
      }
      lines.push(`    -> if you did not mean to remove it, suspect a stale index:`)
      lines.push(`    'git reset --soft' keeps the index, so the commit after it can carry an`)
      lines.push(`    older tree. Compare with 'git diff <target>...HEAD' (three dots).`)
      lines.push(`    -> if you did mean to remove it, declare it:`)
      lines.push(`    ${TRAILER}: ${removal.registry.id} ${removal.key}`)
      lines.push("")
    }
    lines.push(
      "A removal here deletes a check rather than failing one, so it cannot be the silent",
      "default. Add one trailer per entry to a commit on this branch if the removal is",
      "deliberate; push CI recovers branch trailers from the exact merged PR.",
    )
  }
  if (stale.length > 0) {
    if (lines.length > 0) {
      lines.push("")
    }
    lines.push(
      `${GATE}: ${stale.length} stale ${stale.length === 1 ? "allowance" : "allowances"} — `
        + `the trailer names an entry this branch is not removing:`,
      "",
    )
    for (const allowance of stale) {
      lines.push(`  ${allowance.raw}`)
    }
    lines.push(
      "",
      "An allowance that outlives its removal is how a one-off waiver becomes a standing",
      "bypass. Drop the trailer, or correct the registry/key it names.",
    )
  }
  if (lines.length === 0) {
    return 0
  }
  process.stderr.write(`${lines.join("\n")}\n`)
  return 1
}

function usage(): string {
  return (
    "usage: check-registry-shrink.ts --base <ref> [--head <ref>] [--root <dir>]\n"
      + "\n"
      + "  --base  the branch this change will merge into (e.g. origin/main)\n"
      + "  --head  the revision under test (default: HEAD)\n"
      + "  --root  repository to inspect (default: this repo; used by the test suite)\n"
      + "  --github-repository  owner/repo; recover squash trailers on push via authenticated gh\n"
      + "  --merged-source-repository  owner/repo; retire authenticated parent allowances already on base\n"
  )
}

function main(argv: string[]): number {
  let base = ""
  let head = "HEAD"
  let root = ""
  let githubRepository = ""
  let mergedSourceRepository = ""
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]
    if (arg === "--base") {
      base = argv[index + 1] ?? ""
      index += 1
    } else if (arg === "--head") {
      head = argv[index + 1] ?? "HEAD"
      index += 1
    } else if (arg === "--root") {
      root = argv[index + 1] ?? ""
      index += 1
    } else if (arg === "--github-repository") {
      githubRepository = argv[index + 1] ?? ""
      if (githubRepository === "") throw new Error("--github-repository requires owner/repo")
      index += 1
    } else if (arg === "--merged-source-repository") {
      mergedSourceRepository = argv[index + 1] ?? ""
      if (mergedSourceRepository === "") throw new Error("--merged-source-repository requires owner/repo")
      index += 1
    } else if (arg === "--help" || arg === "-h") {
      process.stdout.write(usage())
      return 0
    } else {
      process.stderr.write(`${GATE}: unknown argument '${arg}'\n${usage()}`)
      return 2
    }
  }
  if (base === "") {
    process.stderr.write(`${GATE}: --base is required\n${usage()}`)
    return 2
  }
  if (githubRepository !== "" && mergedSourceRepository !== "") {
    throw new Error("registry merge provenance: push recovery and integrated source modes are mutually exclusive")
  }
  if (root !== "") {
    repoRoot = path.resolve(root)
  }

  // Resolved to SHAs immediately and echoed. `origin/main` is a shared ref that
  // another lane's fetch readvances mid-run, which is exactly how the bc#5737
  // investigation produced a false alarm; pinning it here makes the comparison
  // reproducible and auditable after the fact.
  const baseSha = resolveCommit(base)
  const headSha = resolveCommit(head)
  let mergeBaseSha: string
  try {
    mergeBaseSha = git(["merge-base", baseSha, headSha]).trim()
  } catch {
    process.stderr.write(
      `${GATE}: ${baseSha} and ${headSha} have no merge base, so "what landed after this branch `
        + `forked" is undefined. Fetch the target branch and retry.\n`,
    )
    return 1
  }

  process.stdout.write(
    `${GATE}: base ${baseSha.slice(0, 9)} (${base}), head ${headSha.slice(0, 9)}, `
      + `merge-base ${mergeBaseSha.slice(0, 9)}\n`,
  )

  const { removals, headContents } = findRemovals(baseSha, headSha, mergeBaseSha)

  // The cross-check compares a parse of the checked-out scripts/lint-harn.ts
  // against the `jobs` this process imported from it, so it is only meaningful
  // when the repo under test IS this repo at its working revision. Both the
  // running and the not-running case are announced: a cross-check that could
  // quietly stop happening is the failure mode it exists to prevent. CI never
  // passes --root, so CI always runs it.
  const lintHarnHead = headContents.get("scripts/lint-harn.ts")
  if (repoRoot !== SELF_ROOT) {
    process.stdout.write(`${GATE}: resolver cross-check skipped (--root ${repoRoot})\n`)
  } else if (lintHarnHead === undefined) {
    throw new Error(
      `${GATE}: scripts/lint-harn.ts is absent at ${headSha.slice(0, 9)}, so the resolver `
        + `cross-check cannot run. The job registry is the gate's own subject; refusing to pass.`,
    )
  } else if (headSha !== resolveCommit("HEAD")) {
    throw new Error(
      `${GATE}: --head ${headSha.slice(0, 9)} is not the checked-out revision, so the parsed `
        + `job list cannot be pinned against the imported one. Re-run without --head, or pass `
        + `--root to inspect another repository.`,
    )
  } else {
    assertExtractorMatchesResolver(lintHarnHead)
    process.stdout.write(`${GATE}: resolver cross-check ok (${jobs.length} lint:harn jobs)\n`)
  }

  const range = `${mergeBaseSha}..${headSha}`
  const integrated = mergedSourceRepository === "" ? undefined : integratedSourceReader(
    mergedSourceRepository,
    sha => {
      // An absent object cannot prove ancestry. The selected base is pinned.
      try { git(["merge-base", "--is-ancestor", sha, baseSha]); return true } catch { return false }
    },
  )
  const allowances = git(["rev-list", range]).trim().split("\n").filter(Boolean).flatMap(commit => {
    const own = collectAllowances(git(["show", "-s", "--format=%B", commit]))
    if (own.length > 0 && integrated?.(commit)) {
      process.stdout.write(`${GATE}: retired integrated source allowance ${commit.slice(0, 9)}\n`)
      return []
    }
    return own
  })
  let status = 0
  if (githubRepository !== "") {
    // Push-only recovery, scoped to each actual merge. An allowance from one
    // PR cannot authorize a removal introduced by a neighboring direct push.
    for (const commit of git(["rev-list", "--first-parent", range]).trim().split("\n").filter(Boolean)) {
      const parent = resolveCommit(`${commit}^`)
      const ownRemovals = findRemovals(parent, commit, parent).removals
      const ownAllowances = collectAllowances(git(["log", "--format=%B%x00", `${parent}..${commit}`]))
      if (ownRemovals.some(r => !ownAllowances.some(a => a.registry === r.registry.id && a.key === r.key))) {
        ownAllowances.push(...collectAllowances(mergedCommitMessages(githubRepository, commit).join("\n")))
      }
      process.stdout.write(`${GATE}: push commit ${commit.slice(0, 9)}, removals=${ownRemovals.length}, allowances=${ownAllowances.length}\n`)
      status = Math.max(status, report(ownRemovals, ownAllowances))
    }
  } else {
    status = report(removals, allowances)
  }
  if (status === 0) {
    const guarded = REGISTRIES.map((registry) => registry.id).join(", ")
    process.stdout.write(`${GATE}: ok (no undeclared removals from ${guarded})\n`)
  }
  return status
}

if (import.meta.url === `file://${process.argv[1]}`) {
  try {
    process.exit(main(process.argv.slice(2)))
  } catch (error) {
    process.stderr.write(`${(error as Error).message}\n`)
    process.exit(1)
  }
}

export { REGISTRIES, extractCiPathFilters, extractLintHarnJobs, extractPackageJsonJobs }
