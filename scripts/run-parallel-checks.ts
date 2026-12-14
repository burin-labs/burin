import { type ChildProcess, execFile, spawn } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"
import { readCpuCapacity } from "./lib/cpu-capacity.ts"
import { allocateHostScratch, cleanupHostScratch, readDelegatedScratch, recordNativeScratch, writeScratchOwner } from "./lib/owned-scratch-host.mjs"
import { beginCustodyReport, finalizeCustodyReport, recordControllerFailure, recordDiagnosticCustody, resolveJobLauncher, startOwnedProcess, type OwnedProcess, type Context } from "./lib/process-custody.ts"

import {
  readRegistry,
  applyDerivedBudgets,
  resolveChildShardWeights,
} from "./lib/ci-step-budget-registry.ts"
export { applyDerivedBudgets } from "./lib/ci-step-budget-registry.ts"
import {
  classifyParallelCheck, ratchetAssertionFromOutput, writeCheckVerdicts, type CheckVerdict,
  RATCHET_ASSERTION_PREFIX,
} from "./ci-check-verdict.ts"
import {
  classifySettlement,
  DEFAULT_KILL_GRACE_MS,
  processTableReadTimeoutMs,
  settleWatchdogMs,
} from "./lib/settle-policy.ts"

export type Job = {
  label: string
  command: string
  ratchetSource?: string
  /** Trusted launcher projection: exact argv and unchanged protocol streams. */
  argv?: string[]
  transparent?: boolean
  /** Explicit finite input. Omitted transparent input retains inherited streams. */
  stdin?: string
  // Wall-clock budget in milliseconds. When it elapses the job's process
  // group is SIGTERMed (then SIGKILLed after a grace window) and the job is
  // reported as a hang rather than a slow pass. Undefined = no budget.
  timeoutMs?: number
}

type JobOutcome = "passed" | "failed" | "timed-out" | "terminated"

type RunningJob = Job & {
  pid: number | undefined
  outcome: JobOutcome
  exitCode: number | null
  exitSignal?: NodeJS.Signals
  startedAtMs: number
  elapsedMs: number | null
  output: string[]
  assertionOutput: string[]
  // Elapsed time of a first attempt that hit its budget; this record is the rerun.
  timedOutFirstAttemptMs?: number | null
}

type TerminationKind = "cancellation" | "cleanup"

type LiveJob = {
  nativeOwner?: OwnedProcess
  running: RunningJob
  done: Promise<RunningJob>
  terminate: (kind: TerminationKind, signal?: "SIGINT" | "SIGTERM" | "SIGHUP") => void
  awaitSettlement: () => Promise<void>
  // Survivors plus every process-table read the answer depended on that could
  // not be made, each named as "<job>: <reason>".
  survivingPids: () => Promise<{ pids: number[]; unmeasured: string[] }>
  // Reads cleanup relied on that could not be made, named the same way.
  unmeasuredReads: () => string[]
  observedDescendants: () => number
  descendantCleanup: () => DescendantCleanupEntry[]
  cleanupScratch: () => void
}

// How long a SIGTERMed process group has to exit before we escalate to
// SIGKILL. Mirrors the `timeout --kill-after=20` the inline CI step used so a
// wedged child can never outlive its budget. Overridable for fast tests.
const KILL_GRACE_MS = positiveIntegerEnv("PARALLEL_CHECKS_KILL_GRACE_MS", DEFAULT_KILL_GRACE_MS)

// How long the settlement watchdog waits for already-dead groups to finish
// writing their cleanup receipts before reporting the receipts as pending.
const RECEIPT_GRACE_MS = positiveIntegerEnv("PARALLEL_CHECKS_RECEIPT_GRACE_MS", 250)

// How long the settlement watchdog gives the cleanup it supervises, derived
// from that cleanup's own phases rather than set by hand (bc#8912).
//
// Settlement runs three bounded waits in sequence, each one grace long: the
// leader's group has until its kill timer fires, then an escaped descendant
// has a grace to honour SIGTERM, then it has a grace to die on SIGKILL. A
// watchdog of two graces was therefore smaller than its own worst case, and a
// loaded machine made the supervisor decide before the work it supervises
// could finish. Measured on a hosted runner: at a 300 ms grace the watchdog
// was 850 ms against a 900 ms worst case, and main went red with a descendant
// still alive after the runner exited.
//
// The margin on top covers what the phases do not: a `ps` subprocess per
// liveness sample, 20 ms poll granularity, and event-loop delay under load.
// Those costs do not scale with the grace, so the margin has a floor that does
// not either: it used to scale, which made it smallest exactly where the fixed
// costs were the largest share of the budget (bc#8977).
const SETTLE_WATCHDOG_MS = settleWatchdogMs(KILL_GRACE_MS, RECEIPT_GRACE_MS)

// Fraction of its wall-clock budget a *passing* check may consume before that
// budget counts as a latent flake. Shared-runner contention swings job
// wall-clock by more than the remaining margin once a check is this close, so
// the next busy run turns it red — and under --fail-fast that timeout also
// terminates its siblings, burying whatever they were about to report. Naming a
// thin budget on the green run is what lets it be fixed before it fires.
const BUDGET_WARN_RATIO = ratioEnv("PARALLEL_CHECKS_BUDGET_WARN_RATIO", 0.5)

// Lines of a failed job's captured output to echo, so a failure is diagnosable
// without scrolling past the interleaved live stream of every sibling.
const FAIL_TAIL_LINES = 80

const inGitHubActions = process.env.GITHUB_ACTIONS === "true"

function formatElapsedMs(elapsedMs: number | null): string {
  if (elapsedMs === null) {
    return "unknown"
  }
  return `${(elapsedMs / 1000).toFixed(1)}s`
}

function positiveIntegerEnv(name: string, fallback: number): number {
  const raw = process.env[name]
  if (raw === undefined) {
    return fallback
  }
  const value = Number(raw)
  return Number.isInteger(value) && value > 0 ? value : fallback
}

function ratioEnv(name: string, fallback: number): number {
  const raw = process.env[name]
  if (raw === undefined) {
    return fallback
  }
  const value = Number(raw)
  return Number.isFinite(value) && value > 0 && value <= 1 ? value : fallback
}

function defaultMaxConcurrency(): number {
  const cores = readCpuCapacity().cpus
  return positiveIntegerEnv("PARALLEL_CHECKS_MAX_CONCURRENCY", Math.max(1, Math.min(4, cores)))
}

type ParsedArgs = {
  jobs: Job[]
  failFast: boolean
  summaryJson?: string
  // Registry site whose recorded observations size this fan-out's children, and
  // the runner tier to size them for. Mutually exclusive with --timeout: a
  // caller either derives every child budget from measurement or types every
  // one by hand, and a run that does both has two owners for the same number.
  budgetSite?: string
  budgetTier?: string
  shardIndex?: number
  shardTotal?: number
  // Maximum number of jobs allowed to run at once. The shared default is
  // bounded by host parallelism and capped at four; callers can override it
  // structurally with --max-concurrency or PARALLEL_CHECKS_MAX_CONCURRENCY.
  maxConcurrency: number
}

