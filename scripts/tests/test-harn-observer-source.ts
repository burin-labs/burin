#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// The rehearsal runs Harn's consumer observer from the commit that produced its
// context, and admits only commits Harn's release machinery already trusts.
// The replay reproduces Harn #10116: a v2 context from the release commit was
// refused by the v1-only observer the workflow pinned, which blocked v0.10.169.

import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { execFileSync, spawnSync } from "node:child_process"
import process from "node:process"
import { fileURLToPath, pathToFileURL } from "node:url"
import { load } from "js-yaml"

import { ACTIONS_ACTIVE_RUN_STATUSES } from "../lib/github-actions-state.ts"
import {
  admitObserverSource,
  admitRehearsalProducer,
  checkedObserverPolicy,
  isTrustedReleaseRun,
  observerIdentity,
  type HarnRun,
} from "../lib/harn-observer-source.ts"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..")
const V1_PIN = "46a06c7298178fc597af68415a55e006a8c8f582"
const V2_RELEASE = "6b212bc507d2b6481613cc0915c1a9c19699f801"
const OTHER = "1111111111111111111111111111111111111111"

const MAIN_HEAD = "2222222222222222222222222222222222222222"
function reader(inMain: boolean, run: HarnRun, attempts: string[] = []) {
  return {
    containedInMain: async () => inMain,
    mainHead: async () => MAIN_HEAD,
    run: async () => run,
    releaseAttempt: async (tag: string, sha: string) => attempts.includes(`${tag}/${sha}`),
  }
}
const releaseRun = (over: Partial<HarnRun> = {}): HarnRun => ({
  head_sha: V2_RELEASE,
  path: ".github/workflows/build-release-binaries.yml",
  event: "merge_group",
  head_branch: "gh-readonly-queue/main/pr-10149-0b38a9c37f3b63b0bd95e4752eed1ed741ac9e6e",
  head_repository: { full_name: "burin-labs/harn" },
  ...over,
})
const identity = { sourceRevision: V2_RELEASE, parentRunId: "39048178292", harnCliRun: "" }

// Trust rule.
assert.deepEqual(await admitObserverSource(identity, reader(true, {})), { admitted: true, sha: V2_RELEASE, reason: "main" })
assert.deepEqual(
  await admitObserverSource(identity, reader(false, releaseRun())),
  { admitted: true, sha: V2_RELEASE, reason: "release_run" },
  "a release candidate built in the merge queue is trusted before it lands",
)
for (const [name, run] of [
  ["a pull-request run", releaseRun({ event: "pull_request", head_branch: "contributor/patch" })],
  ["another workflow", releaseRun({ path: ".github/workflows/ci.yml" })],
  ["a fork", releaseRun({ head_repository: { full_name: "someone/harn" } })],
  ["a different head", releaseRun({ head_sha: OTHER })],
  ["a dispatch off main", releaseRun({ event: "workflow_dispatch", head_branch: "contributor/patch" })],
  ["another queue", releaseRun({ head_branch: "gh-readonly-queue/release/pr-1-abc" })],
] as const) {
  assert.equal((await admitObserverSource(identity, reader(false, run))).admitted, false, `${name} must be refused`)
}
// A Release PR rehearses its exact head before it can enter the queue; the
// opener's immutable attempt ref is what makes that head trusted (v0.10.170).
const releasePr = (over: Partial<HarnRun> = {}) =>
  releaseRun({ event: "pull_request", head_branch: `release-attempt/v0.10.170/${V2_RELEASE}`, ...over })
