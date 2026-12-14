#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import assert from "node:assert/strict"
import { spawn, spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { applyDerivedBudgets, createDescendantSampler, parseArgs, partitionJobs, type Job, type ProcessIdentity } from "../run-parallel-checks.ts"
import { resolveChildShardWeights } from "../lib/ci-step-budget-registry.ts"
import { resolveJobLauncher } from "../lib/process-custody.ts"
import { readCpuCapacity } from "../lib/cpu-capacity.ts"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const checksScript = path.join(repoRoot, "scripts", "run-parallel-checks.ts")
const processObserver = path.join(repoRoot, "scripts", "lib", "parallel-check-processes.py")

function runChecks(
  args: string[],
  env: Record<string, string> = {},
): { status: number | null; stdout: string; stderr: string } {
  const isolatedEnv = { ...process.env }
  delete isolatedEnv.HARN_TEST_JOBS
  delete isolatedEnv.PARALLEL_CHECKS_HARN_TEST_JOBS_DERIVED
  // An ambient state directory would make the isolation cases below vacuous:
  // every job would report the operator's path and the test would pass without
  // the derivation it exists to check.
  delete isolatedEnv.HARN_STATE_DIR
  delete isolatedEnv.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
  const result = spawnSync(
    process.execPath,
    ["--experimental-strip-types", "--no-warnings", checksScript, ...args],
    {
      cwd: repoRoot,
      encoding: "utf8",
      // GITHUB_ACTIONS surfaces the ::notice::/::error:: annotations; a short
      // kill grace keeps the SIGTERM->SIGKILL escalation off the test clock.
      // The capacity cases below supply their own parent budget when needed;
      // inheriting the outer test aggregate's divided budget would make this
      // unit test judge the caller instead of the runner it spawned.
      env: {
        ...isolatedEnv,
        GITHUB_ACTIONS: "true",
        PARALLEL_CHECKS_KILL_GRACE_MS: "500",
        ...env,
      },
      timeout: 10_000,
    },
  )
  if (result.error) {
    throw result.error
  }
  return { status: result.status, stdout: result.stdout, stderr: result.stderr }
}

function nodeInline(source: string): string {
  const oneLine = source
    .trim()
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean)
    .join(";")
  return `${JSON.stringify(process.execPath)} -e ${JSON.stringify(oneLine)}`
}

// Child readiness is a publication event. A reader that sees the final path
// must see the whole record, including the PID it may need to clean up.
const publishReadySource = `
function publishReady(file, record) {
  const pending = file + ".pending-" + process.pid
  fs.writeFileSync(pending, JSON.stringify(record))
  fs.renameSync(pending, file)
}
`

// #8853: both termination cases below asserted the runner's exit code alone.
// That code is 143 when settlement completed inside the runner's watchdog
// window and 1 when it did not, so on a loaded machine a group reaped one
// poll late reads exactly like a leaked descendant. The runner now reports a
// settlement failure only when its liveness probe names a survivor, which
// makes 143 the requirement rather than the faster of two orderings. These
// cases capture its diagnostics so a red names the pid the runner saw instead
// of leaving the reader with a number.
function collectStderr(child: ReturnType<typeof spawn>): () => string {
  let text = ""
  child.stderr?.setEncoding("utf8")
  child.stderr?.on("data", (chunk: string) => {
    text += chunk
  })
  return () => text
}

async function assertFailedReportDrains(): Promise<void> {
  const payload = `payload:${"x".repeat(1024 * 1024)}\n`
  const runner = spawn(
    process.execPath,
    [
      "--experimental-strip-types", "--no-warnings", checksScript,
      "--job", "failed-output",
      nodeInline('process.stdout.write("payload:" + "x".repeat(1024 * 1024) + "\\n"); process.exitCode = 7'),
    ],
    { cwd: repoRoot, stdio: ["ignore", "pipe", "pipe"] },
  )
  const closed = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(
    (resolve, reject) => {
      runner.once("error", reject)
      runner.once("close", (code, signal) => resolve({ code, signal }))
    },
  )
  let stdout = ""
  let stderr = ""
  runner.stdout.setEncoding("utf8")
  runner.stdout.on("data", (chunk: string) => { stdout += chunk })
  // Hold the output pipe until the failure-report event. This creates real
  // backpressure without a timing sleep; forced exit loses buffered output.
  runner.stdout.pause()
  runner.stderr.setEncoding("utf8")
  runner.stderr.on("data", (chunk: string) => {
    stderr += chunk
    if (stderr.includes("failed jobs:")) runner.stdout.resume()
  })
  runner.once("exit", () => runner.stdout.resume())
  assert.deepEqual(await closed, { code: 1, signal: null })
  assert.ok(stdout.includes(payload), "failed-job stdout was truncated")
  assert.match(stdout, /check timings: failed-output=failed:/)
  assert.ok(stderr.includes(payload), "failed-job diagnostic tail was truncated")
}

// Polls for a condition the child produces asynchronously. Returns undefined
// when it never appears, so a caller can refuse a case that would otherwise
// pass by measuring nothing.
async function waitFor<T>(read: () => T | undefined, timeoutMs = 5_000): Promise<T | undefined> {
  const deadline = Date.now() + timeoutMs
  for (;;) {
    const value = read()
    if (value !== undefined) {
      return value
    }
    if (Date.now() > deadline) {
      return undefined
    }
    await new Promise((resolve) => setTimeout(resolve, 20))
  }
}

// A child publishes readiness with `fs.writeFileSync`, which creates the file
// before it writes the body, so a poll can land on an empty or partial file.
// That is "not ready yet", the same answer as a missing file, never a parse
// error that fails the case (#9342).
function readPublishedJson(file: string): any | undefined {
  try {
    return JSON.parse(fs.readFileSync(file, "utf8"))
  } catch {
    return undefined
  }
}

/**
 * Both ends of the group ignore SIGTERM, so cleanup spends its graces in
 * sequence rather than finishing early (bc#8912).
 *
 * The settlement watchdog supervises three bounded waits: the leader's group
 * until its kill timer, then the escaped descendant's SIGTERM grace, then its
 * SIGKILL grace. A watchdog budgeted below that sum decides before the work it
 * supervises can finish, and the runner exits with the descendant alive. This
 * case makes the first two graces run in full, which is the shape main went
 * red on, and asserts containment anyway.
 */
async function assertStubbornGroupOutlastsItsGraces(workdir: string): Promise<void> {
  const tmp = fs.mkdtempSync(path.join(workdir, "stubborn-graces-"))
  const ready = path.join(tmp, "ready.json")
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    TMPDIR: tmp,
    PARALLEL_CHECKS_KILL_GRACE_MS: "300",
  }
  delete env.HARN_STATE_DIR
  delete env.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
  const descendantSource = `
const fs = require("node:fs")
process.on("SIGTERM", () => {})
${publishReadySource}
publishReady(${JSON.stringify(ready)}, {pid: process.pid})
setInterval(() => {}, 20)
`
  const parentJob = nodeInline(`
const {spawn} = require("node:child_process")
spawn(process.execPath, ["-e", ${JSON.stringify(descendantSource)}], {stdio: "ignore"})
process.on("SIGTERM", () => {})
setInterval(() => {}, 20)
`)
  const runner = spawn(
    process.execPath,
    [
      "--experimental-strip-types",
      "--no-warnings",
      checksScript,
      "--max-concurrency",
      "1",
      "--job",
      "stubborn-parent-and-descendant",
      parentJob,
      // Two Node boots (the job, then its descendant) must finish before the
      // group is killed, or the descendant dies before it can report ready.
      // At a 0.3 s budget that only held while a synchronous `ps` delayed
      // the runner's timers (bc#8981); 2 s is headroom for a loaded host.
      "--timeout",
      "2",
    ],
    { cwd: repoRoot, env, stdio: ["ignore", "ignore", "pipe"] },
  )
  const runnerStderr = collectStderr(runner)
  let descendantPid: number | undefined
  try {
    const seen = await waitFor(() => {
      if (!fs.existsSync(ready)) {
        return undefined
      }
      return readPublishedJson(ready) as { pid: number }
    })
    assert.ok(seen, "the stubborn descendant never reported readiness")
    descendantPid = seen.pid
    await new Promise<void>(resolve => runner.once("exit", () => resolve()))
    assert.throws(
      () => process.kill(descendantPid!, 0),
      (error: NodeJS.ErrnoException) => error.code === "ESRCH",
      "a group whose leader and descendant both ignore SIGTERM must still settle " +
        `before the runner exits; runner stderr: ${runnerStderr()}`,
    )
  } finally {
    if (descendantPid !== undefined) {
      try {
        process.kill(descendantPid, "SIGKILL")
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ESRCH") {
          throw error
        }
      }
    }
    fs.rmSync(tmp, { recursive: true, force: true })
  }
}

