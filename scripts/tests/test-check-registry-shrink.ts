#!/usr/bin/env node

// Behavioral coverage for the registry-shrink guard.
//
// Each case builds a throwaway git repo with a real history — a base branch that
// advances, a topic branch that forks — and runs the REAL checker against it, so
// the assertions are about the shipped exit code CI keys on rather than a
// re-implementation. The gate's whole subject is the relationship between two
// revisions, so a fixture without real commits could not exercise it at all.
//
// The first case is the one that matters: it reproduces the bc#5737 incident
// mechanically (`git reset --soft <newer-base>` with a stale index) and asserts
// the gate goes red on it. A guard verified only by "it passes on a clean tree"
// would be the very failure class this gate exists to close.

import { spawnSync } from "node:child_process"
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import process from "node:process"

const CHECKER = path.resolve(
  path.dirname(new URL(import.meta.url).pathname),
  "..",
  "check-registry-shrink.ts",
)

let failures = 0
let passes = 0

type Registries = {
  jobLabels: string[]
  packageJobs: Record<string, string[]>
  ciFilters: Record<string, string[]>
}

const BASELINE: Registries = {
  jobLabels: ["model-catalog", "protocol-bindings", "tool-name-references"],
  packageJobs: { test: ["test:script:alpha", "test:script:beta"], lint: ["lint:ts"] },
  ciFilters: { server: ["server/**", "render.yaml"], docs: ["docs/**"] },
}

function clone(registries: Registries): Registries {
  return JSON.parse(JSON.stringify(registries)) as Registries
}

function lintHarnSource(labels: string[]): string {
  const entries = labels.map((label) => `  { label: ${JSON.stringify(label)}, command: "true" },`)
  return [
    "type Job = { label: string; command: string }",
    "",
    "export const jobs: Job[] = [",
    ...entries,
    "]",
    "",
  ].join("\n")
}

function packageJsonSource(scripts: Record<string, string[]>): string {
  const built: Record<string, string> = {}
  for (const [name, jobs] of Object.entries(scripts)) {
    built[name] = jobs.map((job) => `--job ${job} "pnpm run ${job}"`).join(" ")
  }
  return `${JSON.stringify({ name: "fixture", scripts: built }, null, 2)}\n`
}

function ciPathFiltersSource(filters: Record<string, string[]>): string {
  const lines: string[] = []
  for (const [name, globs] of Object.entries(filters)) {
    lines.push(`${name}:`)
    for (const glob of globs) {
      lines.push(`  - '${glob}'`)
    }
  }
  lines.push("")
  return lines.join("\n")
}

function writeRegistries(dir: string, registries: Registries): void {
  mkdirSync(path.join(dir, "scripts"), { recursive: true })
  mkdirSync(path.join(dir, ".github"), { recursive: true })
  writeFileSync(path.join(dir, "scripts", "lint-harn.ts"), lintHarnSource(registries.jobLabels))
  writeFileSync(path.join(dir, "package.json"), packageJsonSource(registries.packageJobs))
  writeFileSync(path.join(dir, ".github", "ci-path-filters.yml"), ciPathFiltersSource(registries.ciFilters))
}

function run(dir: string, args: string[], env: NodeJS.ProcessEnv = process.env): { code: number; out: string } {
  const result = spawnSync(
    process.execPath,
    ["--experimental-strip-types", "--no-warnings", CHECKER, ...args],
    { encoding: "utf8", cwd: dir, env },
  )
  return { code: result.status ?? -1, out: `${result.stdout ?? ""}${result.stderr ?? ""}` }
}

function git(dir: string, args: string[]): string {
  const result = spawnSync("git", args, { cwd: dir, encoding: "utf8" })
  if ((result.status ?? -1) !== 0) {
    throw new Error(`git ${args.join(" ")} failed in ${dir}: ${result.stderr}`)
  }
  return result.stdout ?? ""
}