const attempt = [`v0.10.170/${V2_RELEASE}`]
// Harn v0.10.182's real Release PR (harn#10799) branch, built by run 40935692630.
const REAL_HEAD = "82cdae5e4fcc60e9329d28251d0687efc39a6bed"
const REAL_BRANCH = `release-attempt/v0.10.182/${REAL_HEAD}`
const realIdentity = { ...identity, sourceRevision: REAL_HEAD }
const realRun = releaseRun({ event: "pull_request", head_branch: REAL_BRANCH, head_sha: REAL_HEAD })
assert.deepEqual(
  await admitObserverSource(realIdentity, reader(false, realRun, [`v0.10.182/${REAL_HEAD}`])),
  { admitted: true, sha: REAL_HEAD, reason: "release_pull_request" },
  "the real release-attempt branch with a matching head is trusted",
)
assert.equal(
  (await admitObserverSource(realIdentity, reader(false,
    { ...realRun, head_branch: `release-attempt/v0.10.182/${OTHER}` }, [`v0.10.182/${REAL_HEAD}`, `v0.10.182/${OTHER}`]))).admitted,
  false, "a branch embedding a different sha than the run head must be refused",
)
assert.equal(
  (await admitObserverSource(realIdentity, reader(false,
    { ...realRun, head_branch: "release/v0.10.182" }, [`v0.10.182/${REAL_HEAD}`]))).admitted,
  false, "the retired release/vX.Y.Z form is no longer a release branch",
)
assert.deepEqual(
  await admitObserverSource(identity, reader(false, releasePr(), attempt)),
  { admitted: true, sha: V2_RELEASE, reason: "release_pull_request" },
  "a recorded Release PR head is trusted",
)
for (const [name, run, attempts] of [
  ["an unrecorded Release PR head", releasePr(), []],
  ["an attempt for another version", releasePr(), [`v0.10.171/${V2_RELEASE}`]],
  ["a Release PR from a fork", releasePr({ head_repository: { full_name: "someone/harn" } }), attempt],
  ["a Release PR's other workflow", releasePr({ path: ".github/workflows/ci.yml" }), attempt],
  ["a non-release branch", releasePr({ head_branch: "release/v0.10.170-rc" }), attempt],
  ["an unrelated branch", releasePr({ head_branch: "contributor/patch" }), attempt],
  ["a different head", releasePr({ head_sha: OTHER }), attempt],
  ["a release-branch push", releasePr({ event: "push" }), attempt],
  ["a pull_request_target run", releasePr({ event: "pull_request_target" }), attempt],
] as const) {
  assert.equal((await admitObserverSource(identity, reader(false, run, [...attempts]))).admitted, false, `${name} must be refused`)
}
// A pre-merge check from Harn's own pull-request CI runs main's observer, never the PR's code.
const prRun = (over: Partial<HarnRun> = {}): HarnRun => ({
  head_sha: OTHER,
  path: ".github/workflows/ci.yml",
  event: "pull_request",
  head_branch: "contributor/patch",
  head_repository: { full_name: "burin-labs/harn" },
  ...over,
})
const prIdentity = { sourceRevision: V2_RELEASE, parentRunId: "500", harnCliRun: "500" }
const movedMainReader = {
  ...reader(false, prRun()),
  containedInMain: async (sha: string) => sha === MAIN_HEAD || sha === OTHER,
  mainHead: async () => OTHER,
}
assert.equal(checkedObserverPolicy(MAIN_HEAD, MAIN_HEAD), MAIN_HEAD)
assert.throws(() => checkedObserverPolicy("", MAIN_HEAD), /checkout differs/)
assert.throws(() => checkedObserverPolicy(MAIN_HEAD, OTHER), /checkout differs/)
assert.deepEqual(
  await admitObserverSource(prIdentity, movedMainReader, MAIN_HEAD),
  { admitted: true, sha: MAIN_HEAD, reason: "pull_request_cli" },
  "a checked-out trusted policy remains admitted when main moves between reads",
)
assert.equal(
  (await admitObserverSource(prIdentity, movedMainReader, V2_RELEASE)).admitted,
  false,
  "a checked-out policy that is not contained in main cannot acquire authority",
)
assert.equal(
  (await admitObserverSource(prIdentity, {...movedMainReader, run: async () => prRun({head_repository: {full_name: "fork/harn"}})}, MAIN_HEAD)).admitted,
  false,
  "a trusted policy checkout does not authorize a fork's producer",
)

