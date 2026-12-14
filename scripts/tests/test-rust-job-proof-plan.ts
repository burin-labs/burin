import assert from "node:assert/strict"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import { spawnSync } from "node:child_process"
import test from "node:test"
import { load } from "js-yaml"
import { artifactProducer, artifactRecipeIdentity } from "../ci/rust-job-proof-plan.ts"
import { RELEASE_EVIDENCE_STEP } from "../lib/release-full-suite.ts"
import { CHECKPOINT_ACTOR, CHECKPOINT_ACTOR_ID, checkpointBranch } from "../lib/green-checkpoint.ts"

test("artifact recipe ignores unrelated jobs but binds the producer and global environment", () => {
  const workflow = load(readFileSync(".github/workflows/ci.yml", "utf8")) as Parameters<typeof artifactProducer>[1] & { env?: Record<string, string> }
  const registry = JSON.parse(readFileSync("scripts/config/rust-job-proof.json", "utf8")) as Parameters<typeof artifactProducer>[2]
  const original = artifactRecipeIdentity("burin-linux", workflow, registry)
  const unrelated = structuredClone(workflow)
  unrelated.jobs["ci-status"]!.name = "Unrelated status job changed"
  assert.equal(artifactRecipeIdentity("burin-linux", unrelated, registry), original)
  const postUpload = structuredClone(workflow)
  postUpload.jobs["rust-tui-harn-linked"]!.steps.find(step => step.name === "Clippy (harn-linked crates)")!.run += "\n# changed after upload"
  assert.equal(artifactRecipeIdentity("burin-linux", postUpload, registry), original)
  const laterObligations = structuredClone(registry)
  laterObligations.jobs["rust-tui-harn-linked"]!.steps.push("Another post-upload check")
  assert.equal(artifactRecipeIdentity("burin-linux", workflow, laterObligations), original)
  const producer = structuredClone(workflow)
  producer.jobs["rust-tui-harn-linked"]!.steps.find(step => step.name === "Prepare the reusable Linux binary")!.run += "\n# changed build recipe"
  assert.notEqual(artifactRecipeIdentity("burin-linux", producer, registry), original)
  const environment = structuredClone(workflow)
  environment.env = { ...environment.env, RUSTFLAGS: "different" }
  assert.notEqual(artifactRecipeIdentity("burin-linux", environment, registry), original)
})

test("checkpoint artifact projection requires the existing full-suite marker", () => {
  const workflow = load(readFileSync(".github/workflows/ci.yml", "utf8")) as Parameters<typeof artifactProducer>[1]
  const registry = JSON.parse(readFileSync("scripts/config/rust-job-proof.json", "utf8")) as Parameters<typeof artifactProducer>[2]
  const sha = "a".repeat(40)
  const context = { event_name: "workflow_dispatch", ref: "refs/heads/main", sha, actor: CHECKPOINT_ACTOR, actor_id: CHECKPOINT_ACTOR_ID } as const
  for (const branch of ["main", checkpointBranch(sha)]) {
    const proof = artifactProducer("burin-linux", workflow, registry, { ...context, ref: `refs/heads/${branch}` })
    assert.deepEqual(proof.full_suite, { job_name: "CI status", step_name: RELEASE_EVIDENCE_STEP,
      producer: { head_sha: sha, head_branch: branch, actor_login: CHECKPOINT_ACTOR, actor_id: CHECKPOINT_ACTOR_ID } })
  }
  const missing = structuredClone(workflow)
  missing.jobs["ci-status"]!.steps = missing.jobs["ci-status"]!.steps.filter(step => step.name !== RELEASE_EVIDENCE_STEP)
  assert.throws(() => artifactProducer("burin-linux", missing, registry, context), /full-suite/)
  assert.throws(() => artifactProducer("burin-linux", workflow, registry,
    { ...context, ref: "refs/heads/feature" }), /foreign artifact/)
  assert.throws(() => artifactProducer("burin-linux", workflow, registry,
    { ...context, ref: `refs/heads/${checkpointBranch("b".repeat(40))}` }), /foreign artifact/)
  assert.throws(() => artifactProducer("burin-linux", workflow, registry,
    { ...context, actor: "another-actor" }), /foreign artifact/)
  for (const actor_id of [undefined, "1"]) {
    assert.throws(() => artifactProducer("burin-linux", workflow, registry,
      { ...context, actor_id }), /foreign artifact/)
  }
})

