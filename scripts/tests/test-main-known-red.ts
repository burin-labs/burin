import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { load } from "js-yaml"
import { mainObservationSummary, observeMainDependencies, readMainObservation } from "../ci/main-known-red.ts"

const owner = { repository: "fixture/repo", source: "a".repeat(40), runId: "123", attempt: 2 }

test("main observation preserves failed, pending and skipped jobs without certifying green", () => {
  const observation = observeMainDependencies(owner, ["build", "test", "later", "unused"], {
    build: { result: "success" }, test: { result: "failure" }, later: { result: "pending" }, unused: { result: "skipped" },
  })
  const expected = ["build", "test", "later", "unused"]
  const restored = readMainObservation(JSON.stringify(observation), owner, expected)
  const summary = JSON.parse(mainObservationSummary(restored))
  assert.deepEqual(summary.failing, ["test"])
  assert.deepEqual(summary.pending, ["later"])
  assert.deepEqual(summary.skipped, ["unused"])
  assert.deepEqual(summary.succeeded, ["build"])
  assert.equal(summary.measured, 4)
  for (const changed of [{ source: "b".repeat(40) }, { runId: "124" }, { attempt: 1 }, { repository: "other/repo" }]) {
    assert.throws(() => readMainObservation(JSON.stringify(observation), { ...owner, ...changed }, expected), /identity mismatch/)
  }
  assert.throws(() => readMainObservation(JSON.stringify({ ...observation, jobs: observation.jobs.slice(1) }), owner, expected), /incomplete/)
  assert.throws(() => readMainObservation(JSON.stringify({ ...observation, jobs: [...observation.jobs, observation.jobs[0]] }), owner, expected), /duplicated/)
})

test("empty, incomplete, duplicated and malformed observations are never measured zero", () => {
  assert.throws(() => observeMainDependencies(owner, [], {}), /empty/)
  assert.throws(() => observeMainDependencies(owner, ["build", "test"], { build: { result: "success" } }), /incomplete/)
  assert.throws(() => observeMainDependencies(owner, ["build", "build"], { build: { result: "success" } }), /duplicated/)
  assert.throws(() => observeMainDependencies(owner, ["build"], { build: {} }), /Unmeasured/)
  for (const raw of ["", "{}", "null", JSON.stringify({ ...owner, schema: "burin.main-known-red.v1", scope: "current-run-dependencies", jobs: [] })]) {
    assert.throws(() => readMainObservation(raw, owner, ["build"]))
  }
})

test("published file is source-bound and the CLI refuses incomplete census and PR publication", () => {
  const directory = mkdtempSync(join(tmpdir(), "main-known-red-"))
  try {
    const workflow = join(directory, "workflow.yml")
    const output = join(directory, "observation.json")
    writeFileSync(workflow, "jobs:\n  ci-status:\n    needs: [build, test]\n")
    const env = { PATH: process.env.PATH, GITHUB_REPOSITORY: owner.repository, GITHUB_SHA: owner.source,
      GITHUB_RUN_ID: owner.runId, GITHUB_RUN_ATTEMPT: String(owner.attempt), GITHUB_REF: "refs/heads/main",
      GITHUB_EVENT_NAME: "push", CI_NEEDS_JSON: JSON.stringify({ build: { result: "success" }, test: { result: "failure" } }) }
    const run = (override = {}) => spawnSync(process.execPath,
      ["--experimental-strip-types", "--no-warnings", "scripts/ci/main-known-red.ts", workflow, output],
      { env: { ...env, ...override }, encoding: "utf8" })
    const result = run()
    assert.equal(result.status, 0, result.stderr)
    assert.match(result.stdout, /"failing":\["test"\]/)
    assert.equal(readMainObservation(readFileSync(output, "utf8"), owner, ["build", "test"]).jobs.length, 2)
    assert.notEqual(run({ CI_NEEDS_JSON: "{}" }).status, 0)
    assert.notEqual(run({ GITHUB_EVENT_NAME: "pull_request" }).status, 0)
  } finally {
    rmSync(directory, { recursive: true, force: true })
  }
})

test("actual PR verdict is independent of main history and still rejects current failures and skipped required work", () => {
  const workflow = load(readFileSync(".github/workflows/ci-pr.yml", "utf8")) as {
    jobs: Record<string, { steps?: { id?: string; run?: string; with?: { ref?: string } }[] }>
  }
  for (const job of ["repository-policies", "ci-status"]) {
    for (const step of workflow.jobs[job].steps ?? []) {
      assert.equal(step.with?.ref === "main", false, "PR verdict must use its tested source")
      assert.equal(step.run?.includes("check-skipped-job-inherited-red.ts") ?? false, false, "no main history reader")
    }
  }
  for (const actual of ["success", "failure", "cancelled", "skipped"]) {
    const result = spawnSync("bash", ["scripts/ci-status.sh"], { encoding: "utf8", env: {
      PATH: process.env.PATH, CI_EVENT_NAME: "pull_request", CI_PATH_SURFACES: "swift",
      CI_SWIFT_SELECTED: "true", CI_SWIFT_CHECKS: `swift-linux|success|${actual}`,
      HAS_FAILURE_OR_CANCELLATION: "false", HAS_SUCCESS: "true",
      GITHUB_API_URL: "http://127.0.0.1:1", CI_INHERITED_RED_JUDGED_JOBS: "invalid-history",
    } })
    assert.equal(result.status === 0, actual === "success", `${actual}: ${result.stderr}`)
  }
})