// Exercise the actual producer entrypoint with a real checkout and a moving
// main, not just the trust function. The API is a deterministic local fixture.
const probeRoot = fs.mkdtempSync(path.join(os.tmpdir(), "observer-policy-race-"))
try {
  const checkout = path.join(probeRoot, ".harn-observer")
  fs.mkdirSync(path.join(checkout, "scripts/lib"), {recursive: true})
  fs.writeFileSync(path.join(checkout, "scripts/lib/consumer-observer.mjs"), "export async function githubArchiveProducer() { throw new Error('unexpected producer') }\n")
  execFileSync("git", ["init", "-q", checkout])
  execFileSync("git", ["-C", checkout, "add", "scripts/lib/consumer-observer.mjs"])
  execFileSync("git", ["-C", checkout, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "fixture"])
  const selected = execFileSync("git", ["-C", checkout, "rev-parse", "HEAD"], {encoding: "utf8"}).trim()
  const shim = path.join(probeRoot, "mock-api.mjs")
  fs.writeFileSync(shim, `globalThis.fetch = async (url) => {\n` +
    ` const u = String(url); let body;\n` +
    ` if (u.includes('/compare/')) { const sha = u.split('/compare/')[1].split('...')[0]; body = sha === ${JSON.stringify(selected)} ? {status:'ahead',merge_base_commit:{sha}} : {status:'diverged',merge_base_commit:{sha:'other'}}; }\n` +
    ` else if (u.endsWith('/commits/main')) body = {sha:${JSON.stringify(OTHER)}};\n` +
    ` else if (u.endsWith('/actions/runs/500')) body = ${JSON.stringify(prRun())};\n` +
    ` else throw new Error('unexpected API request '+u);\n` +
    ` return new Response(JSON.stringify(body), {status:200});\n` +
    `};\n`)
  const output = path.join(probeRoot, "output")
  fs.writeFileSync(output, "")
  const env = {...process.env, NODE_OPTIONS: `--import=${pathToFileURL(shim).href}`,
    OBSERVER_CONTEXT: JSON.stringify({parent_repository:"burin-labs/harn", source_revision:V2_RELEASE, parent_run_id:"500"}),
    BURIN_HARN_CLI_RUN:"500", OBSERVER_POLICY_SHA:selected, GITHUB_OUTPUT:output, GH_TOKEN:"fixture",
    RELEASE_PRODUCER_RUN_ID:"", RELEASE_PRODUCER_RUN_ATTEMPT:"", RELEASE_PRODUCER_SOURCE_REVISION:""}
  const entry = path.join(root, "scripts/admit-harn-observer-source.ts")
  const run = (extra: Record<string, string>) => spawnSync(process.execPath,
    ["--experimental-strip-types", "--no-warnings", entry, "--producer"],
    {cwd:probeRoot, env:{...env, ...extra}, encoding:"utf8"})
  const admitted = run({})
  assert.equal(admitted.status, 0, admitted.stderr)
  assert.match(fs.readFileSync(output, "utf8"), /^$/)
  const mismatch = run({OBSERVER_POLICY_SHA:OTHER})
  assert.notEqual(mismatch.status, 0, "a changed checkout identity must be refused")
  assert.match(mismatch.stderr, /checkout differs/)
} finally {
  fs.rmSync(probeRoot, {recursive:true, force:true})
}
assert.deepEqual(
  await admitObserverSource(prIdentity, reader(false, prRun())),
  { admitted: true, sha: MAIN_HEAD, reason: "pull_request_cli" },
  "a same-repository pre-merge check runs the observer from Harn main",
)
assert.deepEqual(
  await admitObserverSource(prIdentity, reader(false, prRun({ head_repository: { full_name: "contributor/harn" } }))),
  { admitted: false, reason: "source_not_trusted" },
  "a fork's pull-request run must be refused",
)
for (const [name, id, run] of [
  ["a CLI run that is not the parent", { ...prIdentity, harnCliRun: "501" }, prRun()],
  ["a pre-merge check without a CLI run", { ...prIdentity, harnCliRun: "" }, prRun()],
  ["a non-CI workflow", prIdentity, prRun({ path: ".github/workflows/other.yml" })],
] as const) {
  assert.equal((await admitObserverSource(id, reader(false, run))).admitted, false, `${name} must be refused`)
}
assert.equal(isTrustedReleaseRun(releaseRun({ event: "push", head_branch: "main" }), V2_RELEASE), true)
assert.throws(() => observerIdentity(JSON.stringify({ parent_repository: "someone/harn", source_revision: V2_RELEASE, parent_run_id: "1" })))
assert.throws(() => observerIdentity(JSON.stringify({ parent_repository: "burin-labs/harn", source_revision: "main", parent_run_id: "1" })))