async function assertUnsuccessfulGroupSettles(
  workdir: string,
  outcome: "timed-out" | "failed",
  failFast: boolean,
): Promise<void> {
  const mode = failFast ? "fail-fast" : "continue"
  const timeoutTmp = fs.mkdtempSync(path.join(workdir, `${outcome}-descendant-${mode}-`))
  const timeoutReady = path.join(timeoutTmp, "ready.json")
  const followingMarker = path.join(timeoutTmp, "following-started")
  const timeoutEnv: NodeJS.ProcessEnv = {
    ...process.env,
    TMPDIR: timeoutTmp,
    PARALLEL_CHECKS_KILL_GRACE_MS: "300",
  }
  delete timeoutEnv.HARN_STATE_DIR
  delete timeoutEnv.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
  const timeoutWriterSource = `
const fs = require("node:fs")
const path = require("node:path")
const state = process.env.HARN_STATE_DIR
process.on("SIGTERM", () => {})
${publishReadySource}
publishReady(${JSON.stringify(timeoutReady)}, {pid: process.pid, state})
setInterval(() => {
  fs.mkdirSync(state, {recursive: true})
  fs.writeFileSync(path.join(state, "late-write"), "still alive")
}, 20)
`
  const timeoutParentJob = nodeInline(`
const {spawn} = require("node:child_process")
const fs = require("node:fs")
spawn(process.execPath, ["-e", ${JSON.stringify(timeoutWriterSource)}], {stdio: "ignore"})
if (${JSON.stringify(outcome)} === "timed-out") {
  setInterval(() => {}, 20)
} else {
  const deadline = Date.now() + 5000
  while (!fs.existsSync(${JSON.stringify(timeoutReady)})) {
    if (Date.now() > deadline) process.exit(9)
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
  }
  process.exit(7)
}
`)
  const followingJob = nodeInline(`
require("node:fs").writeFileSync(${JSON.stringify(followingMarker)}, "started")
`)
  const timeoutRunner = spawn(
    process.execPath,
    [
      "--experimental-strip-types",
      "--no-warnings",
      checksScript,
      "--max-concurrency",
      "1",
      ...(failFast ? ["--fail-fast"] : []),
      "--job",
      `${outcome}-parent-with-descendant`,
      timeoutParentJob,
      // Headroom for two Node boots before the kill; see the stubborn case.
      ...(outcome === "timed-out" ? ["--timeout", "2"] : []),
      "--job",
      "following-job",
      followingJob,
    ],
    { cwd: repoRoot, env: timeoutEnv, stdio: ["ignore", "pipe", "pipe"] },
  )
  let stdout = ""
  timeoutRunner.stdout.setEncoding("utf8")
  timeoutRunner.stdout.on("data", (chunk: string) => {
    stdout += chunk
  })
  // The runner's own account of the settlement, kept for the assertions
  // below. Without it a containment failure in CI cannot be told apart from a
  // runner that named its survivors and one that saw nothing at all, which is
  // exactly the distinction bc#8912 turned on.
  const timeoutRunnerStderr = collectStderr(timeoutRunner)
  let timeoutPid: number | undefined
  let timeoutRoot: string | undefined
  try {
    const ready = await waitFor(() => {
      if (!fs.existsSync(timeoutReady)) {
        return undefined
      }
      return readPublishedJson(timeoutReady) as {
        pid: number
        state: string
      }
    })
    assert.ok(ready, `the ${mode} ${outcome} job's descendant never reported readiness`)
    timeoutPid = ready.pid
    timeoutRoot = path.dirname(ready.state)
    assert.equal(path.dirname(timeoutRoot), timeoutTmp)
    assert.match(path.basename(timeoutRoot), /^burin-parallel-checks-/)

    const exit = await new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(
      resolve => timeoutRunner.once("exit", (code, signal) => resolve({ code, signal })),
    )
    assert.deepEqual(exit, { code: 1, signal: null })
    assert.throws(
      () => process.kill(timeoutPid!, 0),
      (error: NodeJS.ErrnoException) => error.code === "ESRCH",
      `${mode} ${outcome} run exited before the triggering process group settled; ` +
        `runner stderr: ${timeoutRunnerStderr()}`,
    )
    assert.match(
      stdout,
      new RegExp(`${outcome}-parent-with-descendant=${outcome}:`),
      `group cleanup must not relabel the triggering ${outcome} job as a terminated sibling`,
    )
    assert.equal(
      fs.existsSync(followingMarker),
      !failFast,
      failFast
        ? "fail-fast admitted a queued job after cancellation"
        : `ordinary ${outcome} settlement stopped queue continuation`,
    )
  } finally {
    if (timeoutPid !== undefined) {
      try {
        process.kill(timeoutPid, "SIGKILL")
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ESRCH") {
          throw error
        }
      }
    }
    if (timeoutRoot !== undefined) {
      fs.rmSync(timeoutRoot, { recursive: true, force: true })
    }
  }
}

type QueueAdmissionReceipt = {
  schema: "burin.parallel-checks.queue-admission.v2"
  prior_group_pid: number
  prior_group_alive: boolean
  observed: number
  pending: number
  pending_pids: number[]
}

function preSettlementAdmissionMutant(workdir: string): string {
  const source = fs.readFileSync(checksScript, "utf8")
  const settlement = `          liveJob.terminate("cleanup")
          if (!(await awaitJobsSettlement([liveJob]))) {
            aborted = true
            live.delete(liveJob)
            await terminateAndSettle(live)
            process.exit(1)
          }`
  assert.equal(
    source.split(settlement).length,
    2,
    "negative control must remove exactly the completed-job admission gate",
  )
  const mutantRoot = fs.mkdtempSync(path.join(workdir, "pre-settlement-admission-mutant-"))
  const mutantScripts = path.join(mutantRoot, "scripts")
  fs.mkdirSync(mutantScripts)
  fs.symlinkSync(path.join(repoRoot, "scripts", "lib"), path.join(mutantScripts, "lib"), "dir")
  fs.symlinkSync(
    path.join(repoRoot, "scripts", "ci-check-verdict.ts"),
    path.join(mutantScripts, "ci-check-verdict.ts"),
  )
  const mutant = path.join(mutantScripts, "run-parallel-checks.ts")
  // Restore the actual pre-fix passing-job path: it neither initiated cleanup
  // nor awaited group settlement before admitting the next job. Keeping the
  // terminate call here would make the negative control race the KILL grace.
  fs.writeFileSync(mutant, source.replace(settlement, ""))
  // Invoke through a filesystem alias so this fixture also proves the runner
  // recognizes its real entry point when argv and import.meta.url use distinct
  // spellings (for example /tmp and /private/tmp on macOS).
  const invokedAlias = path.join(mutantRoot, "run-parallel-checks-alias.ts")
  fs.symlinkSync(mutant, invokedAlias)
  return invokedAlias
}

async function assertPassingGroupAdmissionReceipt(
  workdir: string,
  runnerScript: string,
  expectedAliveAtAdmission: boolean,
  detachDescendant = false,
  refuseCleanup = false,
  requireHeldZombie = false,
): Promise<void> {
  const passingTmp = fs.mkdtempSync(path.join(workdir, "passing-descendant-"))
  const descendantPidPath = path.join(passingTmp, "descendant-pid")
  const admissionReceiptPath = path.join(passingTmp, "admission.json")
  const descendantIdentityPath = path.join(passingTmp, "descendant-identity.json")
  const zombieControlPath = path.join(passingTmp, "held-zombie.json")
  const runnerEnv: NodeJS.ProcessEnv = {
    ...process.env,
    TMPDIR: passingTmp,
    PARALLEL_CHECKS_KILL_GRACE_MS: "100",
  }
  delete runnerEnv.HARN_STATE_DIR
  delete runnerEnv.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
  const signalAttempts = path.join(passingTmp, "signal-attempts")
  if (refuseCleanup) {
    // The real observer reads the kernel normally. Only its signal syscall is
    // replaced, for this one real descendant, to exercise a surviving cleanup.
    fs.writeFileSync(path.join(passingTmp, "sitecustomize.py"),
      `import os\nfrom pathlib import Path\n_original = os.kill\n` +
      `def refuse(pid, signum):\n` +
      `    try: target = int(Path(${JSON.stringify(descendantPidPath)}).read_text())\n` +
      `    except FileNotFoundError: return _original(pid, signum)\n` +
      `    if pid != target: return _original(pid, signum)\n` +
      `    with open(${JSON.stringify(signalAttempts)}, "a") as log: log.write(str(signum) + "\\n")\n` +
      `os.kill = refuse\n`)
    runnerEnv.PYTHONPATH = passingTmp
  }
  const descendantSource = `
process.on("SIGTERM", () => {})
if (typeof process.send !== "function") process.exit(8)
process.send({schema: "burin.parallel-checks.descendant-ready.v1", pid: process.pid})
setInterval(() => {}, 20)
`
  // The parent outlives one descendant sample before exiting, for the detached
  // case only. A detached descendant is reachable from the job leader only
  // while this parent still links the two; once this parent exits the
  // descendant is reparented and nothing connects it to the job. A parent that
  // exited immediately would make the case a measurement of the runner's
  // sample interval rather than of containment (bc#8568). Note that
  // `nodeInline` joins lines with semicolons, so no comment may appear inside
  // the source below.
  const passingParent = nodeInline(`
const {spawn, execFileSync} = require("node:child_process")
const fs = require("node:fs")
const child = spawn(process.execPath, ["-e", ${JSON.stringify(descendantSource)}], {stdio: ["ignore", "ignore", "ignore", "ipc"], detached: ${detachDescendant}})
child.once("message", message => {
  if (message?.schema !== "burin.parallel-checks.descendant-ready.v1" || message?.pid !== child.pid) process.exit(9)
  const identity = JSON.parse(execFileSync("python3", [${JSON.stringify(processObserver)}], {input: JSON.stringify({action: "identity", pid: child.pid}), encoding: "utf8"}))
  if (identity?.pid !== child.pid || identity.status === 5 || !Array.isArray(identity.birth)) process.exit(10)
  fs.writeFileSync(${JSON.stringify(descendantIdentityPath)}, JSON.stringify(identity))
  fs.writeFileSync(${JSON.stringify(descendantPidPath)}, String(message.pid))
  console.log(JSON.stringify(message))
  setTimeout(() => process.exit(0), ${detachDescendant ? 400 : 0})
})
`)
  const followingJob = nodeInline(`
const fs = require("node:fs")
const {execFileSync} = require("node:child_process")
const pid = Number(fs.readFileSync(${JSON.stringify(descendantPidPath)}, "utf8"))
const identity = JSON.parse(fs.readFileSync(${JSON.stringify(descendantIdentityPath)}, "utf8"))
if (identity?.pid !== pid) throw new Error("admission identity differs from the ready child")
const pending = JSON.parse(execFileSync("python3", [${JSON.stringify(processObserver)}], {input: JSON.stringify({action: "pending", processes: [identity]}), encoding: "utf8"}))
if (!Array.isArray(pending) || pending.length > 1 || pending.some(value => value !== pid)) throw new Error("invalid native pending census")
if (${requireHeldZombie}) {
  const current = JSON.parse(execFileSync("python3", [${JSON.stringify(processObserver)}], {input: JSON.stringify({action: "identity", pid}), encoding: "utf8"}))
  if (current?.status !== 5 || pending.length !== 0) throw new Error("held zombie control was not reached")
  process.kill(pid, 0)
  fs.writeFileSync(${JSON.stringify(zombieControlPath)}, JSON.stringify({schema: "burin.parallel-checks.held-zombie.v1", pid, current, kill_zero_exists: true, pending}))
}
fs.writeFileSync(${JSON.stringify(admissionReceiptPath)}, JSON.stringify({schema: "burin.parallel-checks.queue-admission.v2", prior_group_pid: pid, prior_group_alive: pending.length !== 0, observed: 1, pending: pending.length, pending_pids: pending}))
`)
  const runner = spawn(
    process.execPath,
    [
      "--experimental-strip-types",
      "--no-warnings",
      runnerScript,
      "--max-concurrency",
      "1",
      "--job",
      "passing-parent-with-descendant",
      passingParent,
      "--job",
      "following-job",
      followingJob,
    ],
    { cwd: repoRoot, env: runnerEnv, stdio: ["ignore", "pipe", "pipe"] },
  )
  let stdout = ""
  let stderr = ""
  runner.stdout.setEncoding("utf8")
  runner.stdout.on("data", (chunk: string) => {
    stdout += chunk
  })
  runner.stderr.setEncoding("utf8")
  runner.stderr.on("data", (chunk: string) => {
    stderr += chunk
  })
  let descendantPid: number | undefined
  try {
    const exit = await new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(
      resolve => runner.once("exit", (code, signal) => resolve({ code, signal })),
    )
    assert.deepEqual(exit, { code: refuseCleanup ? 1 : 0, signal: null }, stderr)
    assert.match(
      stdout,
      /burin\.parallel-checks\.descendant-ready\.v1/,
      "the passing leader must receive descendant readiness through Node IPC",
    )
    if (refuseCleanup) {
      descendantPid = Number(fs.readFileSync(descendantPidPath, "utf8"))
      assert.deepEqual(fs.readFileSync(signalAttempts, "utf8").trim().split("\n"), ["15", "9"])
      assert.match(stderr, new RegExp(`could not settle descendants; surviving pids: ${descendantPid}`))
      const cleanup = stdout.split("\n").filter(line => line.startsWith("{"))
        .map(line => JSON.parse(line)).find(row => row.schema === "burin.parallel-checks.descendant-cleanup.v1")
      assert.ok(cleanup?.entries.some((entry: { pid: number; outcome: string }) =>
        entry.pid === descendantPid && entry.outcome === "survived"))
      assert.equal(fs.existsSync(admissionReceiptPath), false, "surviving cleanup must stop admission")
      return
    }
    const receipt = JSON.parse(
      fs.readFileSync(admissionReceiptPath, "utf8"),
    ) as QueueAdmissionReceipt
    assert.ok(
      Number.isSafeInteger(receipt.prior_group_pid) && receipt.prior_group_pid > 0,
      "the admission receipt must identify the prior process group",
    )
    assert.deepEqual(
      receipt,
      {
        schema: "burin.parallel-checks.queue-admission.v2",
        prior_group_pid: receipt.prior_group_pid,
        prior_group_alive: expectedAliveAtAdmission,
        observed: 1,
        pending: expectedAliveAtAdmission ? 1 : 0,
        pending_pids: expectedAliveAtAdmission ? [receipt.prior_group_pid] : [],
      },
      "the following job must record the old group at its admission boundary",
    )
    if (requireHeldZombie) {
      console.log(fs.readFileSync(zombieControlPath, "utf8"))
    }
    descendantPid = receipt.prior_group_pid
    assert.match(
      stdout,
      /passing-parent-with-descendant=passed:/,
      "lifecycle cleanup must not relabel a passing job as cancelled",
    )
  } finally {
    if (descendantPid === undefined && fs.existsSync(descendantPidPath)) {
      const recordedPid = Number(fs.readFileSync(descendantPidPath, "utf8"))
      if (Number.isSafeInteger(recordedPid) && recordedPid > 0) {
        descendantPid = recordedPid
      }
    }
    if (descendantPid !== undefined) {
      try {
        process.kill(descendantPid, "SIGKILL")
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ESRCH") {
          throw error
        }
      }
    }
  }
}