export function parseArgs(argv: string[]): ParsedArgs {
  const jobs: Job[] = []
  const jobLabels = new Set<string>()
  let failFast = false
  let summaryJson: string | undefined
  let budgetSite: string | undefined
  let budgetTier: string | undefined
  let shardIndex: number | undefined
  let shardTotal: number | undefined
  let maxConcurrency = defaultMaxConcurrency()
  for (let index = 0; index < argv.length; ) {
    const token = argv[index]
    if (token === "--shard-index" || token === "--shard-total") {
      const value = Number(argv[index + 1])
      if (!Number.isInteger(value) || value <= 0) {
        throw new Error(`${token} requires a positive integer`)
      }
      if (token === "--shard-index") shardIndex = value
      else shardTotal = value
      index += 2
      continue
    }
    if (token === "--budget-site" || token === "--budget-tier") {
      const value = argv[index + 1]
      if (!value || value.startsWith("--")) {
        throw new Error(`${token} requires a value`)
      }
      if (token === "--budget-site") budgetSite = value
      else budgetTier = value
      index += 2
      continue
    }
    if (token === "--fail-fast") {
      failFast = true
      index += 1
      continue
    }
    if (token === "--max-concurrency") {
      const value = Number(argv[index + 1])
      if (!Number.isInteger(value) || value <= 0) {
        throw new Error(
          `--max-concurrency requires a positive integer, got: ${argv[index + 1]}`,
        )
      }
      maxConcurrency = value
      index += 2
      continue
    }
    if (token === "--summary-json") {
      const value = argv[index + 1]
      if (!value) {
        throw new Error("--summary-json requires an output path")
      }
      summaryJson = value
      index += 2
      continue
    }
    if (token === "--timeout") {
      const seconds = Number(argv[index + 1])
      const lastJob = jobs[jobs.length - 1]
      if (!lastJob) {
        throw new Error("--timeout must follow a --job")
      }
      if (!Number.isFinite(seconds) || seconds <= 0) {
        throw new Error(`--timeout requires a positive seconds value, got: ${argv[index + 1]}`)
      }
      lastJob.timeoutMs = seconds * 1000
      index += 2
      continue
    }
    if (token === "--ratchet-source") {
      const lastJob = jobs[jobs.length - 1]
      const source = argv[index + 1]
      if (!lastJob || !source || source.startsWith("--")) {
        throw new Error("--ratchet-source requires a source path after --job")
      }
      lastJob.ratchetSource = source
      index += 2
      continue
    }
    if (token === "--job" || token === "--job-argv") {
      const label = argv[index + 1]
      const command = argv[index + 2]
      if (!label || !command) {
        throw new Error("--job requires <label> <command>")
      }
      if (jobLabels.has(label)) {
        throw new Error(`duplicate --job label: ${label}`)
      }
      jobLabels.add(label)
      if (token === "--job-argv") {
        const values: unknown = JSON.parse(command)
        if (!Array.isArray(values) || values.length === 0 ||
            values.some(value => typeof value !== "string") || !values[0]) {
          throw new Error("--job-argv requires a non-empty executable argv array")
        }
        jobs.push({label, command: JSON.stringify(values), argv: values})
      } else {
        jobs.push({ label, command })
      }
      index += 3
      continue
    }
    throw new Error(`unexpected argument: ${token}`)
  }
  if (jobs.length === 0) {
    throw new Error("at least one --job <label> <command> pair is required")
  }
  if ((shardIndex === undefined) !== (shardTotal === undefined)) {
    throw new Error("--shard-index and --shard-total must be supplied together")
  }
  if (shardIndex !== undefined && shardTotal !== undefined) {
    if (shardIndex > shardTotal || shardTotal > jobs.length) {
      throw new Error("shards must be nonempty and --shard-index must not exceed --shard-total")
    }
  }
  // Checked after the loop, not at the flag, so the refusal does not depend on
  // which of the two appeared first on the command line.
  if (budgetSite !== undefined) {
    const handSet = jobs.filter(job => job.timeoutMs !== undefined).map(job => job.label)
    if (handSet.length > 0) {
      throw new Error(
        `--budget-site ${budgetSite} derives every child budget from recorded ` +
          `observations, but ${handSet.join(", ")} also carries a hand-set --timeout. ` +
          "A typed number beside a derived one is how the registry stops being the " +
          "owner; record the measurement instead of re-typing a bound.",
      )
    }
    if (budgetTier === undefined) {
      throw new Error("--budget-site requires --budget-tier")
    }
  } else if (budgetTier !== undefined) {
    throw new Error("--budget-tier requires --budget-site")
  }
  return {
    jobs,
    failFast,
    summaryJson,
    maxConcurrency,
    budgetSite,
    budgetTier,
    shardIndex,
    shardTotal,
  }
}

export function partitionJobs(jobs: readonly Job[], total: number, weights?: ReadonlyMap<string, number>): Job[][] {
  const shards = Array.from({ length: total }, () => ({ jobs: [] as Job[], weight: 0, unmeasured: 0 }))
  const weighted = jobs.map((job, index) => ({ job, index, weight: weights?.get(job.label) }))
    .sort((a, b) => (b.weight ?? -1) - (a.weight ?? -1) || a.index - b.index)
  for (const { job, weight } of weighted) {
    // Unmeasured groups need an even split; no duration estimate exists.
    const shard = shards.reduce((least, candidate) => {
      if (weight === undefined && candidate.unmeasured !== least.unmeasured) {
        return candidate.unmeasured < least.unmeasured ? candidate : least
      }
      return candidate.weight < least.weight ? candidate : least
    })
    shard.jobs.push(job)
    if (weight === undefined) shard.unmeasured += 1
    else shard.weight += weight
  }
  // Start unmeasured work early so a new slow suite cannot become the serial tail.
  return shards.map(shard => [
    ...shard.jobs.filter(job => !weights?.has(job.label)),
    ...shard.jobs.filter(job => weights?.has(job.label)),
  ])
}

// A job that never started because a fail-fast abort fired before a worker
// could pick it up. Reported like a terminated sibling so the timing summary
// still accounts for every job the caller listed.
function notStarted(job: Job): RunningJob {
  return {
    ...job,
    pid: undefined,
    outcome: "terminated",
    exitCode: null,
    startedAtMs: 0,
    elapsedMs: null,
    output: [],
    assertionOutput: [],
  }
}

function pipeOutput(
  stream: NodeJS.ReadableStream | null,
  job: RunningJob,
  writer: (chunk: string | Buffer) => void,
): void {
  if (!stream) {
    return
  }
  if (job.transparent) {
    stream.on("data", chunk => writer(chunk))
    return
  }
  let buffered = ""
  stream.setEncoding("utf8")
  stream.on("data", (chunk: string) => {
    buffered += chunk
    const lines = buffered.split(/\r?\n/)
    buffered = lines.pop() ?? ""
    for (const line of lines) {
      if (line.startsWith(RATCHET_ASSERTION_PREFIX)) job.assertionOutput.push(line)
      const rendered = `[${job.label}] ${line}`
      job.output.push(rendered)
      writer(`${rendered}\n`)
    }
  })
  stream.on("end", () => {
    if (!buffered) {
      return
    }
    const rendered = `[${job.label}] ${buffered}`
    if (buffered.startsWith(RATCHET_ASSERTION_PREFIX)) job.assertionOutput.push(buffered)
    job.output.push(rendered)
    writer(`${rendered}\n`)
  })
}

// On POSIX, run each job in its own process group (detached) so a timeout or
// fail-fast abort can take down the whole subtree — `harn test` forks parallel
// workers that would otherwise outlive a kill aimed at the shell alone. Windows
// has no process groups; fall back to killing the child directly (the kill path
// only fires under --fail-fast/--timeout, which today only the Linux CI lane
// uses).
const posix = process.platform !== "win32"
const derivedHarnJobsEnv = "PARALLEL_CHECKS_HARN_TEST_JOBS_DERIVED"
const derivedStateDirEnv = "PARALLEL_CHECKS_HARN_STATE_DIR_DERIVED"

// Harn writes event state into `HARN_STATE_DIR`, defaulting to a `.harn`
// directory beside the working directory when nothing sets it. Every job in a
// fan-out shares one working directory, so an unset variable points concurrent
// jobs at a single event store and leaves that store inside the checkout.
//
// Give the run one state root outside the tree and each job its own directory
// under it, so jobs cannot interleave writes into one store. An operator who
// sets `HARN_STATE_DIR` keeps it: they asked for a specific location, and
// per-job subdivision would silently ignore that.
//
// A fan-out job is often another fan-out, so the inherited variable is
// ambiguous on its own: it is either an operator's location or the per-job
// directory the outer runner just derived. Reading a derived value as an
// operator override is what makes nested siblings share one store, so the
// outer runner marks what it injected and a nested runner subdivides it
// again — inside the parent's directory, which keeps one run's event state
// under one root.
const inheritedStateDir = process.env.HARN_STATE_DIR
const inheritedStateIsDerived = process.env[derivedStateDirEnv] === "1"
const operatorStateDir = inheritedStateIsDerived ? undefined : inheritedStateDir
let derivedStateRoot: string | undefined

function createDerivedStateRoot(): string {
  const parent =
    inheritedStateIsDerived && inheritedStateDir !== undefined && inheritedStateDir !== ""
      ? inheritedStateDir
      : os.tmpdir()
  fs.mkdirSync(parent, {recursive: true})
  return fs.mkdtempSync(path.join(parent, "burin-parallel-checks-"))
}

function jobStateDir(label: string): string | undefined {
  if (operatorStateDir !== undefined && operatorStateDir !== "") {
    return undefined
  }
  derivedStateRoot ??= createDerivedStateRoot()
  // Labels are display text. Use them only as a prefix: mkdtemp owns unique
  // allocation, and the suffix prevents `.` or `..` from becoming path steps.
  // Fold separators before joining so every job stays beneath its run root.
  const safe = label.replace(/[^A-Za-z0-9_.-]/g, "_")
  return fs.mkdtempSync(path.join(derivedStateRoot, `${safe}-`))
}

// Jobs still running, so an interrupt can take their process groups down
// before their state root is removed underneath them.
const liveJobs = new Set<LiveJob>()
let cancellationAccepted = false

function processGroupAlive(leaderPid: number | undefined): boolean {
  if (leaderPid === undefined) {
    return false
  }
  try {
    process.kill(posix ? -leaderPid : leaderPid, 0)
    return true
  } catch (error) {
    return (error as NodeJS.ErrnoException).code !== "ESRCH"
  }
}

