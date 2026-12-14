#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Falsifiers for the pre-tag candidate leg verdict.
//
// THE case this file exists for is the missing receipt. The leg is `if:`-gated
// on a candidate revision, and a skipped GitHub job is coloured like a success.
// If the aggregate did not refuse a missing receipt, the gate would report a
// candidate as proven while never having compiled it — which is the same class
// of failure the gate was built to catch, moved one level up. So the first
// assertion below is the negative control, run against the shipped script's
// real exit code rather than against a re-implementation of its logic.

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

import {
  CANDIDATE_LEGS,
  gauntletMeasuredBinary,
  gauntletReceipt,
  judgeCandidateLeg,
  linkedSuiteReceipt,
  parseCandidateLegReceipt,
} from "../lib/pretag-candidate-leg.ts"

const CHECKER = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
  "check-pretag-candidate-leg.ts",
)
const SHA = "909b4da22e3b4db346bdd8908604d6b3d90c8a07"

const [LINKED, GAUNTLET] = CANDIDATE_LEGS

function gauntletReceiptText(overrides: Record<string, unknown> = {}): string {
  return JSON.stringify({ revision: SHA, suite: "first-run-gauntlet", testsRun: 5, ...overrides })
}

// Each case below varies the harn-linked leg and holds the gauntlet leg proven,
// unless it says otherwise, so a refusal is attributable to the leg under test.
function run(env: Record<string, string>): { code: number; out: string } {
  const result = spawnSync(
    process.execPath,
    ["--experimental-strip-types", "--no-warnings", CHECKER],
    {
      encoding: "utf8",
      env: {
        ...process.env,
        PRETAG_GAUNTLET_LEG_RESULT: "success",
        PRETAG_GAUNTLET_LEG_RECEIPT: gauntletReceiptText(),
        ...env,
      },
    },
  )
  return { code: result.status ?? 1, out: `${result.stdout}${result.stderr}` }
}

function receipt(overrides: Record<string, unknown> = {}): string {
  return JSON.stringify({ revision: SHA, suite: "harn-linked", testsRun: 412,
    observation: { outcome: "passed", producerExitCode: 0, logExitCode: 0 }, ...overrides })
}

// Exercise the reached decision's actual output path, including failures that
// must leave it absent. The observer cannot infer proof from a green job alone.
{
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "pretag-product-decision-"))
  try {
    for (const [index, env] of [
      { PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: receipt() },
      { PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "skipped", PRETAG_LEG_RECEIPT: "" },
      { PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: "" },
      { PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt() },
      { PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: "{}" },
      { PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: receipt({ testsRun: 0 }) },
      { PRETAG_SOURCE_REVISION: "", PRETAG_LEG_RESULT: "skipped", PRETAG_LEG_RECEIPT: "" },
    ].entries()) {
      const output = path.join(directory, `${index}.output`)
      const acknowledgment = path.join(directory, `${index}.ack`)
      const result = run({ ...env, PRODUCT_DECISION_FILE: output, GITHUB_OUTPUT: acknowledgment })
      if (index === 0) {
        assert.equal(result.code, 0)
        assert.equal(fs.readFileSync(output, "utf8"), `${JSON.stringify({
          source_revision: SHA, verdict: "pass", owed: CANDIDATE_LEGS.length,
          proven: CANDIDATE_LEGS.length, pending: 0, failed: 0, failed_suites: [],
        })}\n`)
        assert.equal(fs.statSync(output).mode & 0o777, 0o600)
        assert.equal(fs.readFileSync(acknowledgment, "utf8"), "product_written=true\n")
        const refusedAcknowledgment = path.join(directory, "collision.ack")
        const repeated = run({ ...env, PRODUCT_DECISION_FILE: output, GITHUB_OUTPUT: refusedAcknowledgment })
        assert.equal(repeated.code, 1, "a second producer must not borrow or overwrite a previous decision")
        assert.equal(fs.existsSync(refusedAcknowledgment), false, "a stale file must not arm terminal recording")
      } else {
        assert.equal(fs.existsSync(output), false, `case ${index} must not fabricate product proof`)
        assert.equal(fs.existsSync(acknowledgment), false)
      }
    }
  } finally {
    fs.rmSync(directory, { recursive: true })
  }
}
console.log("ok - only the reached, fully proven candidate emits product evidence")