function initRepo(registries: Registries): string {
  const dir = mkdtempSync(path.join(tmpdir(), "registry-shrink-"))
  git(dir, ["init", "--quiet", "--initial-branch=main"])
  // Local-only identity: a throwaway repo, never a shared config.
  git(dir, ["config", "user.name", "Fixture"])
  git(dir, ["config", "user.email", "fixture@example.invalid"])
  git(dir, ["config", "commit.gpgsign", "false"])
  writeRegistries(dir, registries)
  git(dir, ["add", "-A"])
  git(dir, ["commit", "--quiet", "-m", "base"])
  return dir
}

function commitAll(dir: string, message: string): void {
  git(dir, ["add", "-A"])
  git(dir, ["commit", "--quiet", "-m", message])
}

function check(name: string, condition: boolean, detail: string): void {
  if (condition) {
    passes += 1
    return
  }
  failures += 1
  process.stderr.write(`FAIL ${name}\n${detail}\n\n`)
}

function expectRed(name: string, result: { code: number; out: string }, needles: string[]): void {
  check(name, result.code === 1, `  expected exit 1, got ${result.code}\n  output:\n${result.out}`)
  for (const needle of needles) {
    check(
      `${name} :: mentions ${JSON.stringify(needle)}`,
      result.out.includes(needle),
      `  output did not mention it:\n${result.out}`,
    )
  }
}

function expectGreen(name: string, result: { code: number; out: string }): void {
  check(name, result.code === 0, `  expected exit 0, got ${result.code}\n  output:\n${result.out}`)
}

const cleanup: string[] = []