// The workflow takes both observer actions from the admitted checkout, never a pin.
const workflow = fs.readFileSync(path.join(root, ".github/workflows/harn-repin-rehearsal.yml"), "utf8")
const parsedWorkflow = load(workflow) as {jobs: {detect: {steps: {id?: string, env?: Record<string, string>}[]}}}
const producerStep = parsedWorkflow.jobs.detect.steps.find(step => step.id === "observer-producer")
assert.equal(producerStep?.env?.OBSERVER_POLICY_SHA, "${{ steps.observer-source.outputs.sha }}")
assert.doesNotMatch(workflow, /uses: burin-labs\/harn\/\.github\/actions\/consumer-observer/, "a pinned observer can refuse a newer handshake")
for (const [action, source] of [["consumer-observer", "observer-source"], ["consumer-observer-terminal", "terminal-source"]]) {
  const use = workflow.indexOf(`uses: ./.harn-observer/.github/actions/${action}\n`)
  const admit = workflow.indexOf(`id: ${source}\n`)
  const checkout = workflow.indexOf(`ref: \${{ steps.${source}.outputs.sha }}`)
  assert.ok(use > 0 && admit > 0 && checkout > admit && use > checkout, `${action} must run from the admitted ${source} checkout`)
}

// Replay #10116 against Harn's real observer code at both commits, vendored as
// fixtures (scripts/lib/consumer-observer.mjs at each commit; digests below were
// checked against raw.githubusercontent.com when vendored).
const FIXTURES: Record<string, string> = {
  [V1_PIN]: "61d454476e5b290b6c3c1caaa9751e60bba4604a1557f0da78b493b514b64894",
  [V2_RELEASE]: "d7591c67465bfd010ce7a398bdd2d0ef50bed3ee2e953b70d44418b334bcddcf",
}
async function observerAt(sha: string) {
  const file = path.join(root, "scripts/tests/fixtures/harn-consumer-observer", `consumer-observer-${sha}.mjs`)
  const digest = createHash("sha256").update(fs.readFileSync(file)).digest("hex")
  assert.equal(digest, FIXTURES[sha], `the vendored observer at ${sha} changed`)
  return import(pathToFileURL(file).href)
}
const [pinned, release] = await Promise.all([observerAt(V1_PIN), observerAt(V2_RELEASE)])
const context = release.createObserverContext({ runId: "39048178292", attempt: 1, headSha: V2_RELEASE, sourceRevision: V2_RELEASE })
assert.throws(() => pinned.observerContext(context), /context_shape_invalid/, "the pinned v1 observer refuses the release's v2 context")
assert.deepEqual(release.observerContext(context), context, "the release commit's own observer accepts it")
assert.equal(observerIdentity(JSON.stringify(context)).sourceRevision, V2_RELEASE, "the admitted source is the producing commit")

const recoveryContext = {...context,parent_run_id:"900",parent_head_sha:MAIN_HEAD,parent_run_attempt:2}
const promotion: HarnRun = {id:900,run_attempt:2,head_sha:MAIN_HEAD,head_branch:"main",event:"workflow_dispatch",
  path:".github/workflows/promote-release.yml",head_repository:{full_name:"burin-labs/harn"},status:"in_progress",conclusion:null}
const recoveryIdentity = observerIdentity(JSON.stringify(recoveryContext))
assert.deepEqual(await admitObserverSource(recoveryIdentity,reader(true,promotion)),
  {admitted:true,sha:MAIN_HEAD,reason:"promotion_policy"},"recovery policy follows the trusted parent while product source stays frozen")
for (const changed of [{...promotion,run_attempt:3},{...promotion,head_sha:OTHER},
  {...promotion,event:"pull_request"},{...promotion,head_repository:{full_name:"fork/harn"}}]) {
  assert.equal((await admitObserverSource(recoveryIdentity,reader(true,changed))).admitted,false)
}
const recoveryRequest = {runId:context.parent_run_id,attempt:"1",sourceRevision:V2_RELEASE,harnCliRun:""}
const proof = {verdict:"pass",source_sha:V2_RELEASE,producer_run:recoveryRequest.runId,producer_attempt:1}
const recoveryReader = {...reader(true,promotion),qualifyArchive:async()=>proof}
assert.deepEqual(await admitRehearsalProducer(JSON.stringify(recoveryContext),recoveryRequest,recoveryReader,0),
  {runId:recoveryRequest.runId,attempt:"1"},"a new live promotion reuses the original producing attempt only after Harn's readiness proof")
for (const changed of [{...proof,verdict:"fail"},{...proof,source_sha:OTHER},{...proof,producer_attempt:2},
  {...proof,producer_run:"1"}]) {
  await assert.rejects(admitRehearsalProducer(JSON.stringify(recoveryContext),recoveryRequest,
    {...recoveryReader,qualifyArchive:async()=>changed},0),/proof differs/)
}
await assert.rejects(admitRehearsalProducer(JSON.stringify(recoveryContext),recoveryRequest,
  reader(true,promotion),0),/exact observer producer/)