/**
 * Read the process table without blocking the event loop.
 *
 * This used to be `spawnSync`, which stalled every pending timer for as long
 * as `ps` took, including the 20 ms settlement polls and the grace-period
 * kill timer, so a slow `ps` on a loaded runner became an overrun settlement
 * rather than a late sample (bc#8981).
 *
 * A read has exactly three outcomes, decided on the child's typed result and
 * never on error text:
 *
 * - `rows`: the table was read.
 * - `unmeasured`: the read timed out. Every read is bounded, because an
 *   unbounded one let a hung `ps` wedge cleanup (settlement and the survivor
 *   probe both wait on a read). A hang is a fault in this run, so settlement
 *   fails and names it.
 * - `unavailable`: `ps` could not run here. The spawn was refused (no `ps`, or
 *   a sandbox forbidding it), or it ended on its own with a failure status or
 *   signal, as it does inside a sandbox that hides other processes. That
 *   environment can never track descendants, so failing would red every run
 *   there without reporting a fault. The run says so once and settlement
 *   falls back to what it can still prove: the job's own exit and the
 *   process-group signal probe. It never claims survivors it cannot see.
 *
 * Neither failure is ever read as "no processes".
 */
type ProcessTableRead = { rows: number[][] } | { unmeasured: string } | { unavailable: string }

const PROCESS_TABLE_READ_TIMEOUT_MS = processTableReadTimeoutMs(KILL_GRACE_MS)

let processTableUnavailableNoted = false

function noteProcessTableUnavailable(reason: string): void {
  if (processTableUnavailableNoted) {
    return
  }
  processTableUnavailableNoted = true
  process.stderr.write(
    `the process table cannot be read here (${reason}); descendants that leave ` +
      "a job's process group cannot be tracked or cleaned up by this run\n",
  )
}

/** Why the spawn of `ps` was refused, from the error's typed code. */
function notRunnableReason(error: unknown): string {
  return `spawn ps ${(error as NodeJS.ErrnoException).code ?? "refused"}`
}

async function readProcessTable(columns: string[]): Promise<ProcessTableRead> {
  let child: ChildProcess
  try {
    // Its own process group (`detached`), so abandoning the read can reap
    // whatever the helper forked along with it. spawn throws synchronously
    // when the spawn itself is refused.
    child = spawn("ps", ["-axo", columns.map(c => `${c}=`).join(",")], {
      detached: posix,
      stdio: ["ignore", "pipe", "ignore"],
    })
  } catch (error) {
    return { unavailable: notRunnableReason(error) }
  }
  const chunks: Buffer[] = []
  child.stdout?.on("data", (chunk: Buffer) => chunks.push(chunk))
  let timer: NodeJS.Timeout | undefined
  const outcome = await Promise.race([
    new Promise<{ exitCode: number | null; signal: NodeJS.Signals | null } | { error: Error }>(
      resolve => {
        child.once("error", error => resolve({ error }))
        child.once("close", (exitCode, signal) => resolve({ exitCode, signal }))
      },
    ),
    new Promise<"timed-out">(resolve => {
      timer = setTimeout(() => resolve("timed-out"), PROCESS_TABLE_READ_TIMEOUT_MS)
    }),
  ])
  clearTimeout(timer)
  if (outcome === "timed-out") {
    // Raced rather than awaiting `close`, which waits for every holder of the
    // stdout pipe, and a grandchild the helper forked can hold that pipe long
    // after the helper dies.
    //
    // The kill targets the helper's whole process group, not just the helper:
    // a forked child would otherwise outlive the runner, and the runner must
    // never leave descendants of its own behind. Dropping our end of the pipe
    // and the child handle then keeps the abandoned read from holding the
    // runner open at a natural exit.
    try {
      if (posix && child.pid !== undefined) {
        process.kill(-child.pid, "SIGKILL")
      } else {
        child.kill("SIGKILL")
      }
    } catch {
      // The group is already gone.
    }
    child.stdout?.destroy()
    child.unref()
    return { unmeasured: `ps timed out after ${PROCESS_TABLE_READ_TIMEOUT_MS}ms` }
  }
  if ("error" in outcome) {
    return { unavailable: notRunnableReason(outcome.error) }
  }
  if (outcome.exitCode !== 0) {
    return {
      unavailable:
        outcome.signal !== null ? `ps ended on ${outcome.signal}` : `ps exited ${outcome.exitCode}`,
    }
  }
  const stdout = Buffer.concat(chunks).toString("utf8")
  const rows = stdout.split(/\r?\n/).map(line => line.trim()).filter(Boolean)
    .map(line => line.split(/\s+/).map(Number))
  if (rows.length === 0 || rows.some(row => row.length !== columns.length || !row.every(Number.isInteger))) {
    return {unmeasured: "ps returned an empty or malformed process table"}
  }
  return {rows}
}

async function processGroupMembers(
  leaderPid: number | undefined,
): Promise<{ pids: number[]; unmeasured?: string }> {
  // The signal probe is authoritative for whether the group exists at all, so
  // a dead group needs no table read.
  if (leaderPid === undefined || !processGroupAlive(leaderPid)) {
    return { pids: [] }
  }
  if (!posix) {
    return { pids: [leaderPid] }
  }
  const read = await readProcessTable(["pid", "pgid"])
  if ("unmeasured" in read) {
    // The group is alive, so its leader id names a real survivor even though
    // the members could not be listed.
    return { pids: [leaderPid], unmeasured: read.unmeasured }
  }
  if ("unavailable" in read) {
    noteProcessTableUnavailable(read.unavailable)
    return { pids: [leaderPid] }
  }
  return { pids: read.rows.filter(([, group]) => group === leaderPid).map(([pid]) => pid) }
}

// How often a live job's descendant set is sampled. A descendant that spawns
// itself detached leaves the job's process group AND its session, so the
// negative-pid signal cannot reach it and `processGroupMembers` cannot see it
// (bc#8568). The only way to reach it later is to have written its pid down
// while it was still reachable, which is what sampling does.
const DESCENDANT_SAMPLE_MS = positiveIntegerEnv("PARALLEL_CHECKS_DESCENDANT_SAMPLE_MS", 50)

type DescendantOutcome = "signalled" | "already-gone" | "survived"

type DescendantCleanupEntry = {
  pid: number
  outcome: DescendantOutcome
  identity: ProcessIdentity
}

export type ProcessIdentity = {
  pid: number
  uid: number
  birth: [number, number]
  boot?: string
}

function identityKey(identity: ProcessIdentity): string {
  return JSON.stringify([identity.pid, identity.uid, identity.birth, identity.boot ?? null])
}

const processObserver = fileURLToPath(new URL("./lib/parallel-check-processes.py", import.meta.url))

function observeProcesses<T>(request: object, timeoutMs = PROCESS_TABLE_READ_TIMEOUT_MS): Promise<T> {
  return new Promise((resolve, reject) => {
    const helper = execFile("python3", [processObserver], {
      timeout: timeoutMs,
      killSignal: "SIGKILL",
      maxBuffer: 16 * 1024 * 1024,
    }, (error, stdout, stderr) => {
      if (error) {
        reject(new Error(`kernel process observation failed: ${error.message}; ${stderr.trim()}`))
        return
      }
      try { resolve(JSON.parse(stdout) as T) } catch (error) { reject(error) }
    })
    helper.stdin?.on("error", () => {})
    helper.stdin?.end(JSON.stringify(request))
  })
}

export function settleDescendants(processes: ProcessIdentity[], graceMs = KILL_GRACE_MS): Promise<DescendantCleanupEntry[]> {
  return observeProcesses({ action: "settle", processes, grace_ms: graceMs },
    2 * graceMs + PROCESS_TABLE_READ_TIMEOUT_MS)
}

/**
 * Kernel identities currently reachable from the birth-bound leader by
 * parent-child ancestry. Group termination remains the owning group path.
 *
 * Ancestry is what catches a descendant that has left the group. It only works
 * while an intermediate parent still links the two: once that parent exits the
 * child is reparented away and nothing connects it to this job. That is why
 * this is sampled repeatedly rather than read once at cleanup.
 */
async function reachableDescendants(
  leaderPid: number | undefined,
  root: ProcessIdentity | undefined,
  canAdoptRoot: boolean,
): Promise<{ root?: ProcessIdentity; processes: ProcessIdentity[] } | { unmeasured: string }> {
  if (leaderPid === undefined || !posix) {
    return { processes: [] }
  }
  const read = await readProcessTable(["pid", "ppid", "pgid"])
  if ("unmeasured" in read) {
    return read
  }
  if ("unavailable" in read) {
    noteProcessTableUnavailable(read.unavailable)
    return { processes: [] }
  }
  if (!canAdoptRoot) return { processes: [] }
  try {
    return await observeProcesses({ action: "capture", leader: leaderPid, root, rows: read.rows })
  } catch (error) {
    return { unmeasured: String(error) }
  }
}

export type DescendantSampler = {
  /** A periodic sample. Skipped, not queued, while another is in flight. */
  tick: () => void
  /**
   * The last sample. Forks a fresh read at once, even beside an in-flight
   * one, because an in-flight table may predate the moment that matters; it
   * resolves once both have been recorded.
   */
  final: () => Promise<void>
  /**
   * Why the final sample could not read the process table, if it could not.
   * A periodic read that fails only leaves a gap between samples; the final
   * read is the one cleanup relies on, so its failure has to be reported.
   */
  finalUnmeasured: () => string | undefined
}

