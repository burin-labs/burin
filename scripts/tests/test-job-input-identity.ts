// A job's digest must change exactly when something that can change its
// verdict changes. A digest that misses an input reuses a stale pass, and
// nothing after the merge would notice (bc#10742).

import assert from "node:assert/strict"
import test from "node:test"
import { readFileSync, mkdtempSync, writeFileSync, existsSync, rmSync } from "node:fs"
import { spawnSync } from "node:child_process"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { load } from "js-yaml"
import { identityWorkflowPath, jobIdentities, trackedFiles, type Contexts, type TrackedFile, type Workflow } from "../ci/job-input-identity.ts"
import { loadCiSelectionSpec } from "../lib/ci-selection.ts"
import { reuseGuard, withoutReuseGuard } from "../lib/ci-reuse-guard.ts"
import { select, evaluate } from "../lib/ci-selection-simulation.ts"
import { classifyDependencyOutcome, dependencyOutcomesReceipt } from "../ci-check-verdict.ts"
import { scopeExecutionRequirements } from "../ci/ci-scope-execution.ts"

test("job proof identity binds the workflow actually executing", () => {
  assert.equal(identityWorkflowPath({}), ".github/workflows/ci.yml")
  const env = { CI_WORKFLOW_FILE: ".github/workflows/ci-pr.yml", GITHUB_REPOSITORY: "example-org/example-repo",
    GITHUB_WORKFLOW_REF: "example-org/example-repo/.github/workflows/ci-pr.yml@refs/pull/1/merge" }
  assert.equal(identityWorkflowPath(env), env.CI_WORKFLOW_FILE)
  assert.throws(() => identityWorkflowPath({ ...env, CI_WORKFLOW_FILE: ".github/workflows/release.yml" }))
  assert.throws(() => identityWorkflowPath({ ...env, GITHUB_WORKFLOW_REF: "example-org/example-repo/.github/workflows/ci.yml@main" }))
  assert.throws(() => identityWorkflowPath({ ...env, GITHUB_WORKFLOW_REF: undefined }))
})

const text = readFileSync(".github/workflows/ci.yml", "utf8")
const workflow = load(text) as Workflow
const filters = load(readFileSync(".github/ci-path-filters.yml", "utf8")) as Record<string, unknown[]>
const spec = loadCiSelectionSpec()
const files = trackedFiles()
const push: Contexts = { github: { event_name: "push", ref: "refs/heads/main" }, inputs: {}, changes: {} }

function digests(input: { workflow?: Workflow; files?: TrackedFile[]; contexts?: Contexts } = {}) {
  return new Map(jobIdentities({
    workflow: input.workflow ?? workflow, filters, spec, files: input.files ?? files,
    readFile: path => readFileSync(path, "utf8"), contexts: input.contexts ?? push,
  }).map(identity => [identity.id, identity.digest]))
}

function changed(a: Map<string, string>, b: Map<string, string>) {
  assert.deepEqual([...a.keys()], [...b.keys()])
  return [...a.keys()].filter(id => a.get(id) !== b.get(id)).sort()
}

const base = digests()

test("every reusable job carries exactly its own reuse conjunct, and no other job carries one", () => {
  assert(base.size > 20, "the census must see the real workflow's jobs")
  for (const [id, job] of Object.entries(workflow.jobs)) {
    const condition = String(job.if ?? "")
    if (base.has(id)) {
      assert(withoutReuseGuard(condition) !== condition, `${id} must end its if: with ${reuseGuard(id)}`)
      assert(condition.includes(reuseGuard(id)), `${id} must skip on its own id`)
    } else {
      assert(!condition.includes("reused_jobs"), `${id} has no digest, so it must never skip as reused`)
    }
  }
})