test("artifact proof projects one actual upload leg and requires every registered pre-upload product step", () => {
  const workflow = load(readFileSync(".github/workflows/ci.yml", "utf8")) as Parameters<typeof artifactProducer>[1]
  const registry = JSON.parse(readFileSync("scripts/config/rust-job-proof.json", "utf8")) as Parameters<typeof artifactProducer>[2]
  const contexts = [{ event_name: "push", ref: "refs/heads/main" },
    { event_name: "merge_group", ref: "refs/heads/gh-readonly-queue/main/pr-fixture" }] as const
  for (const context of contexts) {
    const proof = artifactProducer("burin-linux", workflow, registry, context)
    assert.equal(proof.job_name, "Rust TUI harn-linked test & build")
    assert.deepEqual(proof.required_steps, ["Compile harn-linked tests", "Prepare the reusable Linux binary", "Drive the interactive TUI through Harn terminal sessions"])
    const missing = structuredClone(workflow)
    missing.jobs["rust-tui-harn-linked"]!.steps = missing.jobs["rust-tui-harn-linked"]!.steps.filter(step => step.name !== "Compile harn-linked tests")
    assert.throws(() => artifactProducer("burin-linux", missing, registry, context), /unmeasured pre-upload/)
    const unprepared = structuredClone(workflow)
    unprepared.jobs["rust-tui-harn-linked"]!.steps = unprepared.jobs["rust-tui-harn-linked"]!.steps.filter(step => step.name !== "Prepare the reusable Linux binary")
    assert.throws(() => artifactProducer("burin-linux", unprepared, registry, context), /unmeasured pre-upload/)
    const all = structuredClone(workflow)
    delete all.jobs["rust-tui-harn-linked"]!.steps.find(step => step.name === proof.upload_step)!.if
    assert.throws(() => artifactProducer("burin-linux", all, registry, context), /exactly one producer leg/)
    const guarded = structuredClone(workflow)
    const upload = guarded.jobs["rust-tui-harn-linked"]!.steps.find(step => step.name === proof.upload_step)!
    upload.if = "matrix.leg == 'build' && (github.event_name == 'push' || github.event_name == 'merge_group' || needs.changes.outputs.review_calibration == 'true')"
    assert.deepEqual(artifactProducer("burin-linux", guarded, registry, context), proof)
    upload.if = "matrix.leg == 'build' && needs.changes.outputs.review_calibration == 'true'"
    assert.throws(() => artifactProducer("burin-linux", guarded, registry, context), /unmeasured runtime selection/)
  }
  assert.throws(() => artifactProducer("burin-linux", workflow, registry, { event_name: "push", ref: "refs/heads/feature" }), /foreign artifact/)
})