/**
 * Accumulate `leaderPid`'s reachable descendants into `into`.
 *
 * A timer tick that lands while the previous `ps` is still running is dropped
 * rather than stacked: on a loaded runner a sample can outlast the interval,
 * and stacking would fork one more `ps` per tick onto the machine that is
 * already too slow. The in-flight sample's answer is no older than the one
 * the skipped tick would have produced.
 */
export function createDescendantSampler(
  leaderPid: number | undefined,
  into: Map<string, ProcessIdentity>,
  leaderHeld: () => boolean = () => true,
): DescendantSampler {
  let inFlight: Promise<void> | undefined
  let finalUnmeasured: string | undefined
  let root: ProcessIdentity | undefined
  const sample = (onUnmeasured?: (reason: string) => void): Promise<void> => {
    // The first identity needs the actual ChildProcess's custody. Once bound,
    // the observer checks the birth identity even after Node has reaped it.
    const canAdoptRoot = root !== undefined || leaderHeld()
    const run: Promise<void> = reachableDescendants(leaderPid, root, canAdoptRoot)
      .then(read => {
        if ("unmeasured" in read) {
          onUnmeasured?.(read.unmeasured)
          return
        }
        if (root === undefined && !leaderHeld()) return
        if (read.root === undefined) return
        if (root !== undefined && identityKey(root) !== identityKey(read.root)) return
        root ??= read.root
        for (const identity of read.processes) {
          if (identity.pid !== process.pid) into.set(identityKey(identity), identity)
        }
      })
      .finally(() => {
        if (inFlight === run) {
          inFlight = undefined
        }
      })
    inFlight = run
    return run
  }
  return {
    tick: () => {
      if (inFlight === undefined) {
        void sample()
      }
    },
    final: async () => {
      const previous = inFlight
      await Promise.all([
        previous,
        sample(reason => {
          finalUnmeasured = reason
        }),
      ])
    },
    finalUnmeasured: () => finalUnmeasured,
  }
}

// Wait through the TERM -> grace -> KILL lifecycle until every process group
// is absent. A leader's close event is only one input to that lifecycle: a
// TERM-ignoring descendant can remain in the group after the leader closes.
// Removing the state root or exiting before this returns lets that descendant
// recreate state after cleanup and escape the runner.
async function awaitJobsSettlement(snapshot: LiveJob[]): Promise<boolean> {
  if (snapshot.length === 0) {
    return true
  }
  const native = snapshot.filter(job => job.nativeOwner !== undefined)
  if (native.length > 0) {
    // A watchdog or sampled empty table cannot replace the native receipt.
    // Strict measurements retain this owner until late evidence reconciles.
    await Promise.all(native.map(job => job.awaitSettlement()))
    for (const job of native) {
      const custody = job.nativeOwner!.custody()
      process.stderr.write(`${JSON.stringify({schema: "burin.parallel-checks.custody.v1", job: job.running.label, ...custody})}\n`)
      if (custody.status === "complete") job.cleanupScratch()
    }
    return await awaitJobsSettlement(snapshot.filter(job => job.nativeOwner === undefined))
  }

  let settleTimer: NodeJS.Timeout | undefined
  const outcome = await Promise.race([
    Promise.allSettled(snapshot.map(job => job.awaitSettlement())).then(
      results => results.every(result => result.status === "fulfilled") ? "settled" as const : "rejected" as const,
    ),
    new Promise<"timed-out">(resolve => {
      // This watchdog is deliberately referenced: if SIGKILL is refused, the
      // runner must remain alive long enough to retain and report its evidence.
      settleTimer = setTimeout(() => resolve("timed-out"), SETTLE_WATCHDOG_MS)
    }),
  ])
  clearTimeout(settleTimer)
  if (outcome === "rejected") {
    process.stderr.write("retaining owned scratch because a process settlement rejected\n")
    return false
  }
  if (outcome === "settled") {
    const survivors = snapshot.flatMap(job => job.descendantCleanup())
      .filter(entry => entry.outcome === "survived")
    if (survivors.length > 0) {
      process.stderr.write(`could not settle descendants; surviving pids: ${survivors.map(entry => entry.pid).join(", ")}\n`)
      return false
    }
    // Settlement returning is not the same as cleanup having been watched: if
    // the final descendant read could not be made, an escaped descendant would
    // be absent from the cleanup for want of data. Say which read, and fail.
    const unmeasured = snapshot.flatMap(job => job.unmeasuredReads())
    if (unmeasured.length > 0) {
      reportUnmeasuredSettlement(unmeasured)
      return false
    }
    for (const job of snapshot) job.cleanupScratch()
    return true
  }

  // The watchdog bounds how long the runner waits; it does not observe whether
  // anything is still alive. Every wait below it polls, so a group reaped just
  // after the last poll leaves the race unresolved while nothing survives. Ask
  // the liveness probe before reporting: a settlement failure has to name the
  // processes that outlived cleanup, and a report of "unknown" survivors would
  // be the runner declaring a leak it cannot see, on a loaded machine, as a
  // timing outcome. Nothing alive means the groups did settle, so the run is
  // reported as settled.
  const probes = await Promise.all(snapshot.map(job => job.survivingPids()))
  const survivingPids = [...new Set(probes.flatMap(probe => probe.pids))]
  const unmeasured = probes.flatMap(probe => probe.unmeasured)
  const verdict = classifySettlement(
    survivingPids,
    snapshot.reduce((total, job) => total + job.observedDescendants(), 0),
    unmeasured,
  )
  if (verdict === "unmeasured") {
    reportUnmeasuredSettlement(unmeasured)
    return false
  }
  if (verdict !== "leaked") {
    // The run still proceeds on an unobserved settlement, because refusing on
    // a possibility nothing can see would red every ordinary timeout. It says
    // which of the two cases it is rather than reporting both as settled.
    if (verdict === "unobserved") {
      process.stderr.write(
        "cancelled process groups are gone, but no descendant was ever sampled, so " +
          "cleanup of an escaped descendant would not have been seen by this run\n",
      )
    }
    // Give the per-job settlements a bounded moment to finish writing their
    // cleanup receipts. This stays bounded on purpose: the watchdog exists so
    // a settlement that never returns cannot hang the runner, and awaiting it
    // here without a bound would hand that back. A settlement still pending
    // when the grace elapses is reported as a missing receipt, because a
    // receipt nobody wrote must not read the same as a job with nothing to
    // clean up.
    let receiptTimer: NodeJS.Timeout | undefined
    const receipts = await Promise.race([
      Promise.allSettled(snapshot.map(job => job.awaitSettlement())).then(
        results => results.every(result => result.status === "fulfilled") ? "written" as const : "rejected" as const,
      ),
      new Promise<"pending">(resolve => {
        receiptTimer = setTimeout(() => resolve("pending"), RECEIPT_GRACE_MS)
      }),
    ])
    clearTimeout(receiptTimer)
    if (receipts === "pending") {
      process.stderr.write(
        "cancelled process groups are gone but their cleanup receipts are still pending; " +
          `settlement did not return within ${RECEIPT_GRACE_MS}ms\n`,
      )
    }
    if (receipts === "written" && verdict === "settled") {
      for (const job of snapshot) job.cleanupScratch()
    } else {
      process.stderr.write("retaining owned scratch because settlement evidence is incomplete\n")
    }
    return true
  }
  process.stderr.write(
    `could not settle cancelled process groups; surviving pids: ` +
      `${survivingPids.join(", ")}` +
      (unmeasured.length > 0 ? `; unmeasured reads: ${unmeasured.join("; ")}` : "") +
      "\n",
  )
  if (derivedStateRoot !== undefined) {
    process.stderr.write(`retaining Harn event state for this run: ${derivedStateRoot}\n`)
  }
  return false
}

function reportUnmeasuredSettlement(unmeasured: readonly string[]): void {
  process.stderr.write(
    "could not verify that process groups settled; the process table could not be read: " +
      `${unmeasured.join("; ")}\n`,
  )
  if (derivedStateRoot !== undefined) {
    process.stderr.write(`retaining Harn event state for this run: ${derivedStateRoot}\n`)
  }
}

// Cancellation has one owner, whether it came from an external signal or a
// fail-fast sibling. It closes admission before taking the live-job snapshot,
// terminates every group in that snapshot, and delegates the one bounded group
// settlement implementation above. The triggering failed job remains live
// until this returns, so its own grace-period KILL cannot be orphaned at exit.
async function terminateAndSettle(
  jobs: Iterable<LiveJob>,
  signal?: "SIGINT" | "SIGTERM" | "SIGHUP",
): Promise<boolean> {
  cancellationAccepted = true
  const snapshot = [...jobs]
  for (const job of snapshot) {
    try { job.terminate("cancellation", signal) } catch {
      // Continue settling every held owner even if control diagnostics fail.
      try { process.stderr.write(`could not request cancellation for ${job.running.label}; retaining custody\n`) } catch {}
    }
  }
  return await awaitJobsSettlement(snapshot)
}