// Squash drops the branch trailer. Recover only a complete history belonging
// to the exact merged PR, through the same gh adapter used by push CI.
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  const changed = clone(BASELINE)
  changed.ciFilters.server = ["server/**"]
  writeRegistries(dir, changed)
  const message = "Retire path\n\nAllow-registry-removal: ci-path-filters server render.yaml"
  commitAll(dir, message)
  const first = git(dir, ["rev-parse", "HEAD"]).trim()
  git(dir, ["commit", "--quiet", "--allow-empty", "-m", "followup"])
  const head = git(dir, ["rev-parse", "HEAD"]).trim()
  git(dir, ["checkout", "--quiet", "main"])
  const base = git(dir, ["rev-parse", "HEAD"]).trim()
  git(dir, ["merge", "--squash", "topic"])
  commitAll(dir, "Squashed PR (#1)")
  const merged = git(dir, ["rev-parse", "HEAD"]).trim()
  const args = ["--root", dir, "--base", base]
  expectRed("squash loses branch-only allowance", run(dir, args), ["server render.yaml"])

  const bin = path.join(dir, "bin")
  mkdirSync(bin)
  const shim = path.join(bin, "gh")
  writeFileSync(shim, `#!/usr/bin/env node
const fs = require('node:fs');
const responses = JSON.parse(fs.readFileSync(process.env.REGISTRY_API_FIXTURE, 'utf8'));
const key = process.argv.at(-1);
if (!(key in responses)) { process.stderr.write('unexpected endpoint '+key); process.exit(1); }
process.stdout.write(JSON.stringify(responses[key]));
`)
  chmodSync(shim, 0o755)
  const fixture = path.join(dir, "api.json")
  const env = { ...process.env, PATH: `${bin}${path.delimiter}${process.env.PATH}`, REGISTRY_API_FIXTURE: fixture }
  const prefix = "repos/fixture/repo/"
  const association = `${prefix}commits/${merged}/pulls?per_page=100`
  const detail = `${prefix}pulls/1`
  const history = `${prefix}pulls/1/commits?per_page=100`
  const responses = () => ({
    [association]: [[{ number: 1, merge_commit_sha: merged, merged_at: "2026-09-09" }]],
    [detail]: [{ merged: true, merge_commit_sha: merged, base: { repo: { full_name: "fixture/repo" } }, head: { sha: head }, commits: 2 }],
    [history]: [[{ sha: first, commit: { message } }], [{ sha: head, commit: { message: "followup" } }]],
  })
  const probe = (value: object) => {
    writeFileSync(fixture, JSON.stringify(value))
    return run(dir, [...args, "--github-repository", "fixture/repo"], env)
  }
  const restored = probe(responses())
  expectGreen("squash recovers exact PR paginated history", restored)
  check("squash recovery reached the API owner", restored.out.includes("PR #1, 2 commits"), restored.out)
  expectRed("missing PR does not waive removal", probe({ ...responses(), [association]: [[]] }), ["server render.yaml"])
  expectRed("neighbor PR cannot waive removal", probe({ ...responses(), [association]: [[{ number: 1, merged_at: "2026", merge_commit_sha: head }]] }), ["server render.yaml"])
  expectRed("partial PR history fails closed", probe({ ...responses(), [history]: [[{ sha: head, commit: { message } }]] }), ["incomplete PR commit history"])
  const wrongRepo = responses()
  wrongRepo[detail][0].base.repo.full_name = "someone/else"
  expectRed("foreign PR identity fails closed", probe(wrongRepo), ["identity mismatch"])
  const wrongHead = responses()
  wrongHead[detail][0].head.sha = first
  expectRed("wrong PR head fails closed", probe(wrongHead), ["incomplete PR commit history"])
  const undeclared = responses()
  undeclared[history][0][0].commit.message = "No allowance"
  expectRed("recovered history without trailer remains red", probe(undeclared), ["server render.yaml"])
  const stale = responses()
  stale[history][0][0].commit.message = "Allow-registry-removal: ci-path-filters docs docs/**"
  expectRed("recovered stale allowance remains red", probe(stale), ["stale allowance"])
  expectRed("malformed API output fails closed", probe({ ...responses(), [history]: [] }), ["complete API pages"])

  // A descendant retains the parent's original commits while main holds its
  // squash. The real checker must retire only authenticated, already landed
  // source allowances, and still refuse every new stale or malformed trailer.
  git(dir, ["checkout", "--quiet", "-b", "stacked", head])
  git(dir, ["merge", "--quiet", "--no-edit", "main"])
  const sourceAssociation = `${prefix}commits/${first}/pulls?per_page=100`
  const stackedResponses = () => ({ ...responses(),
    [sourceAssociation]: [[{ number: 1, merge_commit_sha: merged, merged_at: "2026-09-09" }]],
  })
  const stackedProbe = (value: object) => {
    writeFileSync(fixture, JSON.stringify(value))
    return run(dir, ["--root", dir, "--base", "main", "--merged-source-repository", "fixture/repo"], env)
  }
  expectRed("stacked squash reproduces stale original allowance without provenance",
    run(dir, ["--root", dir, "--base", "main"]), ["stale allowance"])
  const integrated = stackedProbe(stackedResponses())
  expectGreen("stacked squash retires authenticated parent source allowance", integrated)
  check("stacked squash actually retired the original source", integrated.out.includes(`retired integrated source allowance ${first.slice(0, 9)}`), integrated.out)
  expectRed("open parent association cannot retire allowance", stackedProbe({ ...stackedResponses(),
    [sourceAssociation]: [[{ number: 1, merge_commit_sha: merged, merged_at: null }]],
  }), ["stale allowance"])
  expectRed("merged source not on selected base cannot retire allowance", stackedProbe({ ...stackedResponses(),
    [sourceAssociation]: [[{ number: 1, merge_commit_sha: head, merged_at: "2026-09-09" }]],
  }), ["stale allowance"])
  expectRed("stacked foreign repository refuses provenance", stackedProbe({ ...stackedResponses(),
    [detail]: [{ ...responses()[detail][0], base: { repo: { full_name: "foreign/repo" } } }],
  }), ["identity mismatch"])
  expectRed("stacked partial source pages refuse provenance", stackedProbe({ ...stackedResponses(),
    [history]: [[{ sha: head, commit: { message: "followup" } }]],
  }), ["incomplete PR commit history"])
  expectRed("unrelated source history cannot retire allowance", stackedProbe({ ...stackedResponses(),
    [history]: [[{ sha: "f".repeat(40), commit: { message } }, { sha: head, commit: { message: "followup" } }]],
  }), ["stale allowance"])
  expectRed("missing source association pages refuse provenance", stackedProbe({ ...stackedResponses(),
    [sourceAssociation]: [],
  }), ["complete API pages"])
  git(dir, ["commit", "--quiet", "--allow-empty", "-m", "New stale allowance\n\nAllow-registry-removal: ci-path-filters docs docs/**"])
  const staleSource = git(dir, ["rev-parse", "HEAD"]).trim()
  expectRed("fresh stale allowance remains refused after parent integration", stackedProbe({ ...stackedResponses(),
    [`${prefix}commits/${staleSource}/pulls?per_page=100`]: [[]],
  }), ["stale allowance", "docs docs/**"])
  git(dir, ["commit", "--quiet", "--allow-empty", "-m", "Malformed allowance\n\nAllow-registry-removal: ci-path-filters"])
  expectRed("fresh malformed allowance remains refused after parent integration", stackedProbe(stackedResponses()), ["malformed trailer"])
  git(dir, ["checkout", "--quiet", "main"])

  // Even the same key must not borrow an earlier PR's allowance after a later
  // restoration. Pushes can contain several independent merges/direct commits.
  writeRegistries(dir, BASELINE)
  commitAll(dir, "Restore path")
  writeRegistries(dir, changed)
  commitAll(dir, "Undeclared second removal")
  const direct = git(dir, ["rev-parse", "HEAD"]).trim()
  expectRed("later direct removal cannot borrow earlier allowance", probe({
    ...responses(), [`${prefix}commits/${direct}/pulls?per_page=100`]: [[]],
  }), ["server render.yaml"])
}