test("a changed source file changes only the jobs that read it", () => {
  const extension = files.find(file => file.path.startsWith("editor-extension/src/") && file.path.endsWith(".ts"))!
  const edited = files.map(file => file === extension ? { ...file, blob: "0".repeat(40) } : file)
  const moved = changed(base, digests({ files: edited }))
  assert(moved.includes("editor-extension-check"), moved.join(" "))
  for (const unrelated of ["rust-tui-fast", "swift-lint", "harn-lint", "site-check"]) {
    assert(!moved.includes(unrelated), `${unrelated} does not read ${extension.path}`)
  }
  // A file the selection map routes to every job, and a file no filter owns,
  // change every digest.
  // The CI policy is one even when its own path filter is narrow.
  for (const path of ["crates/burin-tui/Cargo.lock", "scripts/ci-policy.toml", "an-unowned-file-at-the-root"]) {
    const global = files.some(file => file.path === path)
      ? files.map(file => file.path === path ? { ...file, blob: "0".repeat(40) } : file)
      : [...files, { path, mode: "100644", blob: "0".repeat(40) }]
    assert.deepEqual(changed(base, digests({ files: global })), [...base.keys()].sort(), path)
  }
})

test("a job no path filter selects reads every tracked file", () => {
  // These run on every change and scan the whole tree; their reuse conjunct
  // reads `changes` but selects nothing.
  const extension = files.find(file => file.path.startsWith("editor-extension/src/") && file.path.endsWith(".ts"))!
  const moved = changed(base, digests({ files: files.map(file => file === extension ? { ...file, blob: "0".repeat(40) } : file) }))
  for (const whole of ["actions", "generated-projections", "file-length-ratchet"]) {
    assert(base.has(whole), `${whole} must be reusable for this check to mean anything`)
    assert(moved.includes(whole), `${whole} reads ${extension.path}`)
  }
})

test("the captured comparison base changes baseline readers without widening their file scope", () => {
  const first = digests({ contexts: { ...push, changes: { candidate_base_sha: "a".repeat(40) } } })
  const second = digests({ contexts: { ...push, changes: { candidate_base_sha: "b".repeat(40) } } })
  const moved = changed(first, second)
  assert(moved.includes("harn-lint"), "the baseline is an actual input to Harn lint")
  assert(!moved.includes("editor-extension-check"), "the extension check does not read the comparison base")
  const unknown = structuredClone(workflow)
  unknown.jobs.changes.outputs!.candidate_base_sha = "${{ steps.unclassified.outputs.base_sha }}"
  const extension = files.find(file => file.path.startsWith("editor-extension/src/") && file.path.endsWith(".ts"))!
  const edited = files.map(file => file === extension ? { ...file, blob: "0".repeat(40) } : file)
  assert(changed(digests({ workflow: unknown }), digests({ workflow: unknown, files: edited })).includes("harn-lint"),
    "an unknown range producer must still refuse a narrowed read scope")
})

test("a consumer's identity holds the Harn prewarm it executes", () => {
  const consumers = [...base.keys()].filter(id => {
    const seen = new Set<string>()
    const walk = (job: string): boolean => [workflow.jobs[job].needs ?? []].flat().some(need =>
      need === "harn-prewarm" || (!seen.has(need) && (seen.add(need), walk(need))))
    return walk(id)
  }).sort()
  assert(consumers.includes("cli-check") && !consumers.includes("site-check"), consumers.join(" "))
  const edited = structuredClone(workflow)
  edited.jobs["harn-prewarm"].steps!.push({ run: "true" })
  assert.deepEqual(changed(base, digests({ workflow: edited })), consumers)
  // Every local action and script the prewarm names is in its declared read scope.
  const prewarm = JSON.stringify(workflow.jobs["harn-prewarm"].steps)
  const named = [...prewarm.matchAll(/\.\/((?:\.github\/actions|scripts)\/[A-Za-z0-9_./-]+)/g)].map(([, path]) => path)
  assert(named.length >= 3, named.join(" "))
  for (const path of named) {
    const scope = files.filter(file => file.path === path || file.path.startsWith(`${path}/`))
    assert(scope.length > 0, `${path} is tracked`)
    for (const file of scope) {
      const moved = changed(base, digests({ files: files.map(f => f === file ? { ...f, blob: "0".repeat(40) } : f) }))
      assert(moved.includes("cli-check"), `cli-check executes the prewarm, which reads ${file.path}`)
    }
  }
})