for (const changed of [{...promotion,status:"completed",conclusion:"failure"},
  {...promotion,path:".github/workflows/consumer-canary.yml"},{...promotion,run_attempt:3}]) {
  await assert.rejects(admitRehearsalProducer(JSON.stringify(recoveryContext),recoveryRequest,
    {...recoveryReader,run:async()=>changed},0),/parent is not live and trusted/)
}

const producerRequest = { runId: context.parent_run_id, attempt: "1", sourceRevision: V2_RELEASE, harnCliRun: "" }
const liveProducer = releaseRun({ id: Number(context.parent_run_id), run_attempt: 1, status: "in_progress", conclusion: null })
assert.deepEqual(await admitRehearsalProducer(JSON.stringify(context), producerRequest, reader(false, liveProducer), 0),
  { runId: context.parent_run_id, attempt: "1" })
// A rerun can read stale for seconds; a later read of the live attempt admits it.
const lagging = [releaseRun({ id: liveProducer.id, run_attempt: 0, status: "queued", conclusion: null }), liveProducer]
assert.deepEqual(await admitRehearsalProducer(JSON.stringify(context), producerRequest,
  { run: async () => lagging.shift() ?? liveProducer }, 0), { runId: context.parent_run_id, attempt: "1" })
// A running attempt can keep reporting queued or waiting (attempt 7 of the 0.10.174 candidate did); that is still live.
for (const status of ACTIONS_ACTIVE_RUN_STATUSES) {
  assert.deepEqual(await admitRehearsalProducer(JSON.stringify(context), producerRequest,
    reader(false, { ...liveProducer, status }), 0), { runId: context.parent_run_id, attempt: "1" })
}
assert.equal(await admitRehearsalProducer("", { ...producerRequest, runId: "", attempt: "" }, reader(false, {})), null,
  "ordinary observer checks must not need a release producer")
for (const request of [
  { ...producerRequest, attempt: "" },
  { ...producerRequest, runId: "123" },
  { ...producerRequest, attempt: "2" },
  { ...producerRequest, sourceRevision: OTHER },
  { ...producerRequest, harnCliRun: producerRequest.runId },
]) {
  await assert.rejects(admitRehearsalProducer(JSON.stringify(context), request, reader(false, liveProducer), 0),
    /exact observer producer/)
}
await assert.rejects(admitRehearsalProducer(JSON.stringify(context), producerRequest,
  reader(false, { ...liveProducer, status: "mystery" }), 0), /live current attempt/, "an unknown status is not live")
// The manifest admission applies the same rule from its own copy of the vocabulary.
const manifestRule = (run: object) => {
  const probe = spawnSync("python3", ["-I", "-c", [
    "import importlib.util,json,sys",
    "spec=importlib.util.spec_from_file_location('m',sys.argv[1]);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)",
    "print(json.dumps([list(m.ACTIVE_RUN_STATUSES), m.producer_has_measured_state(json.loads(sys.argv[2]))]))",
  ].join("\n"), path.join(root, "scripts/lib/harn-candidate-manifest.py"), JSON.stringify(run)], { encoding: "utf8" })
  assert.equal(probe.status, 0, probe.stderr)
  return JSON.parse(probe.stdout) as [string[], boolean]
}
assert.deepEqual(manifestRule({})[0], [...ACTIONS_ACTIVE_RUN_STATUSES], "manifest vocabulary matches the owner")
for (const status of ACTIONS_ACTIVE_RUN_STATUSES) {
  assert.equal(manifestRule({ status, conclusion: null })[1], true, `manifest admits a ${status} producer`)
}
assert.equal(manifestRule({ status: "mystery", conclusion: null })[1], false)
assert.equal(manifestRule({ status: "completed", conclusion: "failure" })[1], true)
assert.equal(manifestRule({ status: "completed", conclusion: "cancelled" })[1], false)
for (const run of [
  { ...liveProducer, path: ".github/workflows/consumer-canary.yml" },
  { ...liveProducer, run_attempt: 2 },
  { ...liveProducer, status: "completed", conclusion: "failure" },
]) {
  await assert.rejects(admitRehearsalProducer(JSON.stringify(context), producerRequest, reader(false, run), 0),
    /live current attempt.*last saw attempt=\d+ status=\w+ conclusion=\w+ event=\w+ branch=\S+ path=\S+/)
}

console.log("harn-observer-source: trust rule, workflow wiring and the #10116 handshake replay hold")
process.exit(0)