// Sharing a filter preserves its resolved entries; removing a shared glob must
// still report the loss for every consumer of the anchor.
{
  const baseline = clone(BASELINE)
  baseline.ciFilters["server-copy"] = [...baseline.ciFilters.server]
  const dir = initRepo(baseline)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  const shared = ciPathFiltersSource(baseline.ciFilters)
    .replace("server:\n", "server: &server-paths\n")
    .replace("server-copy:\n  - 'server/**'\n  - 'render.yaml'", "server-copy: *server-paths")
  const registry = path.join(dir, ".github", "ci-path-filters.yml")
  writeFileSync(registry, shared)
  commitAll(dir, "share identical filters")
  expectGreen("shared YAML filters retain every entry", run(dir, ["--base", "main", "--root", dir]))
  writeFileSync(registry, shared.replace("  - 'render.yaml'\n", ""))
  commitAll(dir, "remove shared path")
  expectRed("shared YAML filter removal names both consumers", run(dir, ["--base", "main", "--root", dir]), [
    "ci-path-filters: server render.yaml",
    "ci-path-filters: server-copy render.yaml",
  ])
}

// ---------------------------------------------------------------------------
// 1. The bc#5737 incident, reproduced mechanically.
//
// `git reset --soft <newer-base>` moves HEAD but KEEPS the index, so the commit
// that follows records the branch's ORIGINAL tree against the NEWER parent —
// silently discarding whatever landed in between. Every gate that judges one
// tree passes on the result, because a clean revert is a valid tree.
// ---------------------------------------------------------------------------
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)

  // The topic branch forks and does its own honest work.
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  const topicState = clone(BASELINE)
  topicState.packageJobs.test.push("test:script:topic-addition")
  writeRegistries(dir, topicState)
  commitAll(dir, "topic: add a suite")

  // Meanwhile main advances with a check of its own.
  git(dir, ["checkout", "--quiet", "main"])
  const mainState = clone(BASELINE)
  mainState.jobLabels.push("intervening-check")
  mainState.ciFilters.server.push("scripts/verify-server-image.ts")
  writeRegistries(dir, mainState)
  commitAll(dir, "main: add intervening-check")
  const interveningSha = git(dir, ["rev-parse", "--short", "HEAD"]).trim()

  // The incident: squash the topic branch onto the newer base with a stale index.
  git(dir, ["checkout", "--quiet", "topic"])
  git(dir, ["reset", "--soft", "main"])
  commitAll(dir, "topic: squashed onto main")

  const result = run(dir, ["--base", "main", "--head", "topic", "--root", dir])
  expectRed("incident: reset --soft with a stale index is caught", result, [
    "lint-harn-jobs: intervening-check",
    "ci-path-filters: server scripts/verify-server-image.ts",
    // Attribution names the commit that introduced the entry even though the
    // soft reset erased the fork point that would prove it was "intervening".
    `introduced on the target in ${interveningSha}`,
    "stale index",
  ])
  check(
    "incident :: the branch's own addition is not reported as a removal",
    !result.out.includes("test:script:topic-addition"),
    `  output:\n${result.out}`,
  )
  check(
    "incident :: resolver cross-check reports that it was skipped, never silently",
    result.out.includes("resolver cross-check skipped"),
    `  output:\n${result.out}`,
  )
}