test("linked credential admission runs the exact compiled graph and refuses stale or missing proof", () => {
  const workflow = load(readFileSync(process.env.LINKED_WORKFLOW_UNDER_TEST ?? ".github/workflows/ci.yml", "utf8")) as Parameters<typeof artifactProducer>[1]
  const steps = workflow.jobs["rust-tui-harn-linked"]!.steps
  const compile = steps.find(step => step.name === "Compile harn-linked tests")!
  const smoke = steps.findIndex(step => step.name === "Drive the interactive TUI through Harn terminal sessions")
  assert(steps.indexOf(compile) < smoke)
  assert(!steps.some(step => step.name === "Build burin bin"))
  const scratch = mkdtempSync(path.join(tmpdir(), "burin-linked-graph-"))
  try {
    const crate = path.join(scratch, "crates/burin-tui")
    const bin = path.join(scratch, "bin")
    mkdirSync(crate, { recursive: true })
    mkdirSync(bin)
    mkdirSync(path.join(scratch, "scripts/ci"), { recursive: true })
    mkdirSync(path.join(scratch, "scripts/lib"), { recursive: true })
    writeFileSync(path.join(scratch, "scripts/ci-resource-limits.sh"), "# Resource admission is covered by its owning suite.\n")
    symlinkSync(path.resolve("scripts/lib/ci-cargo-target.sh"), path.join(scratch, "scripts/lib/ci-cargo-target.sh"))
    symlinkSync(path.resolve("scripts/ci/harn-linked-build-targets.sh"), path.join(scratch, "scripts/ci/harn-linked-build-targets.sh"))
    symlinkSync(path.resolve("scripts/ci/harn-linked-output-contract.sh"), path.join(scratch, "scripts/ci/harn-linked-output-contract.sh"))
    const packages = ["burin-tui-engine", "burin-tui-headless", "burin-tui-app", "burin-host-core-ffi"]
    const metadata = path.join(scratch, "metadata.json")
    writeFileSync(metadata, JSON.stringify({ packages: packages.map(name => ({ name,
      targets: [{ name: name === "burin-tui-app" ? "output_contract" : name + "_suite", kind: ["test"] }],
    })) }))
    const log = path.join(scratch, "cargo.jsonl")
    const executed = path.join(scratch, "executed.jsonl")
    const binary = path.join(scratch, "output_contract-fixture")
    const credentialCase = "headless_prompt_resolves_staged_provider_credential_without_interactive_ui"
    const binarySource = `#!/usr/bin/env node
const fs = require("node:fs");
const args = process.argv.slice(2);
fs.appendFileSync(process.env.TEST_FIXTURE_LOG, JSON.stringify(args) + "\\n");
if (args.includes("--list")) console.log((process.env.TEST_FIXTURE_MISSING ? "other_case" : ${JSON.stringify(credentialCase)}) + ": test");
else if (process.env.TEST_FIXTURE_SIGNAL) process.kill(process.pid, "SIGTERM");
else process.exit(Number(process.env.TEST_FIXTURE_EXIT || 0));
`
    writeFileSync(binary, binarySource, { mode: 0o755 })
    const revision = "1".repeat(40)
    writeFileSync(path.join(bin, "git"), `#!/usr/bin/env node
process.stdout.write(${JSON.stringify(revision + "\n")});
`, { mode: 0o755 })
    writeFileSync(path.join(bin, "cargo"), `#!/usr/bin/env node
const fs = require("node:fs");
const args = process.argv.slice(2);
fs.appendFileSync(process.env.CARGO_FIXTURE_LOG, JSON.stringify(args) + "\\n");
if (args[0] === "metadata") process.stdout.write(fs.readFileSync(process.env.CARGO_FIXTURE_METADATA));
else {
  const artifact = {reason: "compiler-artifact", target: {name: "output_contract", kind: ["test"]},
    profile: {test: true}, executable: process.env.TEST_FIXTURE_BINARY};
  if (!process.env.TEST_FIXTURE_NO_ARTIFACT) console.log(JSON.stringify(artifact));
  if (process.env.TEST_FIXTURE_DUPLICATE) console.log(JSON.stringify(artifact));
  console.log(JSON.stringify({reason: "build-finished", success: true}));
  process.exit(Number(process.env.CARGO_FIXTURE_EXIT || 0));
}
`, { mode: 0o755 })
    const script = path.join(scratch, "compile.sh")
    assert.equal(typeof compile.run, "string")
    writeFileSync(script, String(compile.run).replaceAll("${{ matrix.leg }}", "build")
      .replaceAll("${{ matrix.shard }}", "1").replaceAll("${{ matrix.shards }}", "2"))
    const environment = { ...process.env, PATH: bin + path.delimiter + process.env.PATH,
      HARN_CACHE_DIR: path.join(scratch, "harn-cache"), CARGO_FIXTURE_LOG: log,
      CARGO_FIXTURE_METADATA: metadata, TEST_FIXTURE_LOG: executed, TEST_FIXTURE_BINARY: binary,
      RUNNER_TEMP: scratch, GITHUB_ENV: path.join(scratch, "github-env"), GITHUB_SHA: revision }
    const run = (file: string, extra: Record<string, string> = {}) => spawnSync("bash", [file], {
      cwd: crate, encoding: "utf8", env: { ...environment, ...extra },
    })
    const passed = run(script)
    assert.equal(passed.status, 0, passed.stderr)
    const calls = readFileSync(log, "utf8").trim().split("\n").map(line => JSON.parse(line) as string[])
    const compilerCalls = calls.filter(args => args[0] !== "metadata")
    assert.equal(compilerCalls.length, 1)
    const args = compilerCalls[0]!
    assert.equal(args[0], "test")
    assert(args.includes("--locked") && args.includes("--no-run"))
    assert.deepEqual(args.flatMap((arg, index) => arg === "-p" ? [args[index + 1]] : []), packages)
    for (const target of ["--lib", "--bins", "--examples", "output_contract", ...packages.filter(name => name !== "burin-tui-app").map(name => name + "_suite")]) {
      assert(args.includes(target), `missing target ${target}`)
    }
    const receipt = existsSync(environment.GITHUB_ENV)
      ? readFileSync(environment.GITHUB_ENV, "utf8").trim().split("=").slice(1).join("=") : ""
    const credential = steps.find(step => step.name === "Check linked provider credential admission")!
    const credentialScript = path.join(scratch, "credential.sh")
    writeFileSync(credentialScript, String(credential.run))
    const receiptEnv = { BURIN_LINKED_OUTPUT_CONTRACT_RECEIPT: receipt }
    const admitted = run(credentialScript, receiptEnv)
    assert.equal(admitted.status, 0, admitted.stderr)
    assert.equal(readFileSync(log, "utf8").trim().split("\n").filter(line => JSON.parse(line)[0] !== "metadata").length, 1,
      "credential admission must not ask Cargo for a second package graph")
    assert(args.includes("--message-format=json-render-diagnostics"))
    assert.deepEqual(readFileSync(executed, "utf8").trim().split("\n").map(line => JSON.parse(line)), [
      ["--list", "--format", "terse", "--exact", credentialCase],
      ["--test-threads=1", "--exact", credentialCase],
    ])
    const testFailure = run(credentialScript, { ...receiptEnv, TEST_FIXTURE_EXIT: "37" })
    assert.equal(testFailure.status, 37, testFailure.stderr)
    const beforeMissing = readFileSync(executed, "utf8")
    const missingCase = run(credentialScript, { ...receiptEnv, TEST_FIXTURE_MISSING: "1" })
    assert.notEqual(missingCase.status, 0)
    assert.equal(readFileSync(executed, "utf8").slice(beforeMissing.length).trim(),
      JSON.stringify(["--list", "--format", "terse", "--exact", credentialCase]))
    const beforeIdentityRefusals = readFileSync(executed, "utf8")
    assert.notEqual(run(credentialScript, { ...receiptEnv, GITHUB_SHA: "2".repeat(40) }).status, 0)
    const originalReceipt = readFileSync(receipt, "utf8")
    writeFileSync(receipt, JSON.stringify({ ...JSON.parse(originalReceipt), source_revision: "3".repeat(40) }))
    assert.notEqual(run(credentialScript, receiptEnv).status, 0)
    writeFileSync(receipt, originalReceipt)
    writeFileSync(binary, binarySource + "\n// changed after compilation\n")
    assert.notEqual(run(credentialScript, receiptEnv).status, 0)
    assert.equal(readFileSync(executed, "utf8"), beforeIdentityRefusals)
    writeFileSync(binary, binarySource)
    const invalidArtifacts: Record<string, string>[] = [{ TEST_FIXTURE_NO_ARTIFACT: "1" }, { TEST_FIXTURE_DUPLICATE: "1" }]
    for (const invalid of invalidArtifacts) {
      assert.notEqual(run(script, invalid).status, 0, "missing/duplicate compiler artifact must refuse publication")
    }
    const failed = run(script, { CARGO_FIXTURE_EXIT: "23" })
    assert.equal(failed.status, 23, failed.stderr)
    const interrupted = spawnSync("bash", [path.resolve("scripts/ci/harn-linked-output-contract.sh"), "run"], {
      cwd: crate, encoding: "utf8", env: { ...environment, ...receiptEnv, TEST_FIXTURE_SIGNAL: "1" },
    })
    assert.equal(interrupted.signal, "SIGTERM", interrupted.stderr)
    writeFileSync(path.join(scratch, "scripts/ci/harn-linked-suite-shard.sh"), "#!/usr/bin/env bash\nprintf '%s\\n' --test app_suite\n", { mode: 0o755 })
    const suiteScript = path.join(scratch, "suite-compile.sh")
    writeFileSync(suiteScript, String(compile.run).replaceAll("${{ matrix.leg }}", "suites")
      .replaceAll("${{ matrix.shard }}", "1").replaceAll("${{ matrix.shards }}", "2"))
    writeFileSync(log, "")
    assert.equal(run(suiteScript).status, 0)
    const suiteReceipt = readFileSync(environment.GITHUB_ENV, "utf8").trim().split("\n").at(-1)!.split("=").slice(1).join("=")
    assert.equal(run(credentialScript, { BURIN_LINKED_OUTPUT_CONTRACT_RECEIPT: suiteReceipt }).status, 0)
    const suiteCalls = readFileSync(log, "utf8").trim().split("\n").map(line => JSON.parse(line) as string[])
    assert.equal(suiteCalls.length, 1, "suite credential admission must not recompile")
    assert(suiteCalls[0]!.includes("output_contract") && suiteCalls[0]!.includes("app_suite"))
  } finally {
    rmSync(scratch, { recursive: true, force: true })
  }
})