// The canonical judge must fire on the source-qualified suite failure before
// negative evidence exists. Setup, skipped and log-writer failures stay absent.
{
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "pretag-product-failure-"))
  try {
    const failure = { outcome: "failed", producerExitCode: 101, logExitCode: 0 }
    const cases: Record<string, string>[] = [
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt({ observation: failure }) },
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: "" },
      { PRETAG_LEG_RESULT: "skipped", PRETAG_LEG_RECEIPT: receipt({ observation: failure }) },
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt({ revision: "b".repeat(40), observation: failure }) },
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt({ testsRun: 0, observation: failure }) },
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt({ suite: "foreign", observation: failure }) },
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt({ observation: { ...failure, producerExitCode: 0, logExitCode: 1 } }) },
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt({ observation: { ...failure, logExitCode: 1 } }) },
      { PRETAG_LEG_RESULT: "failure", PRETAG_LEG_RECEIPT: receipt({ observation: failure }), PRETAG_GAUNTLET_LEG_RESULT: "skipped", PRETAG_GAUNTLET_LEG_RECEIPT: "" },
    ]
    for (const [index, env] of cases.entries()) {
      const output = path.join(directory, `${index}.output`)
      const acknowledgment = path.join(directory, `${index}.ack`)
      const result = run({ PRETAG_SOURCE_REVISION: SHA, ...env, PRODUCT_DECISION_FILE: output, GITHUB_OUTPUT: acknowledgment })
      assert.equal(result.code, 1)
      if (index === 0) {
        assert.equal(fs.readFileSync(output, "utf8"), `${JSON.stringify({
          source_revision: SHA, verdict: "fail", owed: CANDIDATE_LEGS.length,
          proven: CANDIDATE_LEGS.length - 1, pending: 0, failed: 1, failed_suites: ["harn-linked"],
        })}\n`)
        assert.equal(fs.readFileSync(acknowledgment, "utf8"), "product_written=true\n")
      } else {
        assert.equal(fs.existsSync(output), false, `case ${index} must remain unmeasured`)
        assert.equal(fs.existsSync(acknowledgment), false)
      }
    }
  } finally { fs.rmSync(directory, { recursive: true }) }
}

// --- THE negative control: the aggregate must fail on a missing receipt ------
{
  const skipped = run({
    PRETAG_SOURCE_REVISION: SHA,
    PRETAG_LEG_RESULT: "skipped",
    PRETAG_LEG_RECEIPT: "",
  })
  assert.equal(skipped.code, 1, "a skipped leg on a candidate must NOT report green")
  assert.match(skipped.out, /DID NOT RUN/)

  // Same hole, one step subtler: the job says success but wrote no receipt,
  // which is what an `if:` that silently short-circuits the work looks like.
  const hollow = run({
    PRETAG_SOURCE_REVISION: SHA,
    PRETAG_LEG_RESULT: "success",
    PRETAG_LEG_RECEIPT: "",
  })
  assert.equal(hollow.code, 1, "a successful leg that left no receipt must not pass")
  assert.match(hollow.out, /left no receipt/)
}
console.log("ok - a candidate with no leg receipt is refused, skipped or 'successful'")

// --- the leg must have built the CANDIDATE, not the published pin ------------
{
  const wrong = run({
    PRETAG_SOURCE_REVISION: SHA,
    PRETAG_LEG_RESULT: "success",
    PRETAG_LEG_RECEIPT: receipt({ revision: "818ccb0e51ce69ebac74ee018057cac14f61f25e" }),
  })
  assert.equal(wrong.code, 1)
  assert.match(wrong.out, /proves nothing about the candidate/)
}
console.log("ok - a leg that ran against a different revision is refused")