// ---------------------------------------------------------------------------
// 1b. THE FALSE-POSITIVE GUARD, and the reason the gate is worth having at all.
//
// A branch that is merely BEHIND the target must stay green. Entries the target
// gained after the fork are trivially "missing" from the branch, but they are
// not lost at merge — a three-way merge (and a squash, which replays
// mergeBase..head onto the target) keeps an addition the branch never touched.
//
// This case is not decoration. The first implementation of this gate used the
// naive `keys(base) \ keys(head)` predicate and went red against real
// `origin/main` on its own branch for exactly this reason. With ~40 concurrent
// lanes that gate would be red almost always, and a gate that cries wolf gets
// switched off.
// ---------------------------------------------------------------------------
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])

  git(dir, ["checkout", "--quiet", "main"])
  const mainState = clone(BASELINE)
  mainState.jobLabels.push("intervening-check")
  mainState.ciFilters.server.push("scripts/verify-server-image.ts")
  writeRegistries(dir, mainState)
  commitAll(dir, "main: add intervening-check")

  // The branch does honest work on its own, never touching what main added.
  git(dir, ["checkout", "--quiet", "topic"])
  const staleState = clone(BASELINE)
  staleState.packageJobs.test.push("test:script:topic-addition")
  writeRegistries(dir, staleState)
  commitAll(dir, "topic: work from the older base")

  const result = run(dir, ["--base", "main", "--head", "topic", "--root", dir])
  expectGreen("a branch merely behind the target does NOT fire", result)
  check(
    "behind-the-target :: says nothing about the entries main added after the fork",
    !result.out.includes("intervening-check"),
    `  output:\n${result.out}`,
  )
}

// ---------------------------------------------------------------------------
// 1c. The conflict-resolution shape: the branch merges the target in, then a
//     resolution drops an entry. The merge base advances to the target tip, so
//     the entry is present at the fork and the loss is real.
// ---------------------------------------------------------------------------
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  const topicState = clone(BASELINE)
  topicState.packageJobs.test.push("test:script:topic-addition")
  writeRegistries(dir, topicState)
  commitAll(dir, "topic: add a suite")

  git(dir, ["checkout", "--quiet", "main"])
  const mainState = clone(BASELINE)
  mainState.jobLabels.push("intervening-check")
  writeRegistries(dir, mainState)
  commitAll(dir, "main: add intervening-check")
  const interveningSha = git(dir, ["rev-parse", "--short", "HEAD"]).trim()

  // Merge main in, then "resolve" by taking the branch's own side wholesale.
  git(dir, ["checkout", "--quiet", "topic"])
  git(dir, ["merge", "--quiet", "--no-commit", "--no-ff", "main"])
  const resolved = clone(BASELINE)
  resolved.packageJobs.test.push("test:script:topic-addition")
  writeRegistries(dir, resolved)
  commitAll(dir, "topic: resolve conflicts")

  const result = run(dir, ["--base", "main", "--head", "topic", "--root", dir])
  expectRed("taking 'our' side wholesale in a conflict resolution is caught", result, [
    "lint-harn-jobs: intervening-check",
    `introduced on the target in ${interveningSha}`,
    "stale index",
  ])
}

// ---------------------------------------------------------------------------
// 2. An ordinary branch that only ADDS entries passes.
// ---------------------------------------------------------------------------
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  const state = clone(BASELINE)
  state.jobLabels.push("new-check")
  state.packageJobs.test.push("test:script:new")
  state.ciFilters.docs.push("README.md")
  writeRegistries(dir, state)
  commitAll(dir, "topic: add checks")
  expectGreen("clean branch that only adds entries passes", run(dir, ["--base", "main", "--head", "topic", "--root", dir]))
}