// Runs on every exit path, including the explicit `process.exit` the failure
// report takes. A failing run keeps its event state and says where it is,
// because that store is the evidence for why a check failed; a passing run has
// nothing to look at and removes it.
process.on("exit", code => {
  if (derivedStateRoot === undefined) {
    return
  }
  if (code !== 0) {
    process.stderr.write(`Harn event state for this run: ${derivedStateRoot}\n`)
    return
  }
  fs.rmSync(derivedStateRoot, {recursive: true, force: true})
})

// A signal is not an ordinary exit: Node's default action terminates the
// process without running `exit` handlers, so a cancelled CI job or a local
// Ctrl-C left one state root per attempt under the temporary directory with
// nothing that would ever collect them. Retention on a nonzero exit is for a
// failure someone is going to read; an interrupted run has no such report, so
// it cleans up.
let signalSettlement: Promise<void> | undefined

async function settleSignal(signal: "SIGINT" | "SIGTERM" | "SIGHUP"): Promise<void> {
  if (!(await terminateAndSettle(liveJobs, signal))) {
    process.exit(1)
  }
  await finalizeCustodyReport()
  try {
    if (derivedStateRoot !== undefined) {
      fs.rmSync(derivedStateRoot, {recursive: true, force: true})
      derivedStateRoot = undefined
    }
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    process.stderr.write(`could not clean cancelled run state: ${message}\n`)
    process.exit(1)
  }
  // Exit with the shell's convention for a signal death, which the default
  // action would have produced.
  process.exit(128 + (os.constants.signals[signal] ?? 0))
}

for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) {
  process.on(signal, () => {
    if (signalSettlement !== undefined) {
      return
    }
    // settleSignal enters terminateAndSettle synchronously before its first
    // await, closing queue admission in the same owner that snapshots jobs.
    signalSettlement = settleSignal(signal)
  })
}

function operatorHarnJobs(): string | undefined {
  return process.env[derivedHarnJobsEnv] === "1" ? undefined : process.env.HARN_TEST_JOBS
}

function automaticNestedHarnJobs(activeConcurrency: number): number {
  const cores = readCpuCapacity().cpus
  const capacity =
    process.env[derivedHarnJobsEnv] === "1"
      ? positiveIntegerEnv("HARN_TEST_JOBS", cores)
      : cores
  return Math.max(1, Math.floor(Math.max(1, capacity) / Math.max(1, activeConcurrency)))
}

function harnWorkerEnvironment(nestedHarnJobs: number, explicitHarnJobs: string | undefined): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = {
    HARN_TEST_JOBS: explicitHarnJobs ?? String(nestedHarnJobs),
    [derivedHarnJobsEnv]: explicitHarnJobs === undefined ? "1" : undefined,
  }
  for (const name of ["HARN_CHECK_JOBS"] as const) {
    const marker = `PARALLEL_CHECKS_${name}_DERIVED`
    const override = process.env[marker] === "1" ? undefined : process.env[name]
    env[name] = override ?? explicitHarnJobs ?? String(nestedHarnJobs)
    env[marker] = override === undefined ? "1" : undefined
  }
  return env
}

// The working directory may be a subdirectory, so the copy is also kept out of
// the checkout harnw names and the one this runner ships in.
function scratchCheckouts(): string[] {
  const own = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
  const named = process.env.BURIN_OWNED_SCRATCH_CHECKOUT
  return [own, process.cwd(), ...(named ? [named] : [])]
}

function scratchArgv(original: string[], scratch: {directory: string}, custodyRoot?: string, guardReport?: string | null): string[] {
  const argv = [...original]
  if (argv?.[1] === "run" && scratch) {
    const separator = argv.indexOf("--", 2)
    const options = argv.slice(2, separator < 0 ? undefined : separator)
    const policy = options.findIndex(value => value === "--environment-policy")
    const granted = options.includes("--environment-policy=granted") ||
      (policy >= 0 && options[policy + 1] === "granted") ||
      (policy < 0 && !options.some(value => value.startsWith("--environment-policy=")) && options.includes("--grant"))
    // The selected CLI rejects filesystem grants with an explicitly
    // unconfined run. Its existing authority already includes this allocation.
    const scratchArgs = options.includes("--no-sandbox") ? [] : ["--write-root", scratch.directory,
      ...(custodyRoot ? ["--write-root", custodyRoot] : []),
      ...(guardReport ? ["--write-root", `${guardReport}.admissions`] : []),
    ]
    if (granted) {
      scratchArgs.push(
        "--grant", "burin_scratch_root=env:BURIN_OWNED_SCRATCH_ROOT,expose=BURIN_OWNED_SCRATCH_ROOT,to=in_process",
        "--grant", "burin_scratch_device=env:BURIN_OWNED_SCRATCH_DEVICE,expose=BURIN_OWNED_SCRATCH_DEVICE,to=in_process",
        "--grant", "burin_scratch_inode=env:BURIN_OWNED_SCRATCH_INODE,expose=BURIN_OWNED_SCRATCH_INODE,to=in_process",
        "--grant", "burin_scratch_pid=env:BURIN_SCRATCH_OWNER_PID,expose=BURIN_SCRATCH_OWNER_PID,to=in_process",
      )
      if (custodyRoot) scratchArgs.push(
        "--grant", "burin_process_custody=env:BURIN_PROCESS_CUSTODY_CONTEXT,expose=BURIN_PROCESS_CUSTODY_CONTEXT,to=in_process",
      )
    }
    argv.splice(2, 0, ...scratchArgs)
  }
  return argv
}