// --- compiling is not running ------------------------------------------------
{
  const compiled = run({
    PRETAG_SOURCE_REVISION: SHA,
    PRETAG_LEG_RESULT: "success",
    PRETAG_LEG_RECEIPT: receipt({ testsRun: 0 }),
  })
  assert.equal(compiled.code, 1)
  assert.match(compiled.out, /0 tests run/)
}
console.log("ok - a receipt reporting zero tests is refused")

// --- a red leg is a red gate -------------------------------------------------
{
  const failed = run({
    PRETAG_SOURCE_REVISION: SHA,
    PRETAG_LEG_RESULT: "failure",
    PRETAG_LEG_RECEIPT: receipt(),
  })
  assert.equal(failed.code, 1)
  assert.match(failed.out, /ended 'failure'/)
}
console.log("ok - a failing leg refuses the candidate")

{
  const deleted = run({
    PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success",
    PRETAG_LEG_RECEIPT: receipt({ observation: undefined }),
  })
  assert.equal(deleted.code, 1, "deleting the new producer authority must never restore qualification")
  assert.match(deleted.out, /left no producer observation/)
}
console.log("ok - deleting the linked producer observation refuses an otherwise successful receipt")

// --- the passing shape, or the gate is a rewrite order -----------------------
{
  const proven = run({
    PRETAG_SOURCE_REVISION: SHA,
    PRETAG_LEG_RESULT: "success",
    PRETAG_LEG_RECEIPT: receipt(),
  })
  assert.equal(proven.code, 0, proven.out)
  assert.match(proven.out, /cleared this repository's harn-linked suite/)
  // The shape must stay visible: "owed and proven" cannot read the same as
  // "not owed", or a reader cannot tell the gate ran at all.
  assert.match(proven.out, /tests=412/)
}
console.log("ok - a proven candidate passes and says what it proved")

// --- the nightly path owes nothing, and says so ------------------------------
{
  const nightly = run({
    PRETAG_SOURCE_REVISION: "",
    PRETAG_LEG_RESULT: "skipped",
    PRETAG_LEG_RECEIPT: "",
    PRETAG_GAUNTLET_LEG_RESULT: "skipped",
    PRETAG_GAUNTLET_LEG_RECEIPT: "",
  })
  assert.equal(nightly.code, 0, nightly.out)
  assert.match(nightly.out, /harn-linked leg was not owed/)
  assert.match(nightly.out, /first-run-gauntlet leg was not owed/)
}
console.log("ok - a published-pin rehearsal is unaffected and says the leg was not owed")

// --- a malformed receipt is neither absent nor fine --------------------------
{
  for (const bad of ["{", "[]", '{"revision":"x"}', '{"revision":"x","suite":"y"}']) {
    const malformed = run({
      PRETAG_SOURCE_REVISION: SHA,
      PRETAG_LEG_RESULT: "success",
      PRETAG_LEG_RECEIPT: bad,
    })
    assert.equal(malformed.code, 1, `malformed receipt ${bad} must be refused`)
  }
  assert.throws(() => parseCandidateLegReceipt("nope"))
  assert.equal(parseCandidateLegReceipt("  "), undefined)
}
console.log("ok - a malformed receipt is refused rather than rounded to absent")

// --- the module agrees with the script ---------------------------------------
{
  assert.deepEqual(judgeCandidateLeg({ leg: LINKED, sourceRevision: "", legResult: "skipped" }), {
    errors: [],
    owed: false,
    reachedFailure: false,
  })
  const owed = judgeCandidateLeg({ leg: LINKED, sourceRevision: SHA, legResult: "skipped" })
  assert.equal(owed.owed, true)
  assert.equal(owed.errors.length, 2, "a skipped leg is both receiptless and unsuccessful")
}
console.log("ok - the module reports owed separately from clean")

// --- the gauntlet leg is owed as strictly as the harn-linked leg -------------
// The first-run gauntlet is the leg that would have refused v0.10.140 (#8986).
// With the harn-linked leg proven, every way the gauntlet leg can fail to
// prove the candidate must still refuse it.
{
  const proven = { PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: receipt() }
  const skipped = run({ ...proven, PRETAG_GAUNTLET_LEG_RESULT: "skipped", PRETAG_GAUNTLET_LEG_RECEIPT: "" })
  assert.equal(skipped.code, 1, "a skipped gauntlet leg on a candidate must NOT report green")
  assert.match(skipped.out, /first-run-gauntlet leg left no receipt/)
  assert.match(skipped.out, /cleared this repository's harn-linked suite/,
    "the proven leg still says what it proved beside the refused one")

  const red = run({ ...proven, PRETAG_GAUNTLET_LEG_RESULT: "failure" })
  assert.equal(red.code, 1)
  assert.match(red.out, /first-run-gauntlet leg ended 'failure'/)

  // One leg's receipt cannot stand in for another's: a harn-linked receipt in
  // the gauntlet slot names the right revision and a positive count.
  const swapped = run({ ...proven, PRETAG_GAUNTLET_LEG_RECEIPT: receipt() })
  assert.equal(swapped.code, 1)
  assert.match(swapped.out, /names the 'harn-linked' suite/)

  const empty = run({ ...proven, PRETAG_GAUNTLET_LEG_RECEIPT: gauntletReceiptText({ testsRun: 0 }) })
  assert.equal(empty.code, 1)
  assert.match(empty.out, /reported 0 stages run/)

  const both = run(proven)
  assert.equal(both.code, 0, both.out)
  assert.match(both.out, /cleared this repository's first-run-gauntlet suite/)
  assert.match(both.out, /stages=5/)
  assert.equal(GAUNTLET.suite, "first-run-gauntlet")
}
console.log("ok - a candidate the first-run gauntlet leg did not prove is refused")

// --- the gauntlet receipt is measured, not echoed ----------------------------
{
  const report = (binary: string, status = "passed") =>
    JSON.stringify({
      stages: [
        { id: "harn_binary", status, facts: { harn_binary_path: binary } },
        { id: "runtime_projection", status: "passed", facts: {} },
        { id: "credential_grant", status: "skipped", facts: {} },
        { id: "session_new", status: "passed", facts: {} },
        { id: "first_turn", status: "passed", facts: {} },
        { id: "typed_failure_surfacing", status: "passed", facts: {} },
      ],
    })
  const text = `a stray warning line\n${report("/bundle/bin/harn")}\n`
  assert.equal(gauntletMeasuredBinary(text), "/bundle/bin/harn")
  assert.deepEqual(
    gauntletReceipt({ reportText: text, bundledRevision: `${SHA}\n`, bundledDigest: "aa", measuredDigest: "aa" }),
    { revision: SHA, suite: "first-run-gauntlet", testsRun: 5 },
  )
  // The run resolved some other runtime, e.g. a stale ~/.cargo/bin/harn.
  assert.throws(
    () => gauntletReceipt({ reportText: text, bundledRevision: SHA, bundledDigest: "aa", measuredDigest: "bb" }),
    /other than the candidate bundle/,
  )
  // A bundle installed from a release asset carries no source revision.
  assert.throws(
    () => gauntletReceipt({ reportText: text, bundledRevision: "", bundledDigest: "aa", measuredDigest: "aa" }),
    /no source revision/,
  )
  assert.throws(() => gauntletMeasuredBinary(report("/bundle/bin/harn", "failed")), /no passing harn_binary/)
  assert.throws(() => gauntletMeasuredBinary("{}"), /no stages array/)
}
console.log("ok - the gauntlet receipt is tied to the binary the gauntlet ran")

// Execute the workflow's real pipeline capture with a controlled cargo child,
// then its receipt writer and the shipped gate. No compiler is needed to prove
// that tee's success cannot replace the producer's failure.
{
  const root = path.resolve(path.dirname(CHECKER), "..")
  const workflow = fs.readFileSync(path.join(root, ".github/workflows/harn-repin-rehearsal.yml"), "utf8")
  const jobs = workflow.split(/^  candidate-harn-linked:$/m)
  assert.equal(jobs.length, 2, "the linked candidate job boundary must exist exactly once")
  const following = jobs[1].split(/^  candidate-first-run-gauntlet:$/m)
  assert.equal(following.length, 2, "the following gauntlet boundary must exist exactly once")
  const job = following[0]
  // This check runs in the Node-only CI lane without node_modules. Extract
  // these two literal shell blocks, not a second workflow-policy parser.
  const step = (name: string): string => {
    const blocks = job.split(`\n      - name: ${name}\n`)
    assert.equal(blocks.length, 2, `the actual ${name} step must exist exactly once in this job`)
    return blocks[1].split("\n      - name:")[0]
  }
  const suiteStep = step("Run the harn-linked TUI suite against the candidate")
  const recording = step("Record the linked candidate outcome")
  const shell = (block: string): string => {
    const scripts = block.split("\n        run: |\n")
    assert.equal(scripts.length, 2, "the actual step must contain exactly one literal shell script")
    return scripts[1].replace(/^          /gm, "")
  }
  const suite = shell(suiteStep)
  assert.match(recording, /^        if: always\(\)$/m)
  assert.equal([...suiteStep.matchAll(/^        id: suite$/gm)].length, 1)
  assert.equal([...recording.matchAll(/^        id: receipt$/gm)].length, 1)
  assert.equal([...job.matchAll(/^      receipt: \$\{\{ steps\.receipt\.outputs\.receipt \}\}$/gm)].length, 1)
  const receiptPath = recording.match(/^          CANDIDATE_LINKED_RECEIPT_DIR: (.+)$/m)?.[1]
  assert.ok(receiptPath)
  assert.match(receiptPath, /github.run_id.*github.run_attempt/)
  assert.equal(suiteStep.match(/^          CANDIDATE_LINKED_RECEIPT_DIR: (.+)$/m)?.[1], receiptPath)
  const start = suite.indexOf("set +e\n")
  const end = suite.indexOf("if grep -Eq", start)
  assert.ok(start >= 0 && end > start, "the real workflow must expose its producer capture")
  const capture = suite.slice(start, end)
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "burin-candidate-receipt-"))
  try {
    for (const [index, { code, revision }] of [
      { code: 101, revision: SHA },
      { code: 0, revision: SHA },
      { code: 0, revision: SHA.toUpperCase() },
    ].entries()) {
      const receiptDirectory = path.join(directory, String(index))
      fs.mkdirSync(receiptDirectory)
      const env = {
        ...process.env, REVISION: revision, CANDIDATE_LINKED_RECEIPT_DIR: receiptDirectory,
        SUITE_RESULT: code === 0 ? "success" : "failure",
        OPTIONAL_LIVE_PROBES_UNMEASURED: "[]", GITHUB_OUTPUT: path.join(receiptDirectory, "output"),
      }
      const captureScript = path.join(receiptDirectory, "capture.sh")
      fs.writeFileSync(captureScript, `set -euo pipefail
log="$CANDIDATE_LINKED_RECEIPT_DIR/candidate-harn-linked.log"
selection=()
cargo() {
  if [ ${code} -ne 0 ]; then
    printf 'test result: FAILED. 20 passed; 1 failed; 0 ignored;\\n'
  elif [ "$3" = burin-tui-engine ]; then
    printf 'test result: ok. 7 passed; 0 failed; 0 ignored;\\n'
  else
    printf 'test result: ok. 14 passed; 0 failed; 0 ignored;\\n'
  fi
  return ${code}
}
${capture}`)
      const child = spawnSync("bash", [captureScript], { encoding: "utf8", env })
      assert.equal(child.status, code, `${child.stdout}${child.stderr}`)
      const producer = JSON.parse(fs.readFileSync(path.join(receiptDirectory, "candidate-harn-linked-producer.json"), "utf8"))
      assert.deepEqual(producer, { revision, producerExitCode: code, logExitCode: 0 })
      const writerScript = path.join(receiptDirectory, "writer.sh")
      fs.writeFileSync(writerScript, shell(recording))
      const writer = spawnSync("bash", [writerScript], { cwd: root, env, encoding: "utf8" })
      assert.equal(writer.status, 0, `${writer.stdout}${writer.stderr}`)
      const written = JSON.parse(fs.readFileSync(path.join(receiptDirectory, "candidate-harn-linked-receipt.json"), "utf8"))
      assert.equal(written.revision, SHA, "the writer must emit the canonical candidate identity")
      assert.equal(written.testsRun, 21)
      assert.equal(written.observation.outcome, code === 0 ? "passed" : "failed")
      const verdict = run({ PRETAG_SOURCE_REVISION: revision, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: JSON.stringify(written) })
      assert.equal(verdict.code, code === 0 ? 0 : 1, verdict.out)
      if (code !== 0) assert.match(verdict.out, /observation is 'failed', exit=101, logExit=0/)
    }
  } finally {
    fs.rmSync(directory, { recursive: true, force: true })
  }
}
console.log("ok - the actual workflow preserves producer failure and canonicalizes uppercase candidates through writer and gate")