// ---------------------------------------------------------------------------
// 3. A deliberate removal fails without a trailer, and passes with one.
//    Proved per registry, so no extractor can quietly stop contributing.
// ---------------------------------------------------------------------------
// Moving an aggregate behind the actual admission entry preserves its jobs.
// An orphaned internal list, missing body, cycle, or actual dropped job does not.
for (const scenario of ["wrapped", "dropped-job", "unreachable", "missing", "cycle"]) {
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  const pkg = JSON.parse(packageJsonSource(BASELINE.packageJobs))
  const publicEntry = JSON.parse(readFileSync(path.resolve(CHECKER, "../../package.json"), "utf8")).scripts.test
  pkg.scripts["test:internal"] = pkg.scripts.test
  pkg.scripts.test = publicEntry
  if (scenario === "dropped-job") {
    pkg.scripts["test:internal"] = '--job test:script:alpha "pnpm run test:script:alpha"'
  } else if (scenario === "unreachable") {
    pkg.scripts.test = `echo ${publicEntry}`
  } else if (scenario === "missing") {
    delete pkg.scripts["test:internal"]
  } else if (scenario === "cycle") {
    pkg.scripts["test:internal"] = publicEntry
  }
  writeFileSync(path.join(dir, "package.json"), JSON.stringify(pkg))
  commitAll(dir, `topic: ${scenario} aggregate`)
  const result = run(dir, ["--base", "main", "--head", "topic", "--root", dir])
  if (scenario === "wrapped") {
    expectGreen("admission wrapper preserves reachable aggregate jobs", result)
  } else {
    expectRed(`admission wrapper refuses ${scenario}`, result, [
      scenario === "missing" || scenario === "cycle"
        ? "cannot measure package script delegation"
        : "package-json-jobs: test test:script:beta",
    ])
  }
}

for (const scenario of [
  {
    name: "lint-harn-jobs",
    mutate: (state: Registries) => {
      state.jobLabels = state.jobLabels.filter((label) => label !== "tool-name-references")
    },
    key: "lint-harn-jobs tool-name-references",
    needle: "lint-harn-jobs: tool-name-references",
  },
  {
    name: "package-json-jobs",
    mutate: (state: Registries) => {
      state.packageJobs.test = state.packageJobs.test.filter((job) => job !== "test:script:beta")
    },
    key: "package-json-jobs test test:script:beta",
    needle: "package-json-jobs: test test:script:beta",
  },
  {
    name: "ci-path-filters",
    mutate: (state: Registries) => {
      state.ciFilters.server = state.ciFilters.server.filter((glob) => glob !== "render.yaml")
    },
    key: "ci-path-filters server render.yaml",
    needle: "ci-path-filters: server render.yaml",
  },
]) {
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  const state = clone(BASELINE)
  scenario.mutate(state)
  writeRegistries(dir, state)
  commitAll(dir, `topic: drop one ${scenario.name} entry`)

  expectRed(
    `${scenario.name}: an unmarked removal fails`,
    run(dir, ["--base", "main", "--head", "topic", "--root", dir]),
    [scenario.needle, "Allow-registry-removal"],
  )

  // Say so, and it is allowed.
  git(dir, ["commit", "--quiet", "--allow-empty", "-m", `chore: retire it\n\nAllow-registry-removal: ${scenario.key}`])
  expectGreen(
    `${scenario.name}: the same removal passes once declared in a trailer`,
    run(dir, ["--base", "main", "--head", "topic", "--root", dir]),
  )
}

// ---------------------------------------------------------------------------
// 4. An allowance that outlives its removal is an error, so a waiver cannot be
//    copy-pasted forward into a standing bypass.
// ---------------------------------------------------------------------------
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  git(dir, [
    "commit",
    "--quiet",
    "--allow-empty",
    "-m",
    "chore: nothing\n\nAllow-registry-removal: lint-harn-jobs model-catalog",
  ])
  expectRed("a stale allowance fails even though nothing was removed", run(dir, ["--base", "main", "--head", "topic", "--root", dir]), [
    "stale allowance",
    "lint-harn-jobs model-catalog",
  ])
}