test("an edit to one job's definition changes that job, not its siblings, and placement changes nothing", () => {
  const edited = structuredClone(workflow)
  edited.jobs["editor-extension-check"].steps!.push({ run: "true" })
  assert.deepEqual(changed(base, digests({ workflow: edited })), ["editor-extension-check"])
  const placed = structuredClone(workflow)
  placed.jobs["editor-extension-check"]["runs-on"] = "a-different-runner"
  placed.jobs["editor-extension-check"]["timeout-minutes"] = 1
  assert.deepEqual(changed(base, digests({ workflow: placed })), [])
})

test("the selection logic every job reads joins every identity; its placement does not", () => {
  const every = [...base.keys()].sort()
  const cases: [string, (jobs: Workflow["jobs"]) => void, string[]][] = [
    ["a changes step", jobs => { jobs.changes.steps!.push({ run: "echo changed-selection-logic" }) }, every],
    ["a changes output expression", jobs => { jobs.changes.outputs!.site = "${{ 'true' }}" }, every],
    ["changes placement", jobs => { jobs.changes["runs-on"] = "a-different-runner"; jobs.changes["timeout-minutes"] = 1 }, []],
  ]
  for (const [name, mutate, expected] of cases) {
    const edited = structuredClone(workflow)
    mutate(edited.jobs)
    assert.deepEqual(changed(base, digests({ workflow: edited })), expected, name)
  }
})

test("a job is the same on two events only where its evaluated definition is the same", () => {
  const group = digests({ contexts: { ...push, github: { event_name: "merge_group", ref: "refs/heads/gh-readonly-queue/main/pr-1-" + "a".repeat(40) } } })
  const moved = changed(base, group)
  // `Check Harn formatting before merge` runs on a merge group and not on a push.
  assert(moved.includes("harn-helper-tests"), moved.join(" "))
  assert(!moved.includes("editor-extension-check"), "a job that never reads the event is the same job on both")
})