// The descendant sampler must not hold the event loop while `ps` runs
// (bc#8981). When it forked `ps` synchronously, every pending timer, including
// the 20 ms settlement polls and the grace-period kill timer, waited for the
// fork. A `ps` stub that sleeps makes that cost large enough to measure: a
// 50 ms timer armed while a sample is in flight must still fire near 50 ms,
// not after the stall. The stub also counts its invocations, so a tick that
// lands mid-sample is shown to be skipped rather than stacking another `ps`.
async function assertSamplingDoesNotBlockTimers(workdir: string): Promise<void> {
  const tmp = fs.mkdtempSync(path.join(workdir, "ps-async-"))
  const bin = path.join(tmp, "bin")
  fs.mkdirSync(bin)
  const invocations = path.join(tmp, "invocations")
  const realPs = spawnSync("sh", ["-c", "command -v ps"], { encoding: "utf8" }).stdout.trim()
  assert.ok(realPs, "the stall fixture needs the real ps to delegate to")
  const stallMs = 500
  fs.writeFileSync(
    path.join(bin, "ps"),
    `#!/bin/sh\necho x >> ${JSON.stringify(invocations)}\nsleep ${stallMs / 1000}\nexec ${realPs} "$@"\n`,
    { mode: 0o755 },
  )
  const savedPath = process.env.PATH
  process.env.PATH = `${bin}:${savedPath ?? ""}`
  const witness = spawn(process.execPath, ["-e", "process.send('ready'); setInterval(() => {}, 1000)"],
    { stdio: ["ignore", "ignore", "ignore", "ipc"] })
  try {
    await new Promise<void>((resolve, reject) => {
      witness.once("error", reject)
      witness.once("message", message => message === "ready" ? resolve() : reject(new Error("unexpected child readiness")))
    })
    const tracked = new Map<string, ProcessIdentity>()
    // A held, live child makes identity observation non-vacuous. The ps
    // reader itself may have exited before its kernel identity is read.
    const sampler = createDescendantSampler(process.pid, tracked)
    const startedAt = performance.now()
    sampler.tick()
    const timerMs = 50
    const lateness = await new Promise<number>(resolve => {
      const due = performance.now() + timerMs
      setTimeout(() => resolve(performance.now() - due), timerMs)
    })
    // Still inside the first sample's stall: both ticks must be skipped.
    sampler.tick()
    sampler.tick()
    await sampler.final()
    const sampledMs = performance.now() - startedAt
    assert.ok(
      sampledMs >= stallMs * 0.9,
      `the stalled ps stub was not reached (sampling took ${sampledMs.toFixed(0)}ms)`,
    )
    assert.ok(
      lateness < stallMs / 2,
      `a ${timerMs}ms timer fired ${lateness.toFixed(0)}ms late while a ${stallMs}ms ps ` +
        "sample was in flight; the sampler is blocking the event loop",
    )
    const forks = fs.readFileSync(invocations, "utf8").trim().split("\n").length
    assert.equal(forks, 2, "one periodic sample and one final sample; mid-sample ticks must not fork")
    assert.equal(sampler.finalUnmeasured(), undefined, "the final kernel observation must be measured")
    assert.ok([...tracked.values()].some(record => record.pid === witness.pid),
      `the held child ${witness.pid} (exit=${witness.exitCode}, signal=${witness.signalCode}) ` +
      `was never observed by its kernel identity: ${JSON.stringify([...tracked.values()])}`)
  } finally {
    process.env.PATH = savedPath
    if (witness.exitCode === null && witness.signalCode === null) {
      const closed = new Promise(resolve => witness.once("close", resolve))
      witness.kill("SIGKILL")
      await closed
    }
  }
}

/**
 * One process's state letter, or null when it no longer exists. Read from
 * `/proc` where there is one, otherwise from the real `ps`. A table that cannot
 * be read is an inconclusive measurement and throws: an empty answer from a
 * failed `ps` must never read as a vanished process.
 */
function processState(pid: number, timeoutMs: number): string | null {
  if (fs.existsSync("/proc/self/stat")) {
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, "utf8")
      return stat.slice(stat.lastIndexOf(")") + 2).charAt(0)
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return null
      throw error
    }
  }
  // Bounded like everything else here: a `ps` that hangs is the very case
  // this suite proves cannot wedge the runner.
  const read = spawnSync("ps", ["-o", "stat=", "-p", String(pid)], {
    encoding: "utf8",
    timeout: Math.max(1, Math.ceil(timeoutMs)),
    killSignal: "SIGKILL",
  })
  if (read.error === undefined && read.status === 0) return read.stdout.trim() || null
  try {
    process.kill(pid, 0)
  } catch {
    return null
  }
  throw new Error(`could not read the process table for ${pid}: ${read.error?.message ?? `ps exited ${read.status}`}`)
}

/**
 * Whether `pid` is gone or only awaiting its reaper within `boundMs`.
 *
 * `kill(pid, 0)` also succeeds for a zombie. The runner's kill leaves each
 * sleeper dead but unreaped until its new parent collects it, and on a loaded
 * runner that lag read as a live helper (#9926, #9931). A zombie runs nothing,
 * so it counts as settled; anything still running past the bound is a leak.
 */
function settlesWithin(pid: number, boundMs: number): boolean {
  const deadline = performance.now() + boundMs
  for (;;) {
    try {
      process.kill(pid, 0)
    } catch {
      return true
    }
    const state = processState(pid, deadline - performance.now())
    if (state === null || state.startsWith("Z")) return true
    if (performance.now() >= deadline) return false
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20)
  }
}