// ---------------------------------------------------------------------------
// 5. A malformed trailer is an error rather than a silently ignored line.
// ---------------------------------------------------------------------------
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  git(dir, ["commit", "--quiet", "--allow-empty", "-m", "chore: typo\n\nAllow-registry-removal: lint-harn-jobs"])
  const result = run(dir, ["--base", "main", "--head", "topic", "--root", dir])
  expectRed("a malformed trailer fails loudly", result, ["malformed trailer"])
}

// ---------------------------------------------------------------------------
// 6. Vacuity: a registry that extracts to nothing must fail, not pass.
//    An extractor that quietly reads zero entries reports "nothing removed" on
//    a tree that removed everything.
// ---------------------------------------------------------------------------
{
  const empty = clone(BASELINE)
  empty.jobLabels = []
  const dir = initRepo(empty)
  cleanup.push(dir)
  git(dir, ["checkout", "--quiet", "-b", "topic"])
  git(dir, ["commit", "--quiet", "--allow-empty", "-m", "topic: no-op"])
  expectRed("an empty registry at the merge target fails as measuring nothing", run(dir, ["--base", "main", "--head", "topic", "--root", dir]), [
    "measured nothing",
  ])
}

// ---------------------------------------------------------------------------
// 7. An unresolvable base fails instead of skipping. A skip here would be
//    indistinguishable from a pass, which is the class the gate belongs to.
// ---------------------------------------------------------------------------
{
  const dir = initRepo(BASELINE)
  cleanup.push(dir)
  expectRed("an unresolvable base fails rather than skipping", run(dir, ["--base", "no-such-ref", "--root", dir]), [
    "cannot resolve",
  ])
}

// ---------------------------------------------------------------------------
// 8. The resolver cross-check catches an extractor that has drifted from the
//    real scripts/lint-harn.ts. Exercised directly, because the shipped path
//    runs it only against this repo.
// ---------------------------------------------------------------------------
{
  const mod = await import("../check-registry-shrink.ts")
  for (const [name, source] of Object.entries({
    "non-list bucket": "server: {}",
    "empty registry": ciPathFiltersSource({}),
    "unresolved alias": ciPathFiltersSource({ server: ["server/**"] }).replace("server:", "server: *missing"),
    "non-string glob": ciPathFiltersSource({ server: ["server/**"] }).replace("'server/**'", "42"),
  })) {
    let rejected = false
    try {
      mod.extractCiPathFilters(source)
    } catch {
      rejected = true
    }
    check(`path filters fail closed: ${name}`, rejected, "unmeasured filter input was accepted")
  }
  let threw = ""
  try {
    mod.assertExtractorMatchesResolver(lintHarnSource(["not-a-real-job"]))
  } catch (error) {
    threw = (error as Error).message
  }
  check(
    "resolver cross-check fails when the parse disagrees with the imported jobs",
    threw.includes("drifted from the real registry"),
    `  expected a drift error, got: ${threw || "(no error)"}`,
  )

  // And the shipped extractors read the REAL files, not just fixtures.
  const { readFileSync } = await import("node:fs")
  const repoRoot = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..", "..")
  const realJobs = mod.extractLintHarnJobs(readFileSync(path.join(repoRoot, "scripts/lint-harn.ts"), "utf8"))
  const realPackage = mod.extractPackageJsonJobs(readFileSync(path.join(repoRoot, "package.json"), "utf8"))
  const realFilters = mod.extractCiPathFilters(
    readFileSync(path.join(repoRoot, ".github/ci-path-filters.yml"), "utf8"),
  )
  check("real scripts/lint-harn.ts yields jobs", realJobs.length > 10, `  got ${realJobs.length}`)
  check("real package.json yields --job entries", realPackage.length > 100, `  got ${realPackage.length}`)
  check("real ci.yml yields path-filter globs", realFilters.length > 100, `  got ${realFilters.length}`)
  check(
    "real ci.yml filters include the site/shared-localization pair the site check depends on",
    realFilters.includes("site shared/localization.ts"),
    `  parsed ${realFilters.length} globs without it`,
  )
}

for (const dir of cleanup) {
  rmSync(dir, { recursive: true, force: true })
}

if (failures > 0) {
  process.stderr.write(`test-check-registry-shrink: ${failures} failed, ${passes} passed\n`)
  process.exit(1)
}
process.stdout.write(`test-check-registry-shrink: ${passes} passed\n`)
