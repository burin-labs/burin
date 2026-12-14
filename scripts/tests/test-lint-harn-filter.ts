#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import assert from "node:assert/strict"
import "./cpu-capacity-cases.ts"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { runIndexProjections } from "../lib/index-projections.ts"

import {
  buildParallelCheckArgs,
  changedPathsSince,
  commitHookJobs,
  filterLintHarnJobs,
  jobs,
  parseLintHarnArgs,
  selectChangedJobs,
  selectLintHarnScope,
  type Job,
} from "../lint-harn.ts"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const lintHarnScript = path.join(repoRoot, "scripts", "lint-harn.ts")

const language = selectLintHarnScope(jobs, "language")
const projections = selectLintHarnScope(jobs, "projections")
const policies = selectLintHarnScope(jobs, "policies")
const harnSources = selectLintHarnScope(jobs, "harn-source")
assert.deepEqual(harnSources.map(job => job.label), ["protocol-bindings", "secret-catalog-swift", "crystallization-bundle-swift", "run-tape-format", "harn-agents-sdk-drift"])
for (const job of harnSources) {
  assert.equal(job.command, job.harnSource)
  assert.ok(job.command.endsWith(" --prefetch"), `${job.label} must prime through its generator`)
  assert.notEqual(job.command, jobs.find(source => source.label === job.label)?.command)
}
assert.ok(language.length > 0 && projections.length > 0 && policies.length > 0)
assert.equal(language.length + projections.length + policies.length, jobs.length)
assert.ok(language.every((job) => !policies.includes(job) && !projections.includes(job)))
assert.ok(projections.every((job) => !policies.includes(job) && job.projection === true))
assert.ok(language.some((job) => job.label === "harn-format"))
assert.ok(projections.some((job) => job.label === "bundle-projection"))
assert.ok(policies.some((job) => job.label === "ci-test-script-coverage"))
const bootstrapPolicies = selectLintHarnScope(jobs, "policies-bootstrap")
const installedPolicies = selectLintHarnScope(jobs, "policies-installed")
assert.deepEqual(
  [...bootstrapPolicies, ...installedPolicies].map(job => job.label).sort(),
  policies.map(job => job.label).sort(),
  "bootstrap and installed policies must cover the complete local policy scope exactly once",
)
for (const label of ["ci-test-script-coverage", "ci-job-observation", "pr-metadata-input"]) {
  assert.ok(installedPolicies.some(job => job.label === label), `${label} requires installed dependencies`)
  assert.ok(!bootstrapPolicies.some(job => job.label === label), `${label} must not run before install`)
}
assert.throws(() => selectLintHarnScope([], "language"), /empty language job registry/)
assert.throws(() => selectLintHarnScope(language, "policies"), /empty policies job registry/)
assert.throws(() => selectLintHarnScope(language, "projections"), /empty projections job registry/)
assert.throws(() => parseLintHarnArgs(["--scope", "unknown"]), /--scope requires/)
assert.deepEqual(parseLintHarnArgs(["--scope", "projections", "--staged"]), {
  filters: [], list: false, scope: "projections", staged: true,
})
assert.throws(() => parseLintHarnArgs(["--staged"]), /requires --scope projections/)
// A repair verifier must finish inside the agent's turn: a change selects the
// commit hook's projections, Harn sources add the language scope, and the
// repository policies (minutes each) stay with CI.
assert.deepEqual(parseLintHarnArgs(["--changed-since", "origin/main"]), {
  filters: [], list: false, changedSince: "origin/main",
})
assert.throws(() => parseLintHarnArgs(["--changed-since"]), /requires a git revision/)
assert.throws(() => parseLintHarnArgs(["--changed-since", "main", "--scope", "language"]), /selects its own checks/)
assert.deepEqual(selectChangedJobs(jobs, []), [])
const hookProjections = commitHookJobs(projections).kept
assert.deepEqual(selectChangedJobs(jobs, ["docs/readme.md"]), hookProjections)
const harnChange = selectChangedJobs(jobs, ["docs/readme.md", "scripts/lib/ship/kernel.harn"])
assert.deepEqual(harnChange, [...language, ...hookProjections])
assert.ok(harnChange.every(job => !policies.includes(job)), "policies stay with CI")
assert.ok(!harnChange.some(job => job.notInCommitHook !== undefined), "slow projections stay with CI")
assert.deepEqual(selectChangedJobs(jobs, ["prompts/x.harn.prompt"]), [...language, ...hookProjections])
// The repair agent's edits stay uncommitted until it finishes, so the read must
// see the working tree, and an unresolvable base must fail rather than read as no change.
const changedFixture = fs.mkdtempSync(path.join(os.tmpdir(), "burin-lint-harn-changed-"))
try {
  const git = (...args: string[]) => {
    const result = spawnSync("git", args, {
      cwd: changedFixture, encoding: "utf8",
      env: { ...process.env, GIT_CONFIG_GLOBAL: os.devNull, GIT_CONFIG_NOSYSTEM: "1" },
    })
    assert.equal(result.status, 0, result.stderr)
  }
  git("init", "--quiet", "--initial-branch", "main")
  fs.writeFileSync(path.join(changedFixture, "kernel.harn"), "fn a() { return 1 }\n")
  git("add", ".")
  git("-c", "user.name=f", "-c", "user.email=f@example.invalid", "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "base")
  assert.deepEqual(changedPathsSince("main", changedFixture), [])
  fs.writeFileSync(path.join(changedFixture, "kernel.harn"), "fn a() { return 2 }\n")
  assert.deepEqual(changedPathsSince("main", changedFixture), ["kernel.harn"])
  assert.deepEqual(
    selectChangedJobs(jobs, changedPathsSince("main", changedFixture)),
    [...language, ...hookProjections],
  )
  fs.writeFileSync(path.join(changedFixture, "new.md"), "x\n")
  assert.deepEqual(changedPathsSince("main", changedFixture).sort(), ["kernel.harn", "new.md"])
  assert.throws(() => changedPathsSince("origin/main", changedFixture), /merge-base/)
} finally {
  fs.rmSync(changedFixture, { recursive: true, force: true })
}
assert.throws(() => parseLintHarnArgs(["--scope", "language", "--staged"]), /requires --scope projections/)
// The hook's skip message names generated-projections, which runs only this scope.
assert.deepEqual(
  jobs.filter(job => job.notInCommitHook !== undefined && job.projection !== true).map(job => job.label),
  [],
  "a row the commit hook leaves to CI must be a projection row",
)

// The two main-only CI jobs each run one half of the language scope, so the
// halves must cover it exactly. A label in neither half is a check that stops
// running while both jobs stay green — the failure this partition exists to
// make impossible.
const languageHeavy = selectLintHarnScope(jobs, "language-heavy")
const languageLight = selectLintHarnScope(jobs, "language-light")
assert.ok(languageHeavy.length > 0 && languageLight.length > 0)
assert.equal(languageHeavy.length + languageLight.length, language.length)
assert.deepEqual(
  [...languageHeavy, ...languageLight].map((job) => job.label).sort(),
  language.map((job) => job.label).sort(),
  "language-heavy and language-light must partition the language scope",
)
assert.ok(
  languageHeavy.some((job) => job.label === "check:scripts"),
  "check:scripts is the measured long pole and must own the heavy half",
)
assert.ok(
  languageLight.every((job) => job.label !== "check:scripts"),
  "the light half must not repeat the heavy half's work",
)

// Negative control: a registry whose language jobs are neither heavy nor light
// cannot exist, but one whose partition is broken must be refused rather than
// silently dropping a check. Both selectors read the same `heavy` flag, so the
// falsifier is a job the flag cannot classify.
assert.throws(
  () => selectLintHarnScope([{ label: "only-policy", command: "true" }], "language-heavy"),
  /empty language-heavy job registry/,
)

// The registry is ordered longest-measured-first so the bounded pool does not
// leave a long check as a pure tail. `check:scripts` heads the heavy half and
// `check:pipeline-tests` the light one.
assert.equal(
  languageLight[0]?.label,
  "check:pipeline-tests",
  "the light half must schedule its longest measured check first",
)

const fixtureJobs: Job[] = [
  { label: "python-boundary", command: "check-python-boundary" },
  { label: "lint:scripts", command: "harn lint scripts" },
  { label: "lint:pipelines", command: "harn lint pipelines" },
  { label: "check:scripts", command: "harn check scripts" },
]
assert.deepEqual(
  buildParallelCheckArgs(fixtureJobs, 2, "/private/same-invocation.json").slice(-2),
  ["--summary-json", "/private/same-invocation.json"],
)
const registeredRatchets = jobs.filter(job => job.ratchetSource)
assert.equal(registeredRatchets.length, 4)
for (const job of registeredRatchets) {
  assert.equal(job.command, `./scripts/harnw run ${job.ratchetSource}`)
  assert.deepEqual(buildParallelCheckArgs([job], 1).slice(-2), ["--ratchet-source", job.ratchetSource])
}

assert.deepEqual(parseLintHarnArgs([]), { filters: [], list: false })
assert.deepEqual(parseLintHarnArgs(["--filter", "python-boundary"]), {
  filters: ["python-boundary"],
  list: false,
})
assert.deepEqual(parseLintHarnArgs(["--filter=lint:", "--filter", "check:", "--list"]), {
  filters: ["lint:", "check:"],
  list: true,
})
assert.deepEqual(parseLintHarnArgs(["--", "--filter", "python-boundary"]), {
  filters: ["python-boundary"],
  list: false,
})
assert.throws(
  () => parseLintHarnArgs(["--filter"]),
  /--filter requires a non-empty job-label substring/,
)
assert.throws(
  () => parseLintHarnArgs(["--filter="]),
  /--filter requires a non-empty job-label substring/,
)
assert.throws(() => parseLintHarnArgs(["--max-concurrency", "1"]), /unknown lint:harn argument/)

assert.deepEqual(
  filterLintHarnJobs(fixtureJobs, []).map((job) => job.label),
  fixtureJobs.map((job) => job.label),
)
assert.deepEqual(
  filterLintHarnJobs(fixtureJobs, ["python-boundary"]).map((job) => job.label),
  ["python-boundary"],
)
assert.deepEqual(
  filterLintHarnJobs(fixtureJobs, ["lint:"]).map((job) => job.label),
  ["lint:scripts", "lint:pipelines"],
)
assert.deepEqual(
  filterLintHarnJobs(fixtureJobs, ["scripts"]).map((job) => job.label),
  ["lint:scripts", "check:scripts"],
)
assert.throws(
  () => filterLintHarnJobs(fixtureJobs, ["does-not-exist"]),
  /no lint:harn jobs matched filter\(s\): does-not-exist/,
)

const runnerArgs = buildParallelCheckArgs([fixtureJobs[0]], 3)
assert.deepEqual(runnerArgs.slice(0, 5), [
  "--experimental-strip-types",
  "--no-warnings",
  path.join(repoRoot, "scripts", "run-parallel-checks.ts"),
  "--max-concurrency",
  "3",
])
assert.deepEqual(runnerArgs.slice(-3), ["--job", "python-boundary", "check-python-boundary"])

assert.equal(
  filterLintHarnJobs(jobs, ["python-boundary"]).length,
  1,
  "the real python-boundary filter must select exactly one Harn lint check",
)
assert.equal(
  filterLintHarnJobs(jobs, ["check:pipeline-tests"]).length,
  1,
  "pipeline-tests must stay on the harn check gate (workspace does not cover it)",
)
assert.deepEqual(
  filterLintHarnJobs(jobs, ["fixture-verdict-authority"]),
  [
    {
      label: "fixture-verdict-authority",
      command: "npm run test:script:fixture-verdict-authority",
    },
  ],
  "lint:harn must run the fixture-verdict checker's falsifiers and repository scan together",
)

const listSmoke = spawnSync(
  process.execPath,
  [
    "--experimental-strip-types",
    "--no-warnings",
    lintHarnScript,
    "--filter",
    "python-boundary",
    "--list",
  ],
  { cwd: repoRoot, encoding: "utf8" },
)
if (listSmoke.error) {
  throw listSmoke.error
}
assert.equal(listSmoke.status, 0)
assert.equal(listSmoke.stdout.trim(), "python-boundary")
assert.equal(listSmoke.stderr, "")

const noMatchSmoke = spawnSync(
  process.execPath,
  ["--experimental-strip-types", "--no-warnings", lintHarnScript, "--filter", "__missing__", "--list"],
  { cwd: repoRoot, encoding: "utf8" },
)
if (noMatchSmoke.error) {
  throw noMatchSmoke.error
}
assert.equal(noMatchSmoke.status, 2)
assert.match(noMatchSmoke.stderr, /no lint:harn jobs matched filter\(s\): __missing__/)
assert.match(noMatchSmoke.stderr, /python-boundary/)

// The actual index adapter must not let current unstaged output excuse a stale
// committed projection, or force unrelated partial commits to include it.
const indexFixture = fs.mkdtempSync(path.join(os.tmpdir(), "burin-index-projection-test-"))
const oldLog = process.env.BURIN_INDEX_PROJECTION_TEST_LOG
const oldMutationRoot = process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT
try {
  const root = path.join(indexFixture, "repo")
  const log = path.join(indexFixture, "reached.log")
  fs.mkdirSync(path.join(root, "scripts", "lib"), { recursive: true })
  fs.mkdirSync(path.join(root, "node_modules"))
  const git = (...args: string[]) => {
    const result = spawnSync("git", args, {
      cwd: root, encoding: "utf8",
      env: { ...process.env, GIT_CONFIG_GLOBAL: os.devNull, GIT_CONFIG_NOSYSTEM: "1" },
    })
    assert.equal(result.status, 0, result.stderr)
    return result.stdout
  }
  git("init", "--quiet")
  git("config", "user.name", "Index projection fixture")
  git("config", "user.email", "index-projection@example.invalid")
  const emptyHooks = path.join(indexFixture, "hooks")
  fs.mkdirSync(emptyHooks)
  git("config", "core.hooksPath", emptyHooks)
  fs.copyFileSync(path.join(repoRoot, "scripts/lib/harn-packages.sh"), path.join(root, "scripts/lib/harn-packages.sh"))
  fs.writeFileSync(path.join(root, "scripts/lint-harn.ts"), `
import fs from "node:fs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
if (process.argv.at(-1) === "--list") {
  if (!process.env.BURIN_INDEX_PROJECTION_EMPTY_CENSUS) console.log("fixture-projection");
  process.exit(0);
}
assert.deepEqual(process.argv.slice(2), ["--scope", "projections"]);
const source = fs.readFileSync("source.txt", "utf8");
const output = fs.existsSync("output.txt") ? fs.readFileSync("output.txt", "utf8") : "MISSING";
if (process.env.BURIN_INDEX_PROJECTION_CACHE_TEST) {
  const cached = ".harn-tmp/harn-source-cache/ref/source.txt";
  assert.equal(fs.readFileSync(cached, "utf8"), "prepared");
  fs.writeFileSync(cached, "snapshot-only");
}
fs.appendFileSync(process.env.BURIN_INDEX_PROJECTION_TEST_LOG, source + "|" + output + "\\n");
if (process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT) {
  const root = process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT;
  fs.writeFileSync(root + "/README.md", "another writer");
  execFileSync("git", ["add", "README.md"], {cwd: root});
}
process.exit(source === output ? 0 : 9);
`)
  for (const name of ["source.txt", "output.txt", "README.md"]) fs.writeFileSync(path.join(root, name), "old")
  git("add", ".")
  git("-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "fixture")
  process.env.BURIN_INDEX_PROJECTION_TEST_LOG = log
  const state = () => ({
    index: fs.readFileSync(path.join(root, ".git/index")),
    files: ["source.txt", "output.txt", "README.md"].map(name => fs.readFileSync(path.join(root, name))),
  })
  const check = (expected: number, reached: string) => {
    const before = state()
    assert.equal(runIndexProjections(root, ["--scope", "projections"]), expected)
    assert.deepEqual(state(), before, "the check must preserve exact index and worktree bytes")
    assert.equal(fs.readFileSync(log, "utf8").trim().split("\n").at(-1), reached)
  }
  fs.writeFileSync(path.join(root, "source.txt"), "new")
  git("add", "source.txt")
  fs.writeFileSync(path.join(root, "output.txt"), "new")
  const cache = path.join(root, ".harn-tmp/harn-source-cache/ref/source.txt")
  fs.mkdirSync(path.dirname(cache), { recursive: true })
  fs.writeFileSync(cache, "prepared")
  fs.writeFileSync(path.join(root, ".git/info/exclude"), ".harn-tmp/\n")
  const worktreeOnly = spawnSync(process.execPath, [
    "--experimental-strip-types", "--no-warnings", "scripts/lint-harn.ts", "--scope", "projections",
  ], { cwd: root, env: process.env })
  assert.equal(worktreeOnly.status, 0, "the old worktree-only path masks the stale indexed output")
  process.env.BURIN_INDEX_PROJECTION_CACHE_TEST = "1"
  check(9, "new|old")
  delete process.env.BURIN_INDEX_PROJECTION_CACHE_TEST
  assert.equal(fs.readFileSync(cache, "utf8"), "prepared", "the isolated snapshot must not mutate the source cache")
  git("add", "output.txt")
  check(0, "new|new")
  // A clean worktree skips the copy; a stale staged output must still fail.
  fs.writeFileSync(path.join(root, "output.txt"), "stale")
  git("add", "output.txt")
  check(9, "new|stale")
  fs.writeFileSync(path.join(root, "output.txt"), "new")
  git("add", "output.txt")
  process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT = root
  assert.throws(() => runIndexProjections(root, ["--scope", "projections"]), /index changed during projection checks/)
  delete process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT
  git("checkout", "HEAD", "--", "README.md")

  // Both changed projection files are unstaged; only the unrelated file is in
  // this commit, so the frozen old source/output pair must remain accepted.
  git("reset", "--quiet", "HEAD")
  fs.writeFileSync(path.join(root, "README.md"), "unrelated")
  git("add", "README.md")
  check(0, "old|old")

  // A generated file visible only outside Git's index must not conceal absence.
  git("reset", "--quiet", "HEAD")
  git("rm", "--cached", "output.txt")
  git("add", "source.txt")
  check(9, "new|MISSING")
  assert.equal(fs.readFileSync(log, "utf8").trim().split("\n").length, 7)

  fs.renameSync(path.join(root, "node_modules"), path.join(root, "prepared-modules"))
  const beforeMissing = state()
  assert.throws(() => runIndexProjections(root, ["--scope", "projections"]), /require installed dependencies/)
  assert.deepEqual(state(), beforeMissing)
  fs.renameSync(path.join(root, "prepared-modules"), path.join(root, "node_modules"))

  const beforeEmpty = state()
  process.env.BURIN_INDEX_PROJECTION_EMPTY_CENSUS = "1"
  try {
    assert.throws(() => runIndexProjections(root, ["--scope", "projections"]), /registry reported no checks/)
    assert.deepEqual(state(), beforeEmpty)
  } finally {
    delete process.env.BURIN_INDEX_PROJECTION_EMPTY_CENSUS
  }

  git("reset", "--quiet", "HEAD")
  process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT = root
  assert.throws(() => runIndexProjections(root, ["--scope", "projections"]), /index changed during projection checks/)
  assert.equal(fs.readFileSync(path.join(root, "README.md"), "utf8"), "another writer")
  assert.equal(git("show", ":README.md"), "another writer", "the guard must preserve another writer's staged content")
} finally {
  if (oldLog === undefined) delete process.env.BURIN_INDEX_PROJECTION_TEST_LOG
  else process.env.BURIN_INDEX_PROJECTION_TEST_LOG = oldLog
  if (oldMutationRoot === undefined) delete process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT
  else process.env.BURIN_INDEX_PROJECTION_MUTATION_ROOT = oldMutationRoot
  fs.rmSync(indexFixture, { recursive: true, force: true })
}

console.log("test-lint-harn-filter: all assertions passed")