{
  const input = {
    revision: SHA, stepResult: "success", producerText: "", logText: "test result: ok. 21 passed; 0 failed;\n",
    optionalLiveProbesUnmeasured: [],
  }
  for (const [stepResult, outcome] of [["success", "unmeasured"], ["failure", "unmeasured"], ["cancelled", "cancelled"], ["skipped", "skipped"]]) {
    const written = linkedSuiteReceipt({ ...input, stepResult })
    assert.equal(written.observation!.outcome, outcome)
    assert.equal(written.testsRun, 0, "a log without producer completion cannot supply execution credit")
    assert.equal(run({ PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: JSON.stringify(written) }).code, 1)
  }
  for (const producer of ["{", "[]", JSON.stringify({ revision: SHA, producerExitCode: 0 }), JSON.stringify({ revision: "other", producerExitCode: 0, logExitCode: 0 }), JSON.stringify({ revision: "A".repeat(40), producerExitCode: 0, logExitCode: 0 })]) {
    assert.throws(() => linkedSuiteReceipt({ ...input, producerText: producer }))
  }
  for (const revision of ["", "a".repeat(39), "g".repeat(40), `${SHA} `]) {
    assert.throws(() => linkedSuiteReceipt({ ...input, revision }), /exact source revision/)
  }
  assert.throws(() => linkedSuiteReceipt({ ...input, stepResult: "" }))
  assert.throws(() => linkedSuiteReceipt({ ...input, optionalLiveProbesUnmeasured: undefined }))
  const logFailure = linkedSuiteReceipt({ ...input, producerText: JSON.stringify({ revision: SHA, producerExitCode: 0, logExitCode: 1 }) })
  assert.equal(logFailure.observation!.outcome, "failed")
  assert.equal(run({ PRETAG_SOURCE_REVISION: SHA, PRETAG_LEG_RESULT: "success", PRETAG_LEG_RECEIPT: JSON.stringify(logFailure) }).code, 1)
  for (const observation of [{ outcome: "passed" }, { outcome: "passed", producerExitCode: 101, logExitCode: 0 }, { outcome: "failed", producerExitCode: null, logExitCode: null }]) {
    assert.throws(() => parseCandidateLegReceipt(receipt({ observation })))
  }
}
console.log("ok - missing, partial, cancelled, skipped and malformed producer observations cannot authorize publication")

console.log("all check-pretag-candidate-leg cases passed")