// A `ps` that never answers must not wedge cleanup (bc#8981 review). Every
// settlement waits on a final descendant read, so an unbounded read held the
// runner forever. The stub forks a sleeper that keeps the stdout pipe open
// after the helper itself is killed, which is the case a plain execFile
// timeout does not survive. The run must end in bounded time and fail naming
// the read, because an unread table is missing data, never "no survivors".
function assertHungProcessTableFailsBounded(workdir: string): void {
  const tmp = fs.mkdtempSync(path.join(workdir, "ps-hung-"))
  const bin = path.join(tmp, "bin")
  fs.mkdirSync(bin)
  const sleepers = path.join(tmp, "sleepers")
  fs.writeFileSync(
    path.join(bin, "ps"),
    `#!/bin/sh\nsleep 30 &\necho $! >> ${JSON.stringify(sleepers)}\nwait\n`,
    { mode: 0o755 },
  )
  try {
    const startedAt = performance.now()
    const hung = runChecks(["--job", "stuck", "true", "--timeout", "5"], {
      PATH: `${bin}:${process.env.PATH ?? ""}`,
      PARALLEL_CHECKS_KILL_GRACE_MS: "100",
    })
    const wallMs = performance.now() - startedAt
    assert.ok(fs.existsSync(sleepers), "the hung ps stub was never reached")
    assert.equal(hung.status, 1, hung.stderr)
    assert.match(
      hung.stderr,
      /could not verify that process groups settled; .*stuck: final descendant sample: ps timed out after \d+ms/,
    )
    assert.ok(wallMs < 5_000, `a hung ps held the runner for ${wallMs.toFixed(0)}ms`)
    // Abandoning the read must reap everything the helper forked, not just
    // the helper: the runner must never leave descendants of its own behind.
    const sleeperPids = fs.readFileSync(sleepers, "utf8").split("\n").filter(Boolean).map(Number)
    assert.ok(sleeperPids.length > 0, "the hung ps stub recorded no sleeper to check")
    const liveSleepers = sleeperPids.filter(pid => !settlesWithin(pid, 2_000))
    assert.deepEqual(liveSleepers, [], "an abandoned ps read left its forked helpers running")

    // A `ps` that cannot run is an environment that can never track
    // descendants: the spawn refused (the commit hook's sandbox), or `ps`
    // failing on its own (the Linux Harn sandbox, where it exits nonzero).
    // Failing there would red every run whose jobs exited cleanly, so it
    // proceeds and says so once, rather than reading as a clean table.
    const noPs = path.join(tmp, "no-ps")
    fs.mkdirSync(noPs)
    const failingPs = path.join(tmp, "failing-ps")
    fs.mkdirSync(failingPs)
    fs.writeFileSync(path.join(failingPs, "ps"), "#!/bin/sh\nexit 1\n", { mode: 0o755 })
    for (const [bin, reason] of [
      [noPs, "spawn ps ENOENT"],
      [failingPs, "ps exited 1"],
    ] as const) {
      const unavailable = runChecks(["--job", "a", "true", "--job", "b", "true"], {
        PATH: bin === noPs ? noPs : `${bin}:${process.env.PATH ?? ""}`,
      })
      assert.equal(unavailable.status, 0, unavailable.stderr)
      assert.equal(
        unavailable.stderr.split(`the process table cannot be read here (${reason})`).length - 1,
        1,
        unavailable.stderr,
      )
      assert.doesNotMatch(unavailable.stderr, /could not (verify|settle)/)
    }
  } finally {
    const pids = fs.existsSync(sleepers)
      ? fs.readFileSync(sleepers, "utf8").split("\n").filter(Boolean).map(Number)
      : []
    for (const pid of pids) {
      try {
        process.kill(pid, "SIGKILL")
      } catch {
        // Already gone.
      }
    }
  }
}