async function startJob(
  job: Job,
  nestedHarnJobs: number,
  explicitHarnJobs: string | undefined,
): Promise<LiveJob> {
  const transport = job.transparent && job.stdin === undefined ? "inherited" : "finite"
  const selection = await resolveJobLauncher(transport === "finite" && job.transparent ? job.argv?.[0] : undefined, transport)
  if (cancellationAccepted) throw new Error("job admission stopped before payload launch")
  const stateDir = job.transparent ? undefined : jobStateDir(job.label)
  const scratch = job.transparent ? allocateHostScratch(scratchCheckouts()) : undefined
  const nativeMode = selection.kind === "native"
  const argv = job.argv && (scratch && !nativeMode ? scratchArgv(job.argv, scratch, selection.context?.directory, selection.context?.guard_report_path) : [...job.argv])
  const launcher = path.join(path.dirname(fileURLToPath(import.meta.url)), "lib", "owned-scratch-launch.sh")
  const ownedLaunch = argv && posix && scratch
  if (nativeMode) {
    const payload = ownedLaunch ? ["/bin/bash", launcher, ...argv] :
      argv ?? (posix ? ["/bin/sh", "-c", job.command] : [process.env.ComSpec ?? "cmd.exe", "/d", "/s", "/c", job.command])
    return startNativeJob(job, payload, {
      ...process.env,
      ...(job.transparent ? {} : {
        BURIN_VERIFY_REPORT: undefined,
        ...harnWorkerEnvironment(nestedHarnJobs, explicitHarnJobs),
      }),
      ...(scratch ? {
        BURIN_OWNED_SCRATCH_ROOT: scratch.directory,
        BURIN_OWNED_SCRATCH_DEVICE: String(scratch.device),
        BURIN_OWNED_SCRATCH_INODE: String(scratch.inode),
        BURIN_OWNED_PROCESS_GROUP: "1",
      } : {}),
      ...(stateDir === undefined ? {} : {HARN_STATE_DIR: stateDir, [derivedStateDirEnv]: "1"}),
    }, selection.context, scratch)
  }
  recordDiagnosticCustody(job.label, selection.context)
  const child = spawn(ownedLaunch ? "/bin/bash" : argv?.[0] ?? job.command,
    ownedLaunch ? [launcher, ...argv] : argv?.slice(1) ?? [], {
    cwd: process.cwd(),
    // An outer fan-out owns the CPU split between its children. Project that
    // share into Harn only when the operator did not supply an override, so a
    // nested `harn test --parallel` cannot independently size itself to the
    // whole host and multiply runnable workers by the number of siblings.
    env: {
      ...process.env,
      BURIN_PROCESS_CUSTODY_CONTEXT: selection.context ? JSON.stringify(selection.context) : undefined,
      BURIN_PROCESS_CUSTODY_REPORT: undefined,
      ...(job.transparent ? {} : {
        // A report belongs to this runner's census, never a nested subset.
        BURIN_VERIFY_REPORT: undefined,
        ...harnWorkerEnvironment(nestedHarnJobs, explicitHarnJobs),
      }),
      ...(scratch ? {
        BURIN_OWNED_SCRATCH_ROOT: scratch.directory,
        BURIN_OWNED_SCRATCH_DEVICE: String(scratch.device),
        BURIN_OWNED_SCRATCH_INODE: String(scratch.inode),
        BURIN_OWNED_PROCESS_GROUP: posix ? "1" : undefined,
      } : {}),
      ...(stateDir === undefined
        ? {}
        : {HARN_STATE_DIR: stateDir, [derivedStateDirEnv]: "1"}),
    },
    shell: argv === undefined,
    detached: posix,
    stdio: job.transparent ? [job.stdin === "" ? "ignore" : "inherit", "inherit", "inherit"] : ["ignore", "pipe", "pipe"],
  })
  // A detached POSIX child leads its own group; the launcher waits for this
  // record before exec, so no second Node process has to publish it.
  if (scratch) writeScratchOwner(scratch.directory, child.pid ?? 0, posix ? child.pid : undefined)

  let killTimer: NodeJS.Timeout | undefined
  let timeoutTimer: NodeJS.Timeout | undefined

  const signalGroup = (signal: NodeJS.Signals): void => {
    if (child.pid === undefined) {
      return
    }
    try {
      // Negative pid targets the whole process group on POSIX.
      process.kill(posix ? -child.pid : child.pid, signal)
    } catch {
      // Group already gone — nothing to signal.
    }
  }

  const beginTermination = (signal: "SIGINT" | "SIGTERM" | "SIGHUP" = "SIGTERM"): void => {
    if (!processGroupAlive(running.pid) || killTimer) {
      return
    }
    signalGroup(signal)
    killTimer = setTimeout(() => signalGroup("SIGKILL"), KILL_GRACE_MS)
    killTimer.unref()
  }

  const running: RunningJob = {
    ...job,
    pid: child.pid,
    outcome: "passed",
    exitCode: null,
    startedAtMs: Date.now(),
    elapsedMs: null,
    output: [],
    assertionOutput: [],
  }

  // Accumulated across the job's life, because a descendant is only reachable
  // while an intermediate parent still links it to the leader (bc#8568).
  const trackedDescendants = new Map<string, ProcessIdentity>()
  const sampler = createDescendantSampler(running.pid, trackedDescendants,
    () => child.exitCode === null && child.signalCode === null)
  const descendantCleanup: DescendantCleanupEntry[] = []
  const cleanupUnmeasured: string[] = []
  let descendantSampler: NodeJS.Timeout | undefined
  let finalSample: Promise<void> | undefined

  const terminate = (kind: TerminationKind, signal?: "SIGINT" | "SIGTERM" | "SIGHUP"): void => {
    if (!processGroupAlive(running.pid)) {
      return
    }
    // Cancellation changes a still-healthy job's verdict; lifecycle cleanup
    // does not. A leader that passed may still have descendants to reap, and
    // settling those descendants must not rewrite the measured outcome.
    if (kind === "cancellation" && running.outcome === "passed") {
      running.outcome = "terminated"
    }
    beginTermination(job.transparent ? signal : undefined)
  }

  // At start, then on an interval. The final sample happens in the close
  // handler below, before anything is cleaned up.
  sampler.tick()
  descendantSampler = setInterval(sampler.tick, DESCENDANT_SAMPLE_MS)
  descendantSampler.unref()

  pipeOutput(child.stdout, running, chunk => process.stdout.write(chunk))
  pipeOutput(child.stderr, running, chunk => process.stderr.write(chunk))

  if (job.timeoutMs !== undefined) {
    timeoutTimer = setTimeout(() => {
      running.outcome = "timed-out"
      beginTermination()
    }, job.timeoutMs)
    timeoutTimer.unref()
  }

  const done = new Promise<RunningJob>((resolve, reject) => {
    child.on("error", error => {
      reject(error)
    })
    child.on("close", (code, signal) => {
      if (signal) running.exitSignal = signal
      // This is the last moment a descendant can still be linked to this job,
      // so the final read is forked here, at once. It no longer blocks the
      // loop, so every reader of the tracked set waits for it instead:
      // escaped-descendant cleanup runs after `done`, which resolves only once
      // it is recorded, and the watchdog's survivor report awaits it directly.
      // That keeps the old "sampled before any cleanup" ordering without a
      // synchronous `ps`.
      finalSample = sampler.final()
      clearInterval(descendantSampler)
      clearTimeout(timeoutTimer)
      if (!processGroupAlive(running.pid)) {
        clearTimeout(killTimer)
      }
      running.elapsedMs = Date.now() - running.startedAtMs
      running.exitCode = code ?? 1
      if (running.outcome === "passed" && running.exitCode !== 0) {
        running.outcome = "failed"
      }
      void finalSample.then(() => resolve(running))
    })
  })

  const unmeasuredReads = (): string[] => {
    const reason = sampler.finalUnmeasured()
    return [...cleanupUnmeasured,
      ...(reason === undefined ? [] : [`${job.label}: final descendant sample: ${reason}`])]
  }
  const survivingPids = async (): Promise<{ pids: number[]; unmeasured: string[] }> => {
    // Bounded: every read has its own timeout, so the probe the watchdog
    // relies on cannot itself hang the runner.
    await finalSample
    const group = await processGroupMembers(running.pid)
    let descendants: number[] = []
    try {
      if (trackedDescendants.size > 0) {
        descendants = await observeProcesses({ action: "pending", processes: [...trackedDescendants.values()] })
      }
    } catch (error) {
      cleanupUnmeasured.push(`${job.label}: descendant survivors: ${String(error)}`)
    }
    return {
      pids: [...group.pids, ...descendants],
      unmeasured: [
        ...unmeasuredReads(),
        ...(group.unmeasured === undefined
          ? []
          : [`${job.label}: process group members: ${group.unmeasured}`]),
      ],
    }
  }

  /**
   * Reap the descendants that left this job's process group.
   *
   * The group kill above cannot reach them, so each tracked pid is signalled
   * on its own. Every pid gets a recorded outcome: a survivor must read as a
   * named pid, never as an absent line, because the whole failure mode here is
   * a process nobody can see.
   */
  const settleEscapedDescendants = async (): Promise<void> => {
    if (trackedDescendants.size === 0) {
      return
    }
    try {
      descendantCleanup.push(...await settleDescendants([...trackedDescendants.values()]))
    } catch (error) {
      cleanupUnmeasured.push(`${job.label}: descendant cleanup: ${String(error)}`)
    }
    const survivors = descendantCleanup.filter(entry => entry.outcome === "survived")
    // A transparent Harn command keeps stdout as its protocol stream; report
    // there only when cleanup actually acted or could not measure.
    if (!job.transparent || cleanupUnmeasured.length > 0 ||
      descendantCleanup.some(entry => entry.outcome !== "already-gone")) {
      ;(job.transparent ? process.stderr : process.stdout).write(
        `${JSON.stringify({
          schema: "burin.parallel-checks.descendant-cleanup.v1",
          job: job.label,
          leader_pid: running.pid ?? null,
          entries: descendantCleanup,
          pending: cleanupUnmeasured.length > 0 ? null : survivors.length,
          pending_pids: survivors.map(entry => entry.pid),
          unmeasured: cleanupUnmeasured,
        })}\n`,
      )
    }
    if (survivors.length > 0) {
      process.stderr.write(
        `descendants outlived cleanup for ${job.label}; surviving pids: ` +
          `${survivors.map(entry => entry.pid).join(", ")}\n`,
      )
    }
  }

  const awaitSettlement = async (): Promise<void> => {
    await Promise.allSettled([done])
    while (processGroupAlive(running.pid)) {
      await new Promise(resolve => setTimeout(resolve, 20))
    }
    clearTimeout(killTimer)
    await settleEscapedDescendants()
  }
  let scratchCleaned = false

  return {
    running,
    done,
    terminate,
    awaitSettlement,
    survivingPids,
    unmeasuredReads,
    observedDescendants: () => trackedDescendants.size,
    descendantCleanup: () => descendantCleanup,
    cleanupScratch: () => {
      if (scratchCleaned) return
      if (scratch && !posix) {
        process.stderr.write(`retaining owned scratch: Windows descendant settlement is unmeasured: ${scratch.directory}\n`)
        scratchCleaned = true
        return
      }
      if (scratch) cleanupHostScratch(scratch, true)
      scratchCleaned = true
    },
  }
}