test("the actual normal verdict records resolved scope execution and cannot retain stale green", () => {
  const dir = mkdtempSync(join(tmpdir(), "ci-scope-execution-"))
  try {
    const selected = select(["README.md"], "pull_request", "CI-Scope: full")
    const selection = {schema: "burin.ci_scope_selection.v1", fullSuite: selected.scope.fullSuite, declared: selected.scope.declared}
    const github = {event_name: "pull_request", ref: "refs/pull/7/merge", ref_name: "7/merge", repository: "owner/repo",
      event: {merge_group: {}, pull_request: {draft: false, labels: [], base: {ref: "main", repo: {full_name: "owner/repo"}},
        head: {sha: "a".repeat(40), repo: {full_name: "owner/repo"}}}}}
    const step = workflow.jobs["ci-status"].steps!.find(candidate => candidate.id === "normal-verdict")!
    assert(step.run && step.env)
    const retain = workflow.jobs["ci-status"].steps!.find(candidate => candidate.with?.name === "ci-scope-execution-${{ github.run_id }}-${{ github.run_attempt }}")!
    assert.equal(retain.with?.path, "${{ runner.temp }}/scope-execution.json", "the archive reader's exact document name must be uploaded")
    const script = join(dir, "normal-verdict.sh")
    writeFileSync(script, step.run)
    type Need = {result: string; outputs: Record<string, string>}
    for (const cohort of ["zero-budget-shards", "budget-shards", "selected-skip", "missing-source"]) {
      const needs = Object.fromEntries(Object.keys(workflow.jobs).map(id => [id, {result: "success", outputs: {}}])) as Record<string, Need>
      needs.changes.outputs = {...selected.outputs, ci_scope_selection: JSON.stringify(selection),
        job_proof_tested_source: JSON.stringify({commit: "c".repeat(40), tree: "d".repeat(40)})}
      needs["harn-pipeline-plan"].outputs = {shard_total: "2", budget_margin_shard_total: cohort === "budget-shards" ? "2" : "0"}
      const planning = structuredClone(needs)
      for (const [id, job] of Object.entries(workflow.jobs)) {
        needs[id].result = job.if && evaluate(job.if.includes("${{") ? job.if : `\${{ ${job.if} }}`,
          {github, inputs: {}, vars: {}, needs: planning}) !== true ? "skipped" : "success"
      }
      const dependencies = [workflow.jobs["ci-status"].needs ?? []].flat()
      assert(dependencies.length > 0)
      for (const id of Object.keys(needs)) if (!dependencies.includes(id)) delete needs[id]
      if (cohort === "selected-skip") needs["review-calibration-corpus"].result = "skipped"
      if (cohort === "missing-source") needs.changes.outputs.job_proof_tested_source = ""
      const outcomes = dependencies.map(id => {
        const job = workflow.jobs[id]
        const name = (job.name ?? id).replace(/\$\{\{.*?\}\}/g, "fixture") + (job.uses ? " / Fixture" : "")
        return classifyDependencyOutcome({name, status: "completed", conclusion: needs[id].result,
          steps: [{name: "Fixture", status: "completed", conclusion: "success"}]})
      })
      const dependencyPath = join(dir, "ci-dependency-outcomes.json")
      writeFileSync(dependencyPath, JSON.stringify(dependencyOutcomesReceipt(workflow, needs, outcomes, "10")))
      const context = {github, inputs: {}, needs, runner: {temp: dir}}
      const render = (value: unknown) => String(value).replace(/\$\{\{[\s\S]*?\}\}/g,
        expression => String(evaluate(expression, context) ?? ""))
      const env: NodeJS.ProcessEnv = {...process.env, ...Object.fromEntries(Object.entries(step.env).map(([key, value]) => [key, render(value)])),
        CI_DEPENDENCY_OUTCOMES: dependencyPath, GITHUB_REPOSITORY: "owner/repo", RUNNER_TEMP: dir,
        GITHUB_WORKFLOW_REF: "owner/repo/.github/workflows/ci.yml@refs/pull/7/merge", GITHUB_RUN_ID: "10", GITHUB_RUN_ATTEMPT: "2",
        GITHUB_STEP_SUMMARY: join(dir, "summary.md")}
      const artifact = join(dir, "scope-execution.json")
      assert.equal(env.CI_SCOPE_EXECUTION_OUTPUT, artifact, "the normal verdict and uploader must name the same document")
      writeFileSync(artifact, '{"stale":true}\n')
      const child = spawnSync("bash", ["-e", "-o", "pipefail", script], {env, encoding: "utf8"})
      const passed = ["zero-budget-shards", "budget-shards"].includes(cohort)
      assert.equal(child.status === 0, passed, `${cohort}: ${child.stderr}`)
      assert.equal(existsSync(artifact), passed, "a failed verdict cannot leave the prior green artifact")
      if (passed) {
        const result = JSON.parse(readFileSync(artifact, "utf8"))
        assert.deepEqual(result.selection, selection)
        assert.deepEqual(result.tested_source, {commit: "c".repeat(40), tree: "d".repeat(40)})
        assert.equal(result.commit, github.event.pull_request.head.sha)
        const ids = result.requiredJobs.map((job: {id: string}) => job.id)
        assert(ids.length > 20 && ids.includes("review-calibration-corpus"))
        for (const id of ids) {
          const visited = new Set<string>()
          const afterRegistration = (job: string): boolean => [workflow.jobs[job].needs ?? []].flat().some(need =>
            need === "changes" || (!visited.has(need) && (visited.add(need), afterRegistration(need))))
          assert(afterRegistration(id), `${id} must start after the registration producer completes`)
        }
        assert.equal(ids.includes("harn-pipeline-budget-margin"), cohort === "budget-shards",
          "the final actual planning output owns intentional skips")
        assert(!ids.includes("swift") && !ids.includes("cli-check-windows"), "full Linux selection retains unselected platform routes")
        assert.throws(() => scopeExecutionRequirements(workflow, {...env, CI_REVIEW_CALIBRATION_SELECTED: undefined}), /unmeasured/)
      } else if (cohort === "selected-skip") {
        assert.match(child.stderr, /selected review-calibration-corpus, expected success, got skipped/)
      } else {
        assert.match(child.stderr, /source attestation is unmeasured/)
      }
    }
  } finally {
    rmSync(dir, {recursive: true, force: true})
  }
})