const workdir = fs.mkdtempSync(path.join(os.tmpdir(), "parallel-checks-test-"))
const previousRuntime = process.env.BURIN_HARN_BINARY
try {
  // These regressions own diagnostic sampling and signal escalation.
  // A native guardian does not use that sampler.
  const unsupportedRuntime = process.execPath // Node cannot execute the Harn owner.
  process.env.BURIN_HARN_BINARY = unsupportedRuntime
  const diagnostic = await resolveJobLauncher(unsupportedRuntime, "finite")
  assert.equal(diagnostic.kind, "diagnostic")
  assert.equal(diagnostic.custody.status, "unknown")
  assert.ok(diagnostic.custody.reasons.length > 0)
  if (process.env.BURIN_TEST_HELD_ZOMBIE_CHILD === "1") {
    await assertPassingGroupAdmissionReceipt(workdir, checksScript, false, true, false, true)
    fs.rmSync(workdir, { recursive: true, force: true })
    process.exit(0)
  }
  if (process.platform !== "win32") {
    const identityControls = spawnSync("python3", ["-m", "unittest",
      "scripts.tests.test_ui_smoke_processes.ParallelCleanupIdentityTests"], {
      cwd: repoRoot, encoding: "utf8", timeout: 10_000,
    })
    assert.equal(identityControls.status, 0,
      `birth-bound cleanup controls failed: ${identityControls.stderr}`)
  }
  await assertFailedReportDrains()
  // --- Duplicate labels are rejected before any child can run -----------
  // Labels identify checks in logs and verdicts. Reusing one also tends to
  // mean CI is paying to execute the same registration twice, as happened in
  // the eval script job, so make the runner enforce this contract centrally.
  const duplicateLabel = runChecks([
    "--job",
    "duplicate",
    "true",
    "--job",
    "duplicate",
    "false",
  ])
  assert.notEqual(duplicateLabel.status, 0, "duplicate --job labels must fail")
  assert.match(duplicateLabel.stderr, /duplicate --job label: duplicate/)

  // Structured argv preserves argument bytes without asking a shell to parse them.
  const literal = "spaces ; $(must-stay-literal) 'quotes'"
  const typed = runChecks(["--job-argv", "literal", JSON.stringify([
    process.execPath, "-e", "process.stdout.write(process.argv[1])", literal,
  ])])
  assert.equal(typed.status, 0, typed.stderr)
  assert.ok(typed.stdout.includes(literal), typed.stdout)
  for (const value of ["[]", '[""]', '["node", 7]', '{}']) {
    assert.throws(() => parseArgs(["--job-argv", "invalid", value]), /argv array/)
  }
  assert.throws(() => parseArgs([
    "--job", "duplicate", "true", "--job-argv", "duplicate", '["node"]',
  ]), /duplicate/)

  // --- Fail-fast terminates a still-running sibling ---------------------
  const startedMarker = path.join(workdir, "sibling-started")
  const sibling = nodeInline(`
const fs = require("node:fs")
fs.writeFileSync(${JSON.stringify(startedMarker)}, "")
process.on("SIGTERM", () => process.exit(0))
setInterval(() => {}, 1000)
`)
  const failer = nodeInline(`
const fs = require("node:fs")
const marker = ${JSON.stringify(startedMarker)}
const deadline = Date.now() + 5000
while (!fs.existsSync(marker)) {
  if (Date.now() > deadline) {
    process.exit(9)
  }
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
}
process.exit(7)
`)

  const failFast = runChecks([
    "--fail-fast",
    "--max-concurrency",
    "2",
    "--job",
    "slow-sibling",
    sibling,
    "--job",
    "fast-failer",
    failer,
  ])

  assert.notEqual(failFast.status, 0, "fail-fast run must exit non-zero")
  assert.ok(
    fs.existsSync(startedMarker),
    "sibling should have started before being terminated",
  )
  assert.match(
    failFast.stderr,
    /::error::check 'fast-failer' failed after \d+\.\ds \(exit 7\)/,
    "the failed child must name itself with its exit code",
  )
  assert.match(
    failFast.stderr,
    /check 'slow-sibling' terminated \(a sibling failed first\)/,
    "the terminated sibling must be reported, not hidden",
  )
  assert.match(failFast.stderr, /last \d+ lines of 'fast-failer'/, "failed child log tail dumped")
  assert.match(
    failFast.stdout,
    /check timings: .*slow-sibling=terminated:\d+\.\ds.*fast-failer=failed:\d+\.\ds/,
    "summary must include per-check elapsed time and outcome",
  )

  // --- Without --fail-fast a sibling finishes and reports its own verdict --
  // The helper-scripts job used to abort on the first child. A missing
  // connector module then hid 14 independent suites as
  // `terminated (a sibling failed first)`. The default path must keep them.
  const noFailFastStarted = path.join(workdir, "no-fail-fast-started")
  const noFailFastFinished = path.join(workdir, "no-fail-fast-finished")
  const finishingSibling = nodeInline(`
const fs = require("node:fs")
fs.writeFileSync(${JSON.stringify(noFailFastStarted)}, "")
const end = Date.now() + 200
while (Date.now() < end) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
}
fs.writeFileSync(${JSON.stringify(noFailFastFinished)}, "")
`)
  const isolatedFailer = nodeInline(`
const fs = require("node:fs")
const marker = ${JSON.stringify(noFailFastStarted)}
const deadline = Date.now() + 5000
while (!fs.existsSync(marker)) {
  if (Date.now() > deadline) {
    process.exit(9)
  }
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
}
process.exit(7)
`)
  const noFailFast = runChecks([
    "--job",
    "finishing-sibling",
    finishingSibling,
    "--job",
    "isolated-failer",
    isolatedFailer,
  ])
  assert.notEqual(noFailFast.status, 0, "a failing child still fails the run")
  assert.ok(
    fs.existsSync(noFailFastFinished),
    "the sibling must be allowed to finish when fail-fast is off",
  )
  assert.doesNotMatch(
    noFailFast.stderr,
    /terminated \(a sibling failed first\)/,
    "no sibling may be reported as terminated when fail-fast is off",
  )
  assert.match(
    noFailFast.stderr,
    /::error::check 'isolated-failer' failed after \d+\.\ds \(exit 7\)/,
    "the failed child must still name itself",
  )
  assert.match(
    noFailFast.stdout,
    /check timings: .*finishing-sibling=passed:\d+\.\ds.*isolated-failer=failed:\d+\.\ds/,
    "each child keeps its own verdict when fail-fast is off",
  )

  // --- All-passing children emit per-check pass notices ------------------
  const allPass = runChecks([
    "--fail-fast",
    "--job",
    "alpha",
    "echo alpha-output; exit 0",
    "--job",
    "beta",
    "echo beta-output; exit 0",
  ])
  assert.equal(allPass.status, 0, "all-passing run must exit zero")
  assert.match(allPass.stdout, /::notice::check 'alpha' passed in \d+\.\ds/)
  assert.match(allPass.stdout, /::notice::check 'beta' passed in \d+\.\ds/)
  assert.match(
    allPass.stdout,
    /check timings: .*alpha=passed:\d+\.\ds.*beta=passed:\d+\.\ds/,
    "successful summary must include per-check elapsed time",
  )

  // --- CI shards execute a disjoint, complete partition -----------------
  const weighted = [1, 1080, 1080, 30, 30, 720, 1080, 30, 1080].map((timeoutMs, index) => ({
    label: String(index), command: "true", timeoutMs,
  }))
  const weights = new Map(weighted.map(job => [job.label, job.timeoutMs]))
  const balanced = partitionJobs(weighted, 4, weights)
  assert.deepEqual(balanced.flat().map(job => job.label).sort(), weighted.map(job => job.label).sort())
  assert.ok(balanced.every(shard => shard.filter(job => job.timeoutMs === 1080).length === 1),
    "measured slow suites must not share a shard while another shard has none")
  assert.deepEqual(partitionJobs(weighted, 4, weights), balanced, "every worker must derive the same partition")
  const withUnmeasured = weighted.concat(Array.from({length: 7}, (_, index) => ({
    label: `unknown-${index}`, command: "true", timeoutMs: 1,
  })))
  const withUnknowns = partitionJobs(withUnmeasured, 4, weights)
  const unknownCounts = withUnknowns.map(shard => shard.filter(job => !weights.has(job.label)).length)
  assert.equal(unknownCounts.reduce((sum, count) => sum + count, 0), 7)
  assert.ok(Math.max(...unknownCounts) - Math.min(...unknownCounts) <= 1,
    "unmeasured work must be spread rather than treated as cheap")
  for (const shard of withUnknowns) {
    const unknownCount = shard.filter(job => !weights.has(job.label)).length
    assert.ok(shard.slice(0, unknownCount).every(job => !weights.has(job.label)),
      "unmeasured work must start before measured work so new slow suites cannot form a late tail")
  }
  const shardLabels = ["a", "b", "c", "d", "e", "f", "g"]
  const shardJobs = shardLabels.flatMap(label => [
    "--job", label,
    nodeInline(`console.log('shard-marker'); process.exitCode = ${label === "f" ? 9 : 0}`),
  ])
  const executed: string[] = []
  for (let shard = 1; shard <= 4; shard += 1) {
    const result = runChecks([
      "--shard-index", String(shard), "--shard-total", "4", ...shardJobs,
    ])
    assert.equal(result.status, shard === 2 ? 1 : 0, "a failing shard must fail the CI matrix")
    const expected = shardLabels.filter((_, index) => index % 4 === shard - 1)
    const actual = [...result.stdout.matchAll(/^\[([a-g])\] shard-marker$/gm)].map(match => match[1])
    assert.deepEqual(actual.sort(), expected, "each shard must execute exactly its assigned commands")
    assert.match(result.stdout, new RegExp(`check shard ${shard}/4: selected ${expected.length} of 7 jobs`))
    executed.push(...actual)
  }
  assert.deepEqual(executed.sort(), shardLabels, "the complete matrix must execute every job exactly once")
  for (const flags of [
    ["--shard-index", "1"],
    ["--shard-total", "4"],
    ["--shard-index", "0", "--shard-total", "4"],
    ["--shard-index", "5", "--shard-total", "4"],
    ["--shard-index", "1", "--shard-total", "8"],
  ]) {
    assert.throws(() => parseArgs([...flags, ...shardJobs]), /shard/)
  }

  // --- Outer fan-out automatically divides host capacity for nested Harn --
  const hostCores = readCpuCapacity().cpus
  const expectedNestedJobs = Math.max(1, Math.floor(hostCores / 2))
  const automaticCapacity = runChecks([
    "--max-concurrency",
    "2",
    "--job",
    "capacity-a",
    nodeInline('console.log("HARN_TEST_JOBS=" + process.env.HARN_TEST_JOBS)'),
    "--job",
    "capacity-b",
    nodeInline('console.log("HARN_TEST_JOBS=" + process.env.HARN_TEST_JOBS)'),
  ])
  assert.equal(automaticCapacity.status, 0)
  assert.match(
    automaticCapacity.stdout,
    new RegExp(`nested Harn worker budget: ${expectedNestedJobs} \\(automatic capacity share\\)`),
  )
  assert.match(
    automaticCapacity.stdout,
    new RegExp(`\\[capacity-a\\] HARN_TEST_JOBS=${expectedNestedJobs}`),
    "a nested Harn process receives its share of host CPU without workflow constants",
  )

  const inheritedCapacity = runChecks(
    [
      "--max-concurrency",
      "2",
      "--job",
      "capacity-a",
      nodeInline('console.log("HARN_TEST_JOBS=" + process.env.HARN_TEST_JOBS)'),
      "--job",
      "capacity-b",
      nodeInline("process.exit(0)"),
    ],
    { HARN_TEST_JOBS: "6", PARALLEL_CHECKS_HARN_TEST_JOBS_DERIVED: "1" },
  )
  assert.equal(inheritedCapacity.status, 0)
  assert.match(inheritedCapacity.stdout, /nested Harn worker budget: 3 \(automatic capacity share\)/)
  assert.match(inheritedCapacity.stdout, /\[capacity-a\] HARN_TEST_JOBS=3/)

  const explicitCapacity = runChecks(
    ["--max-concurrency", "2", "--job", "capacity", nodeInline("process.exit(0)")],
    { HARN_TEST_JOBS: "7" },
  )
  assert.equal(explicitCapacity.status, 0)
  assert.match(explicitCapacity.stdout, /nested Harn worker budget: 7 \(operator override\)/)

  // --- A pass that eats most of its budget is reported as a latent flake ---
  // The real case: `local-llama-shell` passed in 18.9-22.5s against a 30s
  // budget on every green run, then timed out under contention and fail-fast
  // took four siblings' diagnostics with it. The margin has to be visible while
  // the check is still green.
  //
  // The threshold is driven from the ratio knob rather than by timing a job
  // against a tight budget: a test that raced the clock would be the very flake
  // this warning exists to prevent. Both runs below use the same trivial job
  // and a budget it cannot plausibly exhaust, so only the ratio decides.
  // `sleep 0.2` floors the elapsed time well above the 30ms threshold the
  // 0.001 ratio sets on a 30s budget, and sits far under both that budget and
  // the 50% default — so each assertion below holds on any machine speed.
  const budgetJobs = [
    "--job",
    "budgeted",
    "sleep 0.2",
    "--timeout",
    "30",
    "--job",
    "unbudgeted",
    "sleep 0.2",
  ]

  const thinBudget = runChecks(budgetJobs, { PARALLEL_CHECKS_BUDGET_WARN_RATIO: "0.001" })
  assert.equal(thinBudget.status, 0, "a thin-budget pass is still a pass")
  assert.match(
    thinBudget.stderr,
    /::warning::check 'budgeted' passed in \d+\.\ds but used \d+% of its 30s budget/,
    "a pass at or past the warn ratio must be named on the green run",
  )
  assert.doesNotMatch(
    thinBudget.stderr,
    /check 'unbudgeted'/,
    "a job with no budget has no margin to warn about",
  )

  const roomyBudget = runChecks(budgetJobs)
  assert.equal(roomyBudget.status, 0)
  assert.doesNotMatch(
    roomyBudget.stderr,
    /::warning::check 'budgeted'/,
    "a pass with ample headroom under the default ratio must stay quiet",
  )

  const badRatio = runChecks(budgetJobs, { PARALLEL_CHECKS_BUDGET_WARN_RATIO: "nope" })
  assert.equal(badRatio.status, 0)
  assert.doesNotMatch(
    badRatio.stderr,
    /::warning::check 'budgeted'/,
    "an unparseable ratio must fall back to the default, not warn on everything",
  )

  // --- Per-job timeout is reported honestly (no unverified hang claim) --
  const timeout = runChecks([
    "--job",
    "hang",
    nodeInline("setInterval(() => {}, 1000)"),
    "--timeout",
    "0.5",
  ])
  assert.notEqual(timeout.status, 0, "timed-out run must exit non-zero")
  assert.match(
    timeout.stderr,
    /::error::check 'hang' exceeded its 0\.5s budget and was killed before reporting completion — slow pass vs hang undetermined; see the tail below/,
    "a timeout must be reported distinctly from a plain failure",
  )
  assert.match(
    timeout.stderr,
    /CI_CHECK_SUMMARY .*classification=none .*source=unknown .*child=hang/,
    "a timeout without progress must emit a compact unknown-source summary",
  )
  assert.match(timeout.stdout, /check reruns: hang=timed-out:[0-9.]+s->timed-out:[0-9.]+s/,
    "a check that overruns its budget twice must stay failed after its one rerun")

  // --- A budget overrun gets one rerun, and only that rerun's pass counts ---
  const rerunMarker = path.join(workdir, "rerun-marker")
  const rerunSummary = path.join(workdir, "rerun-step-summary.md")
  const rerunFlake = runChecks([
    "--job",
    "slow-once",
    nodeInline(`
const fs = require("node:fs")
if (fs.existsSync(${JSON.stringify(rerunMarker)})) process.exit(0)
fs.writeFileSync(${JSON.stringify(rerunMarker)}, "")
setInterval(() => {}, 1000)
`),
    "--timeout",
    "0.5",
  ], { GITHUB_STEP_SUMMARY: rerunSummary })
  assert.equal(rerunFlake.status, 0, `a rerun that passes must pass the run: ${rerunFlake.stderr}`)
  assert.match(rerunFlake.stderr, /::warning::check 'slow-once' exceeded its 0\.5s budget/)
  assert.match(rerunFlake.stdout, /check reruns: slow-once=timed-out:[0-9.]+s->passed:[0-9.]+s/)
  assert.match(fs.readFileSync(rerunSummary, "utf8"), /\| slow-once \| 0\.5s \| timed out at [0-9.]+s \| passed in /)

  const failCounter = path.join(workdir, "fail-counter")
  const plainFailure = runChecks([
    "--job",
    "fails",
    nodeInline(`
require("node:fs").appendFileSync(${JSON.stringify(failCounter)}, "x")
process.exit(1)
`),
    "--timeout",
    "5",
  ])
  assert.notEqual(plainFailure.status, 0)
  assert.equal(fs.readFileSync(failCounter, "utf8"), "x", "a real failure must never be rerun")

  // --- Per-job timeout with partial progress emits a verdict envelope ----
  const partialSummaryPath = path.join(workdir, "partial-summary.json")
  const partialTimeout = runChecks([
    "--summary-json",
    partialSummaryPath,
    "--job",
    "build-daemons",
    `echo PASS daemon one && echo PASS daemon two && echo 6 passed, 10 total && ${nodeInline("setInterval(() => {}, 1000)")}`,
    "--timeout",
    "0.5",
  ])
  assert.notEqual(partialTimeout.status, 0, "partial-progress timeout must exit non-zero")
  assert.match(
    partialTimeout.stderr,
    /CI_CHECK_SUMMARY .*classification=wrapper_timeout_with_partial_progress .*source=unknown .*child=build-daemons .*budget=0\.5s .*progress=6\/10/,
    "partial-progress timeout must be classified without claiming source pass",
  )
  const partialSummary = JSON.parse(fs.readFileSync(partialSummaryPath, "utf8"))
  assert.equal(partialSummary.schema, "burin-ci-check-verdict/v1")
  assert.equal(partialSummary.verdicts.length, 1)
  assert.equal(
    partialSummary.verdicts[0].infraClassification,
    "wrapper_timeout_with_partial_progress",
  )
  assert.equal(partialSummary.verdicts[0].sourceVerdict, "unknown")
  assert.equal(partialSummary.verdicts[0].progress.completed, 6)
  assert.equal(partialSummary.verdicts[0].progress.total, 10)

  // --- Invalid kill-grace override falls back instead of immediate SIGKILL ---
  const graceful = runChecks(
    [
      "--job",
      "graceful",
      nodeInline(`
process.on("SIGTERM", () => {
  setTimeout(() => process.exit(0), 50)
})
setInterval(() => {}, 1000)
`),
      "--timeout",
      "0.1",
    ],
    { PARALLEL_CHECKS_KILL_GRACE_MS: "nan" },
  )
  assert.notEqual(graceful.status, 0, "timed-out run must exit non-zero")
  assert.match(
    graceful.stderr,
    /::error::check 'graceful' exceeded its 0\.1s budget and was killed before reporting completion — slow pass vs hang undetermined; see the tail below/,
  )

  // --- Invalid --max-concurrency is rejected ----------------------------
  const badCap = runChecks(["--max-concurrency", "0", "--job", "noop", "true"])
  assert.notEqual(badCap.status, 0, "a non-positive --max-concurrency must fail")
  assert.match(badCap.stderr, /--max-concurrency requires a positive integer, got: 0/)

  // --- --max-concurrency bounds how many jobs run at once ---------------
  // Each job records, at startup, how many siblings are concurrently running
  // (a `run-<label>` marker is present for each live job). The scheduler must
  // never let that count exceed the cap.
  const concurrencyJob = (dir: string, label: string): string =>
    nodeInline(`
const fs = require("node:fs")
const dir = ${JSON.stringify(dir)}
const label = ${JSON.stringify(label)}
fs.writeFileSync(dir + "/run-" + label, "")
const live = fs.readdirSync(dir).filter((f) => f.startsWith("run-")).length
fs.writeFileSync(dir + "/max-" + label, String(live))
const end = Date.now() + 250
while (Date.now() < end) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 10)
}
fs.unlinkSync(dir + "/run-" + label)
`)

  const observedMax = (dir: string): number => {
    const counts = fs
      .readdirSync(dir)
      .filter((f) => f.startsWith("max-"))
      .map((f) => Number(fs.readFileSync(path.join(dir, f), "utf8")))
    return counts.length === 0 ? 0 : Math.max(...counts)
  }

  const cappedDir = fs.mkdtempSync(path.join(workdir, "cap-"))
  const cappedRun = runChecks([
    "--max-concurrency",
    "2",
    "--job",
    "j1",
    concurrencyJob(cappedDir, "j1"),
    "--job",
    "j2",
    concurrencyJob(cappedDir, "j2"),
    "--job",
    "j3",
    concurrencyJob(cappedDir, "j3"),
    "--job",
    "j4",
    concurrencyJob(cappedDir, "j4"),
  ])
  assert.equal(cappedRun.status, 0, "capped run with passing jobs must exit zero")
  assert.equal(
    observedMax(cappedDir),
    2,
    "with --max-concurrency 2 exactly two jobs run at once, never more",
  )
  assert.match(cappedRun.stdout, /running 4 jobs \(max 2 at a time\)/)

  // --- The shared default is bounded and env-overridable -----------------
  const defaultDir = fs.mkdtempSync(path.join(workdir, "default-cap-"))
  const defaultRun = runChecks(
    [
      "--job",
      "d1",
      concurrencyJob(defaultDir, "d1"),
      "--job",
      "d2",
      concurrencyJob(defaultDir, "d2"),
      "--job",
      "d3",
      concurrencyJob(defaultDir, "d3"),
    ],
    { PARALLEL_CHECKS_MAX_CONCURRENCY: "2" },
  )
  assert.equal(defaultRun.status, 0, "bounded-default run with passing jobs must exit zero")
  assert.equal(observedMax(defaultDir), 2, "the env-governed default bounds unflagged callers")
  assert.match(defaultRun.stdout, /running 3 jobs \(max 2 at a time\)/)

  // --- --max-concurrency 1 serializes the jobs --------------------------
  const serialDir = fs.mkdtempSync(path.join(workdir, "serial-"))
  const serialRun = runChecks([
    "--max-concurrency",
    "1",
    "--job",
    "s1",
    concurrencyJob(serialDir, "s1"),
    "--job",
    "s2",
    concurrencyJob(serialDir, "s2"),
    "--job",
    "s3",
    concurrencyJob(serialDir, "s3"),
  ])
  assert.equal(serialRun.status, 0, "serial run with passing jobs must exit zero")
  assert.equal(observedMax(serialDir), 1, "with --max-concurrency 1 jobs never overlap")

  // --- an unmeasured, undeclared child is refused -----------------------
  // A child with no registry entry keeps whatever timeout it already had, and
  // at the process level that is indistinguishable from one deliberately left
  // unbounded. The refusal is what makes a newly added --job visible.
  const undeclared = runChecks([
    "--budget-site",
    "eval-script-tests",
    "--budget-tier",
    "self-hosted",
    "--job",
    "meter-core",
    "true",
    "--job",
    "a-child-nobody-registered",
    "true",
  ])
  assert.notEqual(undeclared.status, 0, "an undeclared unmeasured child must be refused")
  assert.match(undeclared.stderr, /no registry entry for a-child-nobody-registered/)

  // --- a child named in the pending backlog runs unbounded --------------
  // Same absence, declared. The run proceeds and the child keeps the job wall.
  //
  // Judged against a registry written here rather than against a live site.
  // This case used to name `eval-script-tests/grader-provisioning`, which is a
  // row the shipped registry is meant to lose the moment somebody records its
  // observations, so the test failed on the pull request that measured it. A
  // backlog case has to outlive every backlog.
  const backlogJobs: Job[] = [
    { label: "measured", command: "true" },
    { label: "declared-gap", command: "true" },
  ]
  const backlogLines: string[] = []
  applyDerivedBudgets(
    backlogJobs,
    "fixture-site",
    "fixture-tier",
    {
      policy: { marginRatio: 3, minSamples: 5, roundToSeconds: 30, maxAgeDays: 120 },
      sites: {
        "fixture-site": {
          knownTiers: ["fixture-tier"],
          pendingChildren: ["declared-gap"],
          children: {
            measured: {
              tiers: {
                "fixture-tier": {
                  samples: [1, 1, 1, 1, 1],
                  source: "fixture",
                  measuredAt: "2026-09-22",
                },
              },
            },
          },
        },
      },
    } as never,
    new Date("2026-09-22"),
    line => backlogLines.push(line),
  )
  assert.match(backlogLines.join(""), /unregistered=declared-gap/)
  assert.equal(
    backlogJobs[1].timeoutMs,
    undefined,
    "a child named in pendingChildren must run unbounded rather than be refused",
  )
  assert.equal(backlogJobs[0].timeoutMs, 30_000, "a measured sibling must still be bounded")

  // --- a declared tier with no samples inherits the slowest measured tier --
  // bc#10120: Ubicloud was declared for eval-script-tests with no samples, so
  // every merge-queue run routed there refused all 83 children before starting.
  // A child the requested tier never measured takes the largest budget another
  // declared tier derives for it; only a site no tier has measured is refused.
  const tieredRegistry = (children: Record<string, Record<string, number[]>>) => ({
    policy: { marginRatio: 2, minSamples: 5, roundToSeconds: 30, maxAgeDays: 120 },
    sites: {
      "tiered-site": {
        knownTiers: ["fast", "slow", "new"],
        children: Object.fromEntries(Object.entries(children).map(([child, tiers]) => [child, {
          tiers: Object.fromEntries(Object.entries(tiers).map(([tier, samples]) =>
            [tier, { samples, source: "fixture", measuredAt: "2026-09-22" }])),
        }])),
      },
    },
  }) as never
  const tieredJobs: Job[] = [
    { label: "both", command: "true" },
    { label: "fast-only", command: "true" },
  ]
  const mixedRegistry = tieredRegistry({
    a: {fast: [40, 40, 40, 40, 40], slow: [1, 1, 1, 1, 1]},
    b: {fast: [1, 1, 1, 1, 1], slow: [40, 40, 40, 40, 40]},
    c: {fast: [20, 20, 20, 20, 20], slow: [20, 20, 20, 20, 20]},
  })
  const mixedWeights = resolveChildShardWeights(mixedRegistry, "tiered-site", new Date("2026-09-22"))
  for (const tier of ["fast", "slow", "new"]) {
    const jobs: Job[] = ["a", "b", "c"].map(label => ({label, command: "true"}))
    applyDerivedBudgets(jobs, "tiered-site", tier, mixedRegistry, new Date("2026-09-22"), () => {})
    assert.deepEqual(partitionJobs(jobs, 2, mixedWeights).map(shard => shard.map(job => job.label)),
      [["a", "c"], ["b"]], "runner-specific watchdogs must not change shard membership")
  }
  const tieredLines: string[] = []
  applyDerivedBudgets(
    tieredJobs,
    "tiered-site",
    "new",
    tieredRegistry({
      both: { fast: [10, 10, 10, 10, 10], slow: [40, 40, 40, 40, 40] },
      "fast-only": { fast: [10, 10, 10, 10, 10] },
    }),
    new Date("2026-09-22"),
    line => tieredLines.push(line),
  )
  assert.equal(tieredJobs[0].timeoutMs, 90_000, "an unmeasured tier must inherit the slowest measured budget")
  assert.equal(tieredJobs[1].timeoutMs, 30_000, "a child measured on one other tier inherits that tier")
  assert.match(tieredLines.join(""), /tier=new derived=2 unmeasured=0 inherited=1 from slow,1 from fast/)
  // A tier with its own samples is never overridden by a slower sibling.
  const ownJobs: Job[] = [{ label: "both", command: "true" }]
  applyDerivedBudgets(
    ownJobs,
    "tiered-site",
    "fast",
    tieredRegistry({ both: { fast: [10, 10, 10, 10, 10], slow: [40, 40, 40, 40, 40] } }),
    new Date("2026-09-22"),
    () => {},
  )
  assert.equal(ownJobs[0].timeoutMs, 30_000, "a measured tier must keep its own budget")
  // The wiring guard survives: when no declared tier measured any child, the
  // fan-out is still refused rather than run unbounded.
  assert.throws(
    () => applyDerivedBudgets(
      [{ label: "nobody", command: "true" }],
      "tiered-site",
      "new",
      tieredRegistry({ nobody: {} }),
      new Date("2026-09-22"),
      () => {},
    ),
    /derived no budget for any of the 1 children on tier 'new'/,
  )

  // --- nested fan-outs do not share one Harn event store ----------------
  // A fan-out job is often another fan-out. The outer runner injects a derived
  // HARN_STATE_DIR into every child, and a nested runner that reads that value
  // as an operator override hands all of its own children the one directory it
  // inherited. Both jobs then run, both look green, and their event stores
  // interleave in silence, so the shape is asserted rather than assumed.
  const reportState = nodeInline("console.log(process.env.HARN_STATE_DIR)")
  const pathLabels = ["ordinary", ".", "..", "a:b", "a/b"]
  const pathJobs = runChecks(
    pathLabels.flatMap(label => ["--job", label, reportState]),
    { TMPDIR: workdir },
  )
  assert.equal(pathJobs.status, 0, pathJobs.stderr)
  const pathDirs = pathLabels.map(label => {
    const prefix = `[${label}] `
    const line = pathJobs.stdout.split("\n").find(line => line.startsWith(prefix))
    assert.ok(line, `${label} never reported its event-state directory`)
    return line.slice(prefix.length)
  })
  const runRoot = path.dirname(pathDirs[0])
  assert.equal(path.dirname(runRoot), workdir)
  assert.equal(new Set(pathDirs).size, pathLabels.length)
  for (const dir of pathDirs) {
    assert.equal(path.dirname(dir), runRoot, `job escaped its run root: ${dir}`)
    assert.notEqual(dir, runRoot, "a job cannot own the entire run root")
  }
  const nestedCommand = [
    JSON.stringify(process.execPath),
    "--experimental-strip-types",
    "--no-warnings",
    JSON.stringify(checksScript),
    "--max-concurrency 2",
    `--job inner-a ${JSON.stringify(reportState)}`,
    `--job inner-b ${JSON.stringify(reportState)}`,
  ].join(" ")
  const nested = runChecks(["--job", "outer", nestedCommand], { TMPDIR: workdir })
  assert.equal(nested.status, 0, `nested fan-out failed: ${nested.stderr}`)
  const nestedDirs = ["inner-a", "inner-b"].map((label) => {
    const match = nested.stdout.match(new RegExp(`\\[outer\\] \\[${label}\\] (\\S+)`))
    assert.ok(match, `nested job ${label} reported no state directory`)
    return match[1]
  })
  assert.notEqual(
    nestedDirs[0],
    nestedDirs[1],
    "nested siblings must not share one Harn event store",
  )

  // --- an operator's state directory survives every depth ---------------
  // The negative control for the case above: the marker must distinguish a
  // derived path from an operator's, not subdivide both.
  const operatorState = path.join(workdir, "operator-state")
  const operatorNested = runChecks(["--job", "outer", nestedCommand], {
    HARN_STATE_DIR: operatorState,
  })
  assert.equal(operatorNested.status, 0, `operator state run failed: ${operatorNested.stderr}`)
  for (const label of ["inner-a", "inner-b"]) {
    assert.match(
      operatorNested.stdout,
      new RegExp(`\\[outer\\] \\[${label}\\] ${operatorState}\\n`),
      `${label} must receive the operator's state directory unchanged`,
    )
  }

  // --- an interrupted run does not leak its state root ------------------
  // Retention on a nonzero exit is for a failure report someone will read. A
  // cancelled CI job has no such report, and Node's default signal action skips
  // the exit handler, so each cancelled attempt used to strand one root.
  if (process.platform !== "win32") {
    await assertSamplingDoesNotBlockTimers(workdir)
    assertHungProcessTableFailsBounded(workdir)

    const signalTmp = fs.mkdtempSync(path.join(workdir, "signal-"))
    // This child is the runner under test, not one job inside an ambient
    // fan-out. Clear both halves of the inherited-state contract so it must
    // derive the root below signalTmp that this case observes. Without this,
    // running the suite through run-parallel-checks makes the assertion pass
    // no behavior at all: the child reuses the outer job's state directory and
    // signalTmp stays empty.
    const signalEnv: NodeJS.ProcessEnv = { ...process.env, TMPDIR: signalTmp }
    delete signalEnv.HARN_STATE_DIR
    delete signalEnv.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
    const child = spawn(
      process.execPath,
      ["--experimental-strip-types", "--no-warnings", checksScript, "--job", "hang", "sleep 30"],
      { cwd: repoRoot, env: signalEnv, stdio: "ignore" },
    )
    const stateRoot = await waitFor(() => {
      const entries = fs
        .readdirSync(signalTmp)
        .filter((entry) => entry.startsWith("burin-parallel-checks-"))
      return entries.length === 1 ? path.join(signalTmp, entries[0]) : undefined
    })
    assert.ok(stateRoot, "the run never derived a state root, so the case proves nothing")
    child.kill("SIGTERM")
    await new Promise((resolve) => child.once("exit", resolve))
    assert.equal(fs.existsSync(stateRoot), false, `SIGTERM leaked the state root ${stateRoot}`)

    // The runner must not confuse "TERM sent" with "the process group is
    // gone". This job ignores TERM and keeps writing beneath its event store;
    // cleanup is only safe after the grace-period KILL has closed the job.
    const stubbornTmp = fs.mkdtempSync(path.join(workdir, "stubborn-signal-"))
    const readyPath = path.join(stubbornTmp, "ready.json")
    const queuedPath = path.join(stubbornTmp, "queued.json")
    const stubbornEnv: NodeJS.ProcessEnv = {
      ...process.env,
      TMPDIR: stubbornTmp,
      PARALLEL_CHECKS_KILL_GRACE_MS: "100",
    }
    delete stubbornEnv.HARN_STATE_DIR
    delete stubbornEnv.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
    const stubbornJob = nodeInline(`
const fs = require("node:fs")
const state = process.env.HARN_STATE_DIR
process.on("SIGTERM", () => {})
${publishReadySource}
publishReady(${JSON.stringify(readyPath)}, {pid: process.pid, state})
setInterval(() => {
  fs.mkdirSync(state, {recursive: true})
  fs.writeFileSync(require("node:path").join(state, "late-write"), "still alive")
}, 20)
`)
    const queuedJob = nodeInline(`
const fs = require("node:fs")
${publishReadySource}
publishReady(${JSON.stringify(queuedPath)}, {pid: process.pid, state: process.env.HARN_STATE_DIR})
setInterval(() => {}, 20)
`)
    const stubbornRunner = spawn(
      process.execPath,
      [
        "--experimental-strip-types",
        "--no-warnings",
        checksScript,
        "--max-concurrency",
        "1",
        "--job",
        "stubborn",
        stubbornJob,
        "--job",
        "queued-after-signal",
        queuedJob,
      ],
      { cwd: repoRoot, env: stubbornEnv, stdio: ["ignore", "ignore", "pipe"] },
    )
    const stubbornRunnerStderr = collectStderr(stubbornRunner)
    let stubbornPid: number | undefined
    let queuedPid: number | undefined
    let stubbornRoot: string | undefined
    try {
      const ready = await waitFor(() => {
        if (!fs.existsSync(readyPath)) {
          return undefined
        }
        return readPublishedJson(readyPath) as {
          pid: number
          state: string
        }
      })
      assert.ok(ready, "the TERM-ignoring child never reported readiness")
      stubbornPid = ready.pid
      stubbornRoot = path.dirname(ready.state)
      assert.equal(path.dirname(stubbornRoot), stubbornTmp)
      assert.match(path.basename(stubbornRoot), /^burin-parallel-checks-/)

      stubbornRunner.kill("SIGTERM")
      const exit = await new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(
        resolve => stubbornRunner.once("exit", (code, signal) => resolve({ code, signal })),
      )
      assert.deepEqual(exit, { code: 143, signal: null }, stubbornRunnerStderr())
      assert.throws(
        () => process.kill(stubbornPid!, 0),
        (error: NodeJS.ErrnoException) => error.code === "ESRCH",
        "runner exited before the TERM-ignoring child died",
      )
      assert.equal(fs.existsSync(stubbornRoot), false, `SIGTERM leaked ${stubbornRoot}`)
      await new Promise((resolve) => setTimeout(resolve, 150))
      assert.equal(fs.existsSync(stubbornRoot), false, `late child writes recreated ${stubbornRoot}`)
      assert.equal(
        fs.existsSync(queuedPath),
        false,
        "a queued job started after the runner accepted SIGTERM",
      )
    } finally {
      if (stubbornPid !== undefined) {
        try {
          process.kill(stubbornPid, "SIGKILL")
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code !== "ESRCH") {
            throw error
          }
        }
      }
      if (fs.existsSync(queuedPath)) {
        const queued = JSON.parse(fs.readFileSync(queuedPath, "utf8")) as {
          pid: number
          state: string
        }
        assert.equal(path.dirname(queued.state), stubbornRoot)
        queuedPid = queued.pid
      }
      if (queuedPid !== undefined) {
        try {
          process.kill(queuedPid, "SIGKILL")
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code !== "ESRCH") {
            throw error
          }
        }
      }
      if (stubbornRoot !== undefined) {
        fs.rmSync(stubbornRoot, { recursive: true, force: true })
      }
    }

    // The same stubborn-signal shape, but with the fixed cost the watchdog's
    // margin exists to cover made visible (bc#8977).
    //
    // When this case was written the descendant sampler ran `spawnSync("ps")`
    // on a timer, blocking the event loop, so every sample delayed the 20 ms
    // poll each settlement phase ends on. Sampling is now asynchronous
    // (bc#8981), but settlement still waits on one final `ps` read and the
    // survivor report, so a slow `ps` remains a fixed cost the budget has to
    // cover. A slow `ps` on PATH is that cost, reproduced: a real hosted
    // runner makes it slow by being loaded, which is not something a test may
    // do to a shared machine. The exit-code table below was measured under
    // the synchronous sampler.
    //
    // This is the falsifier for the floor. Under bc#8919's margin the budget
    // at a 100 ms grace was 550 ms, and this stall spends it: the runner
    // reports a survivor and exits 1 rather than 143, which is exactly how
    // main went red. Under the floor the same run fits. Measured on an idle
    // Apple-silicon host, sampler pinned at 20 ms, exit code per stall:
    //
    //   stall   without the floor   with the floor
    //   0.3 s   1 (leak)            143
    //   0.5 s   1 (leak)            143
    //   1.5 s   1 (leak)            1 (leak)
    //
    // 0.5 s is used here, a multiple away from the boundary in both
    // directions rather than beside it.
    //
    // Known blind spot: on a host where the cancelled group dies before a
    // stalled sample can delay the poll, this case passes whether or not the
    // floor is present, so it discriminates where it was proved and not
    // necessarily everywhere it runs. The arithmetic control is the one that
    // holds on every host.
    const stallTmp = fs.mkdtempSync(path.join(workdir, "ps-stall-"))
    const stallBin = path.join(stallTmp, "bin")
    fs.mkdirSync(stallBin)
    const realPs = spawnSync("sh", ["-c", "command -v ps"], { encoding: "utf8" })
      .stdout.trim()
    assert.ok(realPs, "the stall fixture needs the real ps to delegate to")
    fs.writeFileSync(
      path.join(stallBin, "ps"),
      `#!/bin/sh\nsleep 0.5\nexec ${realPs} "$@"\n`,
      { mode: 0o755 },
    )
    const stallReady = path.join(stallTmp, "ready.json")
    const stallEnv: NodeJS.ProcessEnv = {
      ...process.env,
      TMPDIR: stallTmp,
      PATH: `${stallBin}:${process.env.PATH ?? ""}`,
      PARALLEL_CHECKS_KILL_GRACE_MS: "100",
      // Pinned so the stall lands on every poll on any host, which is what
      // makes the two cases below separate by the budget rather than by how
      // fast the machine running them happens to be.
      PARALLEL_CHECKS_DESCENDANT_SAMPLE_MS: "20",
    }
    delete stallEnv.HARN_STATE_DIR
    delete stallEnv.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
    const stallJob = nodeInline(`
const fs = require("node:fs")
process.on("SIGTERM", () => {})
${publishReadySource}
publishReady(${JSON.stringify(stallReady)}, {pid: process.pid})
setInterval(() => {}, 20)
`)
    const stallRunner = spawn(
      process.execPath,
      ["--experimental-strip-types", "--no-warnings", checksScript, "--job", "stalled", stallJob],
      { cwd: repoRoot, env: stallEnv, stdio: ["ignore", "ignore", "pipe"] },
    )
    const stallRunnerStderr = collectStderr(stallRunner)
    let stallPid: number | undefined
    try {
      const stallReadyState = await waitFor(() => {
        if (!fs.existsSync(stallReady)) {
          return undefined
        }
        return readPublishedJson(stallReady) as { pid: number }
      })
      assert.ok(stallReadyState, "the TERM-ignoring child never reported readiness")
      stallPid = stallReadyState.pid
      stallRunner.kill("SIGTERM")
      const stallExit = await new Promise<{ code: number | null }>(resolve =>
        stallRunner.once("exit", code => resolve({ code })),
      )
      assert.equal(
        stallExit.code,
        143,
        "a slow ps must not make the watchdog decide before the cleanup it supervises: "
          + stallRunnerStderr(),
      )
      assert.doesNotMatch(
        stallRunnerStderr(),
        /could not settle cancelled process groups/,
        "the run settled, so it must not report a leak",
      )
      assert.throws(
        () => process.kill(stallPid!, 0),
        (error: NodeJS.ErrnoException) => error.code === "ESRCH",
        "runner exited before the TERM-ignoring child died",
      )
    } finally {
      if (stallPid !== undefined) {
        try {
          process.kill(stallPid, "SIGKILL")
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code !== "ESRCH") {
            throw error
          }
        }
      }
    }

    // The matching "the floor does not buy silence" case is deliberately NOT
    // here. A behavioural version needs a stall large enough that no budget
    // absorbs it, and that turns out not to be a size: whether a stalled
    // sample lands during settlement at all is a race with the group's death,
    // so on a host where the group dies promptly no stall ever delays this
    // path and the run settles cleanly at any stall size. A 1.5 s stall leaked
    // here and was absorbed on a hosted Linux runner for that reason, which is
    // the same mistake this change is about: a number tuned on one machine.
    //
    // The property is held deterministically instead, in
    // scripts/tests/test-settle-policy.ts: a named survivor classifies as
    // `leaked` whatever else was observed, and this change raises the budget
    // without touching that branch or its report.

    // A leader close is not process-group settlement. The job's Node parent
    // accepts TERM normally, while its grandchild ignores TERM and closes all
    // inherited stdio, so the leader can close without waiting for the writer.
    const descendantTmp = fs.mkdtempSync(path.join(workdir, "descendant-signal-"))
    const descendantReady = path.join(descendantTmp, "ready.json")
    const descendantEnv: NodeJS.ProcessEnv = {
      ...process.env,
      TMPDIR: descendantTmp,
      PARALLEL_CHECKS_KILL_GRACE_MS: "100",
    }
    delete descendantEnv.HARN_STATE_DIR
    delete descendantEnv.PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED
    const writerSource = `
const fs = require("node:fs")
const path = require("node:path")
const state = process.env.HARN_STATE_DIR
process.on("SIGTERM", () => {})
${publishReadySource}
publishReady(${JSON.stringify(descendantReady)}, {pid: process.pid, state})
setInterval(() => {
  fs.mkdirSync(state, {recursive: true})
  fs.writeFileSync(path.join(state, "late-write"), "still alive")
}, 20)
`
    const parentJob = nodeInline(`
const {spawn} = require("node:child_process")
spawn(process.execPath, ["-e", ${JSON.stringify(writerSource)}], {stdio: "ignore"})
setInterval(() => {}, 20)
`)
    const descendantRunner = spawn(
      process.execPath,
      [
        "--experimental-strip-types",
        "--no-warnings",
        checksScript,
        "--job",
        "parent-with-descendant",
        parentJob,
      ],
      { cwd: repoRoot, env: descendantEnv, stdio: ["ignore", "ignore", "pipe"] },
    )
    const descendantRunnerStderr = collectStderr(descendantRunner)
    let descendantPid: number | undefined
    let descendantRoot: string | undefined
    try {
      const ready = await waitFor(() => {
        if (!fs.existsSync(descendantReady)) {
          return undefined
        }
        return readPublishedJson(descendantReady) as {
          pid: number
          state: string
        }
      })
      assert.ok(ready, "the TERM-ignoring descendant never reported readiness")
      descendantPid = ready.pid
      descendantRoot = path.dirname(ready.state)
      assert.equal(path.dirname(descendantRoot), descendantTmp)
      assert.match(path.basename(descendantRoot), /^burin-parallel-checks-/)

      descendantRunner.kill("SIGTERM")
      const exit = await new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(
        resolve => descendantRunner.once("exit", (code, signal) => resolve({ code, signal })),
      )
      assert.deepEqual(exit, { code: 143, signal: null }, descendantRunnerStderr())
      assert.throws(
        () => process.kill(descendantPid!, 0),
        (error: NodeJS.ErrnoException) => error.code === "ESRCH",
        "runner treated leader close as settlement while a descendant remained alive",
      )
      assert.equal(fs.existsSync(descendantRoot), false, `SIGTERM leaked ${descendantRoot}`)
      await new Promise((resolve) => setTimeout(resolve, 150))
      assert.equal(
        fs.existsSync(descendantRoot),
        false,
        `late descendant writes recreated ${descendantRoot}`,
      )
    } finally {
      if (descendantPid !== undefined) {
        try {
          process.kill(descendantPid, "SIGKILL")
        } catch (error) {
          if ((error as NodeJS.ErrnoException).code !== "ESRCH") {
            throw error
          }
        }
      }
      if (descendantRoot !== undefined) {
        fs.rmSync(descendantRoot, { recursive: true, force: true })
      }
    }

    // A timed-out triggering group settles in both scheduler modes. Fail-fast
    // closes admission; ordinary timeout waits for its own group, then starts
    // the following serialized job without cancelling the queue.
    await assertUnsuccessfulGroupSettles(workdir, "timed-out", true)
    await assertUnsuccessfulGroupSettles(workdir, "timed-out", false)

    // A nonzero leader can leave the same detached descendant behind. It has
    // the same group-lifetime contract as timeout, but keeps its failed verdict
    // and ordinary mode still admits the following job after settlement.
    await assertUnsuccessfulGroupSettles(workdir, "failed", true)
    await assertUnsuccessfulGroupSettles(workdir, "failed", false)

    // The watchdog must outlast the cleanup it supervises, not race it.
    await assertStubbornGroupOutlastsItsGraces(workdir)

    // A successful leader does not own its process group any less than a
    // failed one. Reap its TERM-ignoring descendant before deleting the live
    // entry or admitting the next serialized job, without changing its pass.
    await assertPassingGroupAdmissionReceipt(workdir, checksScript, false)

    // A job can deliberately create a new process group. That descendant is
    // still runner-owned work and must be gone before the following job starts.
    await assertPassingGroupAdmissionReceipt(workdir, checksScript, false, true)

    if (process.platform === "linux") {
      const zombie = spawnSync("python3", [
        path.join(repoRoot, "scripts/tests/fixtures/parallel-admission-subreaper.py"),
        process.execPath, "--experimental-strip-types", "--no-warnings", fileURLToPath(import.meta.url),
      ], {
        cwd: repoRoot,
        env: { ...process.env, BURIN_TEST_HELD_ZOMBIE_CHILD: "1" },
        encoding: "utf8",
        timeout: 10_000,
      })
      assert.equal(zombie.status, 0, `${zombie.error ?? ""}\n${zombie.stdout}\n${zombie.stderr}`)
      const held = zombie.stdout.split("\n").filter(line => line.startsWith("{"))
        .map(line => JSON.parse(line)).find(row => row.schema === "burin.parallel-checks.held-zombie.v1")
      assert.ok(held?.pid > 0 && held.current?.status === 5 && held.kill_zero_exists === true)
      assert.deepEqual(held.pending, [])
    }

    // A measured live descendant after both signals must fail the real CLI.
    await assertPassingGroupAdmissionReceipt(workdir, checksScript, true, true, true)

    // Mutation/negative control: remove only the completed-job settlement await.
    // The same following job then observes the old descendant alive at its own
    // admission boundary, proving the receipt would fail on the pre-fix behavior.
    await assertPassingGroupAdmissionReceipt(
      workdir,
      preSettlementAdmissionMutant(workdir),
      true,
    )
  }

  console.log("test-run-parallel-checks: OK")
} finally {
  if (previousRuntime === undefined) delete process.env.BURIN_HARN_BINARY
  else process.env.BURIN_HARN_BINARY = previousRuntime
  fs.rmSync(workdir, { recursive: true, force: true })
}