function startNativeJob(
  job: Job, argv: string[], env: NodeJS.ProcessEnv,
  capability: Context,
  scratch?: ReturnType<typeof allocateHostScratch>,
): LiveJob {
  if (scratch) recordNativeScratch(scratch.directory)
  const nativeOwner = startOwnedProcess({argv, cwd: process.cwd(), env,
    runtime: job.transparent ? job.argv?.[0] : undefined, stdin: job.stdin ?? "", capability,
    requireLaunchRoot: !!scratch,
    onStarted: scratch ? (started, adapterPid) => writeScratchOwner(scratch.directory, adapterPid, started.process_group_id) : undefined,
    prepareArgv: scratch && job.argv ? directory => {
      const launcher = path.join(path.dirname(fileURLToPath(import.meta.url)), "lib", "owned-scratch-launch.sh")
      return ["/bin/bash", launcher, ...scratchArgv(job.argv!, scratch, directory, capability.guard_report_path)]
    } : undefined, label: job.label})
  if (scratch) recordNativeScratch(scratch.directory, nativeOwner.context)
  const child = nativeOwner.child
  const running: RunningJob = {
    ...job, pid: child.pid, outcome: "passed", exitCode: null,
    startedAtMs: Date.now(), elapsedMs: null, output: [], assertionOutput: [],
  }
  pipeOutput(child.stdout, running, chunk => process.stdout.write(chunk))
  pipeOutput(child.stderr, running, chunk => process.stderr.write(chunk))
  let timer: NodeJS.Timeout | undefined
  const terminate = (kind: TerminationKind): void => {
    if (kind === "cancellation" && running.outcome === "passed") running.outcome = "terminated"
    nativeOwner.stop()
  }
  if (job.timeoutMs !== undefined) {
    timer = setTimeout(() => {
      running.outcome = "timed-out"
      nativeOwner.stop()
    }, job.timeoutMs)
  }
  const done = new Promise<RunningJob>((resolve, reject) => {
    child.once("error", reject)
    child.once("close", (code, signal) => {
      clearTimeout(timer)
      running.elapsedMs = Date.now() - running.startedAtMs
      const terminal = nativeOwner.terminal()
      running.exitCode = terminal?.adapter_failed ? 1 : terminal?.exit_code ?? (code === 0 ? 1 : code) ?? 1
      if (signal) running.exitSignal = signal
      if (running.outcome === "passed" && running.exitCode !== 0) running.outcome = "failed"
      resolve(running)
    })
  })
  return {
    nativeOwner, running, done, terminate,
    awaitSettlement: async () => { await nativeOwner.settle() },
    survivingPids: async () => ({pids: [], unmeasured: nativeOwner.custody().reasons}),
    unmeasuredReads: () => nativeOwner.custody().reasons,
    observedDescendants: () => 0,
    descendantCleanup: () => [],
    cleanupScratch: () => {
      if (scratch && nativeOwner.custody().status === "complete") cleanupHostScratch(scratch, true)
    },
  }
}

// A check that passed while consuming most of its budget is a timeout waiting
// for a slower runner. Report it on the green run rather than leaving the
// margin unknown until it is exceeded.
function reportThinBudget(job: RunningJob): void {
  if (job.outcome !== "passed" || job.timeoutMs === undefined || job.elapsedMs === null) {
    return
  }
  const usedRatio = job.elapsedMs / job.timeoutMs
  if (usedRatio < BUDGET_WARN_RATIO) {
    return
  }
  const message =
    `check '${job.label}' passed in ${formatElapsedMs(job.elapsedMs)} but used ` +
    `${(usedRatio * 100).toFixed(0)}% of its ${job.timeoutMs / 1000}s budget — ` +
    `raise the budget before contention turns this into a timeout`
  process.stderr.write(inGitHubActions ? `::warning::${message}\n` : `${message}\n`)
}

function reportRerun(job: RunningJob): void {
  const message =
    `check '${job.label}' exceeded its ${job.timeoutMs! / 1000}s budget after ` +
    `${formatElapsedMs(job.elapsedMs)}; running it once more, and only that run's own result counts`
  process.stderr.write(inGitHubActions ? `::warning::${message}\n` : `${message}\n`)
}

// The step summary is where a reviewer sees that a green run needed a second attempt.
function recordReruns(results: RunningJob[]): void {
  const reruns = results.filter(job => job.timedOutFirstAttemptMs !== undefined)
  if (reruns.length === 0) return
  const rows = reruns.map(job =>
    `${job.label}=timed-out:${formatElapsedMs(job.timedOutFirstAttemptMs ?? null)}` +
    `->${job.outcome}:${formatElapsedMs(job.elapsedMs)}`)
  process.stdout.write(`check reruns: ${rows.join(" ")}\n`)
  const summary = process.env.GITHUB_STEP_SUMMARY
  if (!summary) return
  fs.appendFileSync(summary, [
    "### Checks rerun after a budget overrun",
    "",
    "| Check | Budget | First attempt | Rerun |",
    "| --- | --- | --- | --- |",
    ...reruns.map(job =>
      `| ${job.label} | ${job.timeoutMs! / 1000}s | timed out at ` +
      `${formatElapsedMs(job.timedOutFirstAttemptMs ?? null)} | ${job.outcome} in ${formatElapsedMs(job.elapsedMs)} |`),
    "",
  ].join("\n") + "\n")
}

function reportFailure(job: RunningJob): void {
  if (job.outcome === "timed-out") {
    // The wrapper only knows the check exceeded its outer budget before emitting a
    // completion summary; it cannot tell a genuine hang from a slow-but-progressing
    // pass (incremental per-test lines are not counted — only the final
    // "N passed, M total" summary is). Report the fact and point at the tail; do
    // not editorialize a "hang" the wrapper never verified.
    const seconds = job.timeoutMs !== undefined ? job.timeoutMs / 1000 : "?"
    const message =
      `check '${job.label}' exceeded its ${seconds}s budget and was killed before ` +
      `reporting completion — slow pass vs hang undetermined; see the tail below`
    process.stderr.write(inGitHubActions ? `::error::${message}\n` : `${message}\n`)
  } else if (job.outcome === "terminated") {
    // Killed because a sibling failed first under --fail-fast. The trigger
    // owns the diagnostic; just note this one was cut short.
    process.stderr.write(`check '${job.label}' terminated (a sibling failed first)\n`)
    return
  } else {
    const message =
      `check '${job.label}' failed after ${formatElapsedMs(job.elapsedMs)}` +
      ` (exit ${job.exitCode})`
    process.stderr.write(inGitHubActions ? `::error::${message}\n` : `${message}\n`)
  }
  const tail = job.output.slice(-FAIL_TAIL_LINES)
  process.stderr.write(`----- last ${tail.length} lines of '${job.label}' -----\n`)
  for (const line of tail) {
    process.stderr.write(`${line}\n`)
  }
  process.stderr.write(`----- end '${job.label}' -----\n`)
}

async function main(): Promise<void> {
  if (process.argv[2] === "--harn-command") {
    const finiteInput = process.argv[3] === "--stdin-none"
    const argv = process.argv.slice(finiteInput ? 4 : 3)
    if (!argv[0] || !path.isAbsolute(argv[0]) || !["run", "test", "coverage"].includes(argv[1] ?? "")) {
      throw new Error("--harn-command requires an absolute admitted executable and run, test or coverage argv")
    }
    const delegated = process.env.BURIN_HOST_EXECUTION_CONTEXT
    if (delegated !== undefined) {
      const scratch = readDelegatedScratch(delegated)
      // A confined repository-check child reuses the outer owner. It claims no
      // new host liveness authority and allocates/deletes/reaps nothing.
      const environment: NodeJS.ProcessEnv = { ...process.env,
        BURIN_OWNED_SCRATCH_ROOT: scratch.directory,
        BURIN_OWNED_SCRATCH_DEVICE: String(scratch.device),
        BURIN_OWNED_SCRATCH_INODE: String(scratch.inode),
        BURIN_SCRATCH_OWNER_PID: String(scratch.ownerPid),
      }
      delete environment.BURIN_HOST_EXECUTION_CONTEXT
      const delegatedArgv = scratchArgv(argv, scratch)
      if (process.platform === "win32") {
        // Native replacement is unavailable on Windows. Wait only for the
        // immediate child; the outer owner retains all cleanup authority.
        const child = spawn(delegatedArgv[0], delegatedArgv.slice(1), {
          cwd: process.cwd(), env: environment, stdio: "inherit",
        })
        for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) {
          process.on(signal, () => child.kill(signal))
        }
        process.exitCode = await new Promise<number>((resolve, reject) => {
          child.once("error", reject)
          child.once("close", (code, signal) => resolve(
            signal ? 128 + os.constants.signals[signal] : code ?? 1,
          ))
        })
        return
      }
      if (typeof process.execve !== "function") {
        throw new Error("delegated POSIX Harn execution requires native execve support")
      }
      process.execve(argv[0], delegatedArgv, environment)
      throw new Error("delegated Harn execve returned without executing")
    }
    beginCustodyReport(["Harn"])
    const job = await startJob({ label: "Harn", command: argv[0], argv, transparent: true,
      ...(finiteInput ? {stdin: ""} : {}),
    }, 1, operatorHarnJobs())
    liveJobs.add(job)
    const result = await job.done
    if (signalSettlement !== undefined) {
      await signalSettlement
      return
    }
    job.terminate("cleanup")
    if (!(await awaitJobsSettlement([job]))) {
      process.exitCode = 1
      return
    }
    liveJobs.delete(job)
    await finalizeCustodyReport()
    const signalNumber = result.exitSignal ? os.constants.signals[result.exitSignal] : undefined
    process.exitCode = signalNumber === undefined ? result.exitCode ?? 1 : 128 + signalNumber
    return
  }
  const { jobs: allJobs, failFast, summaryJson, maxConcurrency, budgetSite, budgetTier, shardIndex, shardTotal } = parseArgs(
    process.argv.slice(2),
  )
  const nonce = process.env.BURIN_VERIFY_INVOCATION
  let planned = allJobs.map(({label, command, ratchetSource}) => ({label, command, ratchetSource}))
  if (summaryJson && nonce) {
    writeCheckVerdicts(summaryJson, [], {nonce, complete: false, planned, children: []})
  }
  let shardWeights: Map<string, number> | undefined
  if (budgetSite !== undefined && budgetTier !== undefined) {
    const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
    const registry = readRegistry(repoRoot)
    const today = new Date()
    applyDerivedBudgets(allJobs, budgetSite, budgetTier, registry, today, line =>
      process.stderr.write(line),
    )
    if (shardIndex !== undefined) shardWeights = resolveChildShardWeights(registry, budgetSite, today)
  }
  const jobs = shardIndex === undefined || shardTotal === undefined
    ? allJobs
    : partitionJobs(allJobs, shardTotal, shardWeights)[shardIndex - 1]
  beginCustodyReport(jobs.map(job => job.label))
  if (shardIndex !== undefined) {
    const unmeasured = jobs.filter(job => !shardWeights?.has(job.label)).map(job => job.label)
    process.stdout.write(`check shard ${shardIndex}/${shardTotal}: selected ${jobs.length} of ${allJobs.length} jobs; ` +
      `unmeasured=${unmeasured.length}${unmeasured.length ? ` [${unmeasured.join(",")}]` : ""}\n`)
    planned = jobs.map(({label, command, ratchetSource}) => ({label, command, ratchetSource}))
    if (summaryJson && nonce) {
      writeCheckVerdicts(summaryJson, [], {nonce, complete: false, planned, children: []})
    }
  }
  const startedAt = Date.now()
  const capped = maxConcurrency < jobs.length
  const concurrencyNote = capped ? ` (max ${maxConcurrency} at a time)` : " in parallel"
  const workerCount = Math.max(1, Math.min(maxConcurrency, jobs.length))
  const explicitHarnJobs = operatorHarnJobs()
  const nestedHarnJobs = automaticNestedHarnJobs(workerCount)
  process.stdout.write(`CPU capacity: ${JSON.stringify(readCpuCapacity())}\n`)
  process.stdout.write(
    `running ${jobs.length} jobs${concurrencyNote}${failFast ? ", fail-fast" : ""}\n`,
  )
  process.stdout.write(
    `nested Harn worker budget: ${explicitHarnJobs ?? nestedHarnJobs}` +
      `${explicitHarnJobs === undefined ? " (automatic capacity share)" : " (operator override)"}\n`,
  )

  // Worker-pool scheduler. With the default unbounded concurrency every job
  // gets its own worker and is spawned eagerly before the first `await` yields,
  // which is byte-for-byte the old "start all, then Promise.all" behavior. A
  // finite cap runs `min(cap, jobs)` workers that each pull the next queued job
  // as their current one settles.
  const results: RunningJob[] = new Array(jobs.length)
  const live = liveJobs
  let nextIndex = 0
  let aborted = false

  const runWorker = async (): Promise<void> => {
    while (!aborted && !cancellationAccepted) {
      const index = nextIndex
      if (index >= jobs.length) {
        return
      }
      nextIndex += 1
      let firstTimeout: RunningJob | undefined
      for (let attempt = 1; ; attempt += 1) {
        const liveJob = await startJob(jobs[index], nestedHarnJobs, explicitHarnJobs)
        live.add(liveJob)
        const result = await liveJob.done
        if (firstTimeout !== undefined) result.timedOutFirstAttemptMs = firstTimeout.elapsedMs
        results[index] = result
        // One rerun for a budget overrun: a contended host makes a slow pass look like
        // a hang, and in the merge queue that ejects every group behind it. Only the
        // rerun's own pass counts; a second overrun or any other failure stands.
        const rerun = attempt === 1 && result.outcome === "timed-out" &&
          !cancellationAccepted && !aborted
        if (
          !rerun &&
          !cancellationAccepted &&
          failFast &&
          result.outcome !== "passed" &&
          !aborted
        ) {
          aborted = true
          if (!(await terminateAndSettle(live))) {
            process.exit(1)
          }
        } else if (!cancellationAccepted) {
          // Every leader outcome can leave descendants in its process group.
          // Keep the job live, begin lifecycle cleanup without changing its
          // verdict, and admit the next queued job only after the whole group is
          // absent. Timeout has already begun this TERM -> KILL lifecycle; this
          // call is idempotent for it and starts cleanup for failed/passed jobs.
          liveJob.terminate("cleanup")
          if (!(await awaitJobsSettlement([liveJob]))) {
            aborted = true
            live.delete(liveJob)
            await terminateAndSettle(live)
            process.exit(1)
          }
        }
        live.delete(liveJob)
        if (!rerun || aborted || cancellationAccepted) break
        firstTimeout = result
        reportRerun(result)
      }
    }
  }

  await Promise.all(Array.from({ length: workerCount }, () => runWorker()))

  // A cancelled job can close quickly enough for the worker pool to finish
  // while the signal handler is still between settlement and cleanup. Do not
  // let the ordinary failure path win that race and exit before cleanup.
  if (signalSettlement !== undefined) {
    await signalSettlement
    return
  }

  // Fail-fast can abort before later jobs are ever pulled from the queue; fill
  // their slots so the summary reports every job the caller listed.
  for (let index = 0; index < jobs.length; index += 1) {
    if (results[index] === undefined) {
      results[index] = notStarted(jobs[index])
    }
  }

  const elapsedMs = Date.now() - startedAt
  await finalizeCustodyReport()
  const failed = results.filter(job => job.outcome !== "passed")
  const terminatedSiblings = results
    .filter(job => job.outcome === "terminated")
    .map(job => job.label)
  const failureVerdicts: CheckVerdict[] = failed.map(job =>
    classifyParallelCheck({
      check: "parallel-checks",
      child: job.label,
      childCommand: job.command,
      outcome: job.outcome,
      exitCode: job.exitCode,
      output: job.output.join("\n"),
      budgetSeconds: job.timeoutMs === undefined ? undefined : job.timeoutMs / 1000,
      terminatedSiblings: job.outcome === "terminated" ? [] : terminatedSiblings,
    }),
  )

  if (summaryJson) {
    writeCheckVerdicts(summaryJson, failureVerdicts, nonce ? {
      nonce, complete: true, planned,
      children: results.map(job => ({
        label: job.label, command: job.command, outcome: job.outcome, exitCode: job.exitCode,
        elapsedMs: job.elapsedMs,
        outputTail: job.outcome === "passed" ? undefined : job.output.slice(-40).join("\n"),
        ratchetSource: job.ratchetSource,
        assertion: ratchetAssertionFromOutput(job.assertionOutput.join("\n"), nonce),
      })),
    } : undefined)
  }

  // Per-check pass notices exist for the CI annotation stream; locally the
  // "finished" summary plus the absence of a "failed jobs" block says as much.
  if (inGitHubActions) {
    for (const job of results) {
      if (job.outcome === "passed") {
        process.stdout.write(
          `::notice::check '${job.label}' passed in ${formatElapsedMs(job.elapsedMs)}\n`,
        )
      }
    }
  }

  process.stdout.write(`parallel checks finished in ${(elapsedMs / 1000).toFixed(1)}s\n`)
  process.stdout.write(
    `check timings: ${results
      .map(job => `${job.label}=${job.outcome}:${formatElapsedMs(job.elapsedMs)}`)
      .join(" ")}\n`,
  )
  for (const job of results) {
    reportThinBudget(job)
  }
  recordReruns(results)
  if (failed.length === 0) {
    return
  }

  process.stderr.write("\nfailed jobs:\n")
  for (const verdict of failureVerdicts) {
    process.stderr.write(`${verdict.oneLine}\n`)
  }
  for (const job of failed) {
    reportFailure(job)
  }
  // Every job group is settled. Let buffered pipe output drain before exit so
  // callers receive the complete timing summary and failure diagnostics.
  process.exitCode = 1
}

// Guarded so the parser and the budget resolver can be imported by their tests
// without launching a run. Getting this wrong would be silent: the CI step
// would import the module, execute nothing, and exit 0. The test suite runs
// this file as a subprocess to prove the guard still fires.
function isEntryPoint(): boolean {
  const invokedPath = process.argv[1]
  if (invokedPath === undefined) return false

  // Node resolves the module path before exposing import.meta.url. On macOS,
  // that can turn /tmp into /private/tmp, so lexical paths can name the same
  // entry point while comparing unequal.
  const canonicalPath = (target: string): string => {
    try {
      return fs.realpathSync(target)
    } catch {
      return path.resolve(target)
    }
  }
  return canonicalPath(invokedPath) === canonicalPath(fileURLToPath(import.meta.url))
}

if (isEntryPoint()) {
  const fail = (error: unknown): void => {
    process.exitCode = 1
    if (signalSettlement !== undefined) return
    cancellationAccepted = true
    signalSettlement = (async () => {
      try {
        process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`)
      } catch { /* A broken diagnostic stream cannot abandon live jobs. */ }
      try { recordControllerFailure() } catch { /* The in-memory owner remains live. */ }
      try { await terminateAndSettle(liveJobs) } finally { await finalizeCustodyReport() }
      process.exit(1)
    })()
  }
  process.on("uncaughtException", fail)
  process.on("unhandledRejection", fail)
  main().catch(fail)
}
