import { execFileSync, spawn, type ChildProcess } from "node:child_process"
import { createHash } from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { isDeepStrictEqual } from "node:util"

export type Custody = {
  status: "complete" | "unknown"
  pending: number | null
  reasons: string[]
  root_pid: number | null
}

export type Context = {
  directory: string
  request_sha256: string
  source_sha256: string
  runtime_sha256: string
  owner_identity: Record<string, unknown>
  transport: "finite" | "inherited"
  controller_path: string
  controller_sha256: string
  node_path: string
  guard_report_path: string | null
  admission_path: string | null
}

export type CustodyTerminal = {
  schema: "burin.process-terminal.v1"
  context: Context
  command_id: string
  handle_id: string
  process_group_id: number
  exit_code: number | null
  status: string
  cancelled: boolean
  adapter_failed: boolean
  custody: Custody
}

const ownerPath = fileURLToPath(new URL("./process-custody.harn", import.meta.url))
const bundledRuntime = fileURLToPath(new URL("../../Sources/BurinCore/Resources/bin/harn", import.meta.url))
const hash = (value: string | Buffer): string => createHash("sha256").update(value).digest("hex")
const pause = (): Promise<void> => new Promise(resolve => setTimeout(resolve, 100))
const unknown = (reason: string): Custody => ({ status: "unknown", pending: null, reasons: [reason], root_pid: null })
const fileHashes = new Map<string, {identity: string; sha256: string}>()
function fileHash(file: string): string {
  const stat = fs.statSync(file, {bigint: true})
  const identity = `${stat.dev}:${stat.ino}:${stat.size}:${stat.mtimeNs}:${stat.ctimeNs}`
  const old = fileHashes.get(file)
  if (old?.identity === identity) return old.sha256
  const sha256 = hash(fs.readFileSync(file))
  fileHashes.set(file, {identity, sha256})
  return sha256
}

type InvocationRow = {label: string; context: Context | null; transport: "native" | "diagnostic"}
type CapacityReport = {
  schema: "burin.parallel-custody-report.v1"
  planned: string[]
  invocations: InvocationRow[]
  sealed: boolean
  not_started: string[]
  controller_failed?: boolean
}
type ControllerPlan = {
  schema: "burin.controller-custody-plan.v1"
  guard_report_path: string
  planned: string[]
  controllers: {label: string; report_path: string}[]
  sealed: boolean
  not_started: string[]
}
let report: CapacityReport | undefined
let previousReport: string | undefined
const reportPath = process.env.BURIN_PROCESS_CUSTODY_REPORT
const guardReportPath = process.env.BURIN_PROCESS_CUSTODY_GUARD

function syncDirectory(directory: string): void {
  const fd = fs.openSync(directory, fs.constants.O_RDONLY | fs.constants.O_DIRECTORY | fs.constants.O_NOFOLLOW)
  try { fs.fsyncSync(fd) } finally { fs.closeSync(fd) }
}

/** Reflush exact existing bytes, never repair or replace a divergent receipt. */
export function flushExactReceipt(file: string, expectedSha256: string): void {
  const fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW)
  const directory = path.dirname(file)
  let parent: number | undefined
  const digest = (): string => {
    const result = createHash("sha256")
    const buffer = Buffer.alloc(65536)
    let offset = 0
    while (true) {
      const count = fs.readSync(fd, buffer, 0, buffer.length, offset)
      if (count === 0) return result.digest("hex")
      result.update(buffer.subarray(0, count))
      offset += count
    }
  }
  try {
    parent = fs.openSync(directory, fs.constants.O_RDONLY | fs.constants.O_DIRECTORY | fs.constants.O_NOFOLLOW)
    const before = fs.fstatSync(fd, {bigint: true})
    const parentBefore = fs.fstatSync(parent, {bigint: true})
    if (!before.isFile() || before.nlink !== 1n || digest() !== expectedSha256) throw new Error("immutable receipt differs")
    fs.fsyncSync(fd)
    fs.fsyncSync(parent)
    const after = fs.lstatSync(file, {bigint: true})
    const parentAfter = fs.lstatSync(directory, {bigint: true})
    if (after.dev !== before.dev || after.ino !== before.ino || after.nlink !== 1n ||
      after.size !== before.size || after.mtimeNs !== before.mtimeNs ||
      parentAfter.dev !== parentBefore.dev || parentAfter.ino !== parentBefore.ino ||
      digest() !== expectedSha256) throw new Error("immutable receipt changed during flush")
  } finally { fs.closeSync(fd); if (parent !== undefined) fs.closeSync(parent) }
}

export function initializeGuardCustody(file: string): void {
  const directory = `${file}.admissions`
  fs.mkdirSync(directory, {mode: 0o700})
  writeExclusive(path.join(directory, "guard.json"), {
    schema: "burin.guard-custody.v1", report_path: file,
    controller_sha256: fileHash(fileURLToPath(import.meta.url)),
  })
  syncDirectory(path.dirname(directory))
}

export function createGuardCustody(receipt: string): string {
  const directory = fs.mkdtempSync(`${path.resolve(receipt)}.custody-`)
  fs.chmodSync(directory, 0o700)
  const file = path.join(directory, "report.json")
  initializeGuardCustody(file)
  return file
}

function guardAdmission(file: string, required: boolean): {strict: boolean; reasons: string[]} {
  const directory = `${file}.admissions`
  if (!required && !fs.existsSync(directory)) return {strict: false, reasons: []}
  try {
    const guard = JSON.parse(fs.readFileSync(path.join(directory, "guard.json"), "utf8"))
    if (guard.schema !== "burin.guard-custody.v1" || guard.report_path !== file ||
      guard.controller_sha256 !== fileHash(fileURLToPath(import.meta.url))) throw new Error("guard binding differs")
    const entries = fs.readdirSync(directory).filter(name => name !== "guard.json")
    const reasons: string[] = []
    for (const name of entries) {
      const marker = JSON.parse(fs.readFileSync(path.join(directory, name), "utf8"))
      if (marker.schema !== "burin.native-admission.v1") throw new Error("native admission schema differs")
      if (marker.phase === "pending") {
        if (typeof marker.directory !== "string" || marker.controller_sha256 !== guard.controller_sha256)
          throw new Error("pending native admission differs")
        reasons.push(`${name}: native_launch_pending`)
        continue
      }
      if (marker.phase !== "bound" || !validContext(marker.context) ||
        marker.context.guard_report_path !== file || marker.context.admission_path !== path.join(directory, name) ||
        marker.context.controller_sha256 !== guard.controller_sha256)
        throw new Error("strict marker binding differs")
      const terminal = readTerminal(marker.context)
      if (!terminal || terminal.custody.status !== "complete") reasons.push(`strict:${name}: native_terminal_unmeasured`)
    }
    return {strict: entries.length > 0, reasons}
  } catch { return {strict: true, reasons: ["strict_admission_inventory_unmeasured"]} }
}

function publishExactReport(file: string, value: unknown, previous: string | undefined, replaced?: (text: string) => void): string {
  const current = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : undefined
  const text = JSON.stringify(value)
  if (current === text) {
    flushExactReceipt(file, hash(text))
    return text
  }
  if (current !== previous) throw new Error("process custody report was replaced outside its owner")
  const pending = `${file}.pending-${process.pid}`
  try {
    fs.writeFileSync(pending, text, {flag: "wx", mode: 0o600})
    const fd = fs.openSync(pending, "r")
    try { fs.fsyncSync(fd) } finally { fs.closeSync(fd) }
    fs.renameSync(pending, file)
    replaced?.(text)
    syncDirectory(path.dirname(file))
  } finally {
    try { fs.unlinkSync(pending) } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error }
  }
  return text
}

function publishReport(): void {
  if (reportPath && report) previousReport = publishExactReport(reportPath, report, previousReport, text => { previousReport = text })
}

function validControllerPlan(value: unknown, file: string): value is ControllerPlan {
  if (!value || typeof value !== "object") return false
  const row = value as ControllerPlan
  return row.schema === "burin.controller-custody-plan.v1" && row.guard_report_path === file &&
    Array.isArray(row.planned) && row.planned.length > 0 &&
    row.planned.every(name => typeof name === "string" && name.length > 0) &&
    new Set(row.planned).size === row.planned.length &&
    Array.isArray(row.controllers) && row.controllers.every(controller => controller &&
      row.planned.includes(controller.label) && controller.report_path ===
        path.join(`${file}.controllers`, `${row.planned.indexOf(controller.label)}.json`)) &&
    new Set(row.controllers.map(controller => controller.label)).size === row.controllers.length &&
    new Set(row.controllers.map(controller => controller.report_path)).size === row.controllers.length &&
    typeof row.sealed === "boolean" && Array.isArray(row.not_started) &&
    new Set(row.not_started).size === row.not_started.length &&
    row.not_started.every(name => row.planned.includes(name) && !row.controllers.some(controller => controller.label === name)) &&
    (!row.sealed ? row.not_started.length === 0 :
      row.planned.every(name => row.not_started.includes(name) || row.controllers.some(controller => controller.label === name)))
}

/** The host declares each controller before spawn; controllers never adopt another writer's report. */
export function beginControllerPlan(file: string, planned: string[]): string {
  const value: ControllerPlan = {schema: "burin.controller-custody-plan.v1", guard_report_path: file,
    planned, controllers: [], sealed: false, not_started: []}
  if (!path.isAbsolute(file) || !validControllerPlan(value, file)) throw new Error("invalid controller custody plan")
  fs.mkdirSync(`${file}.controllers`, {mode: 0o700})
  return hash(publishExactReport(file, value, undefined))
}

function updateControllerPlan(file: string, expectedSha256: string, change: (plan: ControllerPlan) => void): {sha256: string; plan: ControllerPlan} {
  const previous = fs.readFileSync(file, "utf8")
  const plan: unknown = JSON.parse(previous)
  if (hash(previous) !== expectedSha256 || !validControllerPlan(plan, file) || plan.sealed)
    throw new Error("controller custody plan changed outside its owner")
  change(plan)
  if (!validControllerPlan(plan, file)) throw new Error("invalid controller custody transition")
  return {sha256: hash(publishExactReport(file, plan, previous)), plan}
}

export function registerControllerReport(file: string, expectedSha256: string, label: string): {sha256: string; report_path: string} {
  const {sha256, plan} = updateControllerPlan(file, expectedSha256, plan => {
    if (!plan.planned.includes(label) || plan.controllers.some(controller => controller.label === label))
      throw new Error("controller custody registration is foreign or duplicate")
    plan.controllers.push({label, report_path: path.join(`${file}.controllers`, `${plan.planned.indexOf(label)}.json`)})
  })
  return {sha256, report_path: plan.controllers.find(controller => controller.label === label)!.report_path}
}

export function sealControllerPlan(file: string, expectedSha256: string): string {
  return updateControllerPlan(file, expectedSha256, plan => {
    plan.sealed = true
    plan.not_started = plan.planned.filter(name => !plan.controllers.some(controller => controller.label === name))
  }).sha256
}

/** Admission census is durable before any payload receives its private request. */
export function beginCustodyReport(planned: string[]): void {
  report = {schema: "burin.parallel-custody-report.v1", planned, invocations: [], sealed: false, not_started: []}
  publishReport()
}

export function recordDiagnosticCustody(label: string, context?: Context): void {
  report?.invocations.push({label, context: context ?? null, transport: "diagnostic"})
  publishReport()
}

export function recordControllerFailure(): void {
  if (report) report.controller_failed = true
  publishReport()
}

export async function finalizeCustodyReport(): Promise<void> {
  if (!report) return
  report.sealed = true
  report.not_started = report.planned.filter(name => !report!.invocations.some(row => row.label === name))
  while (true) {
    try { publishReport(); return } catch (error) {
      const strict = (guardReportPath && guardAdmission(guardReportPath, true).strict) ||
        report.invocations.some(row => row.context && fs.existsSync(path.join(row.context.directory, "measurement-required.json")))
      if (!strict) throw error
      // A diagnostic-write fault cannot release an admitted measurement owner.
      await pause()
    }
  }
}

type CapacityObservation = {state: "complete" | "required_unknown" | "routine_unknown"; pending: number | null; reasons: string[]}

export function readCapacityReport(file: string, expectedGuard = false): CapacityObservation {
  return readControllerCapacity(file, expectedGuard)
}

function readControllerCapacity(file: string, expectedGuard: boolean, controllerGuard?: string): CapacityObservation {
  const admission = guardAdmission(file, expectedGuard)
  if (!fs.existsSync(file)) return {state: admission.strict ? "required_unknown" : "routine_unknown", pending: null,
    reasons: [...admission.reasons, "invocation_census_missing"]}
  try {
    const value: unknown = JSON.parse(fs.readFileSync(file, "utf8"))
    if ((value as {schema?: string})?.schema === "burin.controller-custody-plan.v1") {
      const row = value
      if (controllerGuard || !validControllerPlan(row, file)) throw new Error("invalid controller custody plan")
      const reasons = [...admission.reasons]
      let strict = admission.strict
      if (!row.sealed) reasons.push("controller_census_unsealed")
      if (row.controllers.length === 0) reasons.push("controller_inventory_empty")
      for (const controller of row.controllers) {
        const result = readControllerCapacity(controller.report_path, false, file)
        strict ||= result.state === "required_unknown"
        reasons.push(...result.reasons.map(reason => `${controller.label}: ${reason}`))
      }
      return {state: reasons.length === 0 ? "complete" : strict ? "required_unknown" : "routine_unknown",
        pending: reasons.length === 0 ? 0 : null, reasons}
    }
    const row = value as CapacityReport
    if (row.schema !== "burin.parallel-custody-report.v1" || !Array.isArray(row.planned) ||
      !row.planned.every(name => typeof name === "string" && name.length > 0) ||
      !Array.isArray(row.invocations) || !Array.isArray(row.not_started) ||
      !row.not_started.every(name => typeof name === "string" && row.planned.includes(name)) ||
      typeof row.sealed !== "boolean") throw new Error("invalid census")
    const reasons: string[] = [...admission.reasons]
    let strict = admission.strict
    if (!row.sealed) reasons.push("invocation_census_unsealed")
    if (row.planned.length === 0) reasons.push("invocation_census_empty")
    if (row.invocations.length === 0) reasons.push("native_invocation_inventory_empty")
    for (const invocation of row.invocations) {
      if (!row.planned.includes(invocation.label)) throw new Error("foreign invocation")
      if (invocation.transport === "diagnostic" && invocation.context === null) {
        reasons.push(`${invocation.label}: capability_owner_unavailable`)
        continue
      }
      if (!validContext(invocation.context)) throw new Error("invalid binding")
      if (controllerGuard && invocation.context.guard_report_path !== controllerGuard) throw new Error("foreign controller guard")
      strict ||= fs.existsSync(path.join(invocation.context.directory, "measurement-required.json"))
      if (invocation.transport === "diagnostic") {
        const capability = readCapability(invocation.context)
        reasons.push(`${invocation.label}: diagnostic_transport`,
          ...(capability?.reasons ?? ["capability_unmeasured"]).map(reason => `${invocation.label}: ${reason}`))
        continue
      }
      if (invocation.transport !== "native") throw new Error("invalid transport")
      const terminal = readTerminal(invocation.context)
      if (!terminal) reasons.push(`${invocation.label}: native_terminal_unmeasured`)
      else if (terminal.custody.status !== "complete") reasons.push(
        `${invocation.label}: native_custody_unknown`, ...terminal.custody.reasons.map(reason => `${invocation.label}: ${reason}`),
      )
    }
    // An unstarted job has no native receipt. It is named separately by the
    // sealed launch census; never infer that from a missing terminal row.
    for (const name of row.planned) {
      if (!row.invocations.some(invocation => invocation.label === name) &&
        !(row.sealed && row.not_started.includes(name))) reasons.push(`${name}: launch_unreported`)
    }
    return {state: reasons.length === 0 ? "complete" : strict ? "required_unknown" : "routine_unknown", pending: reasons.length === 0 ? 0 : null, reasons}
  } catch { return {state: admission.strict || !expectedGuard ? "required_unknown" : "routine_unknown", pending: null,
    reasons: [...admission.reasons, "invocation_census_malformed"]} }
}

/** Never invoke a wrapper that could fetch or build a runtime during cleanup. */
export function custodyRuntime(selected?: string): string {
  const candidate = selected ?? process.env.BURIN_HARN_BINARY ?? process.env.HARN_BIN ?? bundledRuntime
  if (!path.isAbsolute(candidate)) throw new Error("process custody runtime must be an absolute executable")
  const runtime = fs.realpathSync(candidate)
  fs.accessSync(runtime, fs.constants.X_OK)
  if (!fs.statSync(runtime).isFile()) throw new Error("process custody runtime is not a file")
  return runtime
}

function writeExclusive(file: string, value: unknown): void {
  const pending = `${file}.pending-${process.pid}`
  const fd = fs.openSync(pending, "wx", 0o600)
  try {
    fs.writeFileSync(fd, JSON.stringify(value))
    fs.fsyncSync(fd)
    fs.linkSync(pending, file)
  } finally { fs.closeSync(fd); fs.unlinkSync(pending) }
  syncDirectory(path.dirname(file))
}

function contextMatches(value: unknown, expected: Context): boolean {
  if (value === null || typeof value !== "object") return false
  const row = value as Record<string, unknown>
  return Object.keys(expected).every(key => isDeepStrictEqual(row[key], expected[key as keyof Context]))
}

function validContext(value: unknown): value is Context {
  if (!value || typeof value !== "object") return false
  const row = value as Context
  return typeof row.directory === "string" && path.isAbsolute(row.directory) &&
    ["finite", "inherited"].includes(row.transport) &&
    [row.request_sha256, row.source_sha256, row.runtime_sha256].every(value => typeof value === "string" && /^[a-f0-9]{64}$/.test(value)) &&
    !!row.owner_identity && Number.isSafeInteger(row.owner_identity.pid) && Number(row.owner_identity.pid) > 0 &&
    Array.isArray(row.owner_identity.birth) && row.owner_identity.birth.length === 2 &&
    row.owner_identity.birth.every(value => Number.isSafeInteger(value))
    && typeof row.controller_path === "string" && path.isAbsolute(row.controller_path)
    && typeof row.node_path === "string" && path.isAbsolute(row.node_path)
    && /^[a-f0-9]{64}$/.test(row.controller_sha256)
    && (row.guard_report_path === null || (typeof row.guard_report_path === "string" && path.isAbsolute(row.guard_report_path)))
    && (row.admission_path === null || (typeof row.admission_path === "string" && path.isAbsolute(row.admission_path)))
}

/** Envelope validation only. Harn owns interpretation of native cleanup. */
export function readTerminal(context: Context): CustodyTerminal | undefined {
  try {
    if (!validContext(context) || context.source_sha256 !== fileHash(ownerPath) ||
      context.controller_sha256 !== fileHash(fileURLToPath(import.meta.url))) return undefined
    const row = JSON.parse(fs.readFileSync(path.join(context.directory, "terminal.json"), "utf8"))
    const started = JSON.parse(fs.readFileSync(path.join(context.directory, "started.json"), "utf8"))
    if (row.schema !== "burin.process-terminal.v1" || !contextMatches(row.context, context) ||
      !contextMatches(started, context) || row.command_id !== started.command_id ||
      row.handle_id !== started.handle_id || typeof row.command_id !== "string" || !row.command_id ||
      row.process_group_id !== started.process_group_id || !Number.isSafeInteger(row.process_group_id) || row.process_group_id < 1 ||
      typeof row.handle_id !== "string" || !row.handle_id || typeof row.status !== "string" ||
      row.status === "running" || typeof row.cancelled !== "boolean" || typeof row.adapter_failed !== "boolean" ||
      !(row.exit_code === null || Number.isInteger(row.exit_code)) ||
      !row.custody || !["complete", "unknown"].includes(row.custody.status) ||
      !Array.isArray(row.custody.reasons) || !row.custody.reasons.every((value: unknown) => typeof value === "string") ||
      !(row.custody.pending === null || Number.isSafeInteger(row.custody.pending)) ||
      !(row.custody.root_pid === null || Number.isSafeInteger(row.custody.root_pid))) return undefined
    if (row.custody.status === "complete" && (row.custody.pending !== 0 ||
      row.custody.reasons.length !== 0 || row.custody.root_pid === null || row.custody.root_pid < 1)) return undefined
    if (row.custody.status === "unknown" && (row.custody.pending !== null || row.custody.reasons.length === 0)) return undefined
    return row as CustodyTerminal
  } catch { return undefined }
}

export type OwnedProcess = {
  child: ChildProcess
  context: Context
  stop: () => void
  terminal: () => CustodyTerminal | undefined
  custody: () => Custody
  measurementRequired: () => boolean
  settle: () => Promise<Custody>
}

export type NativeStarted = {pid: number; process_group_id: number; command_id: string; handle_id: string}

type OwnedProcessOptions = {
  argv: string[]
  cwd: string
  env: NodeJS.ProcessEnv
  runtime?: string
  stdin?: string
  onStarted?: (started: NativeStarted, adapterPid: number) => void
  prepareArgv?: (directory: string) => string[]
  label?: string
  mode?: "probe" | "job"
  transport?: "finite" | "inherited"
  capability?: Context
  requireLaunchRoot?: boolean
  identityDeadlineMs?: number
}

type BirthPressure = {
  cgroup: string | null
  identity: string | null
  cpu_max: string | null
  cpu_stat: Record<string, number> | null
  unmeasured: string[]
}

/** Diagnostic only: these observations never admit a payload or release capacity. */
function birthPressure(): BirthPressure {
  const row: BirthPressure = {cgroup: null, identity: null, cpu_max: null, cpu_stat: null, unmeasured: []}
  if (process.platform !== "linux") return {...row, unmeasured: ["linux_cgroup_unavailable"]}
  try {
    const membership = fs.readFileSync("/proc/self/cgroup", "utf8").split("\n").find(line => line.startsWith("0::"))
    if (!membership) throw new Error("unmeasured cgroup membership")
    const directory = fs.realpathSync(path.join("/sys/fs/cgroup", membership.slice(3)))
    if (directory !== "/sys/fs/cgroup" && !directory.startsWith("/sys/fs/cgroup/")) throw new Error("unmeasured cgroup root")
    const stat = fs.statSync(directory, {bigint: true})
    row.cgroup = directory
    row.identity = `${stat.dev}:${stat.ino}`
    try {
      const limit = fs.readFileSync(path.join(directory, "cpu.max"), "utf8").trim()
      if (!/^(max|[1-9][0-9]*) [1-9][0-9]*$/.test(limit)) throw new Error("unmeasured CPU limit")
      row.cpu_max = limit
    } catch { row.unmeasured.push("cpu_max_unavailable") }
    try {
      const values = Object.fromEntries(fs.readFileSync(path.join(directory, "cpu.stat"), "utf8").trim().split("\n").map(line => {
        const fields = /^([a-z_.]+) ([0-9]+)$/.exec(line)
        if (!fields || !Number.isSafeInteger(Number(fields[2]))) throw new Error("unmeasured CPU statistic")
        return [fields[1], Number(fields[2])] as const
      }))
      const fields = ["usage_usec", "nr_periods", "nr_throttled", "throttled_usec"]
      if (fields.some(field => values[field] === undefined)) throw new Error("incomplete CPU statistics")
      row.cpu_stat = Object.fromEntries(fields.map(field => [field, values[field]]))
    } catch { row.unmeasured.push("cpu_stat_unavailable") }
  } catch { row.unmeasured.push("cgroup_identity_unavailable") }
  return row
}

function birthPython(): string | null {
  for (const directory of (process.env.PATH ?? "/usr/bin:/bin").split(path.delimiter)) {
    try {
      const candidate = path.resolve(directory, "python3")
      fs.accessSync(candidate, fs.constants.X_OK)
      if (fs.statSync(candidate).isFile()) return fs.realpathSync(candidate)
    } catch { /* Keep the OS PATH search order; do not print environment values. */ }
  }
  return null
}

/** One launch, one native guardian, one private request. No process sampling authority. */
export function startOwnedProcess(options: OwnedProcessOptions): OwnedProcess {
  const {argv, cwd, env, stdin = "", onStarted, prepareArgv, label = "command", mode = "job", transport = "finite"} = options
  const runtime = custodyRuntime(options.runtime)
  const directory = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "burin-process-custody-")))
  fs.chmodSync(directory, 0o700)
  const admissionPath = mode === "job" && guardReportPath ?
    path.join(`${guardReportPath}.admissions`, `${path.basename(directory)}.json`) : null
  const pendingAdmission = {
    schema: "burin.native-admission.v1", phase: "pending", directory,
    controller_sha256: fileHash(fileURLToPath(import.meta.url)),
    source_sha256: fileHash(ownerPath), runtime_sha256: fileHash(runtime), capability: options.capability,
  }
  // A positive-native launch enters the guard inventory before any child.
  if (admissionPath) writeExclusive(admissionPath, pendingAdmission)
  const requestPath = path.join(directory, "request.json")
  const child = spawn(runtime, ["run", "--no-sandbox", ownerPath, "--", requestPath], {
    cwd, env: { PATH: process.env.PATH, HOME: process.env.HOME, TMPDIR: process.env.TMPDIR },
    detached: process.platform !== "win32", stdio: ["ignore", "pipe", "pipe"],
  })
  let ownerIdentity: Record<string, unknown>
  const identityHelper = fileURLToPath(new URL("./parallel-check-processes.py", import.meta.url))
  // Catches a hung helper, not a slow one. Under the runners' 2-CPU limit with
  // 104 busy processes this read took up to 4.2 s and always succeeded, and
  // 1000 ms failed required checks that had nothing wrong with them (#13138).
  const identityDeadlineMs = options.identityDeadlineMs ?? 30_000
  const python = birthPython()
  const before = birthPressure()
  const identityStarted = process.hrtime.bigint()
  try {
    ownerIdentity = JSON.parse(execFileSync("python3", [identityHelper], {
      input: JSON.stringify({action: "identity", pid: child.pid}), encoding: "utf8", stdio: "pipe", timeout: identityDeadlineMs,
    }))
    if (ownerIdentity.pid !== child.pid || ownerIdentity.ppid !== process.pid) throw new Error("native adapter birth is unmeasured")
  } catch (error) {
    const elapsed = Number(process.hrtime.bigint() - identityStarted) / 1_000_000
    child.kill("SIGTERM")
    const observation = {schema: "burin.native-birth-observation.v1", python,
      deadline_ms: identityDeadlineMs, elapsed_ms: Math.round(elapsed * 1000) / 1000,
      before, after: birthPressure()}
    const code = error !== null && typeof error === "object" && "code" in error ? error.code : undefined
    const failure = new Error(`native guardian birth failed for ${JSON.stringify(label)}: phase=guardian_birth mode=${mode} ` +
      `helper=python3:${identityHelper} deadline_ms=${identityDeadlineMs} guardian_pid=${child.pid ?? "unmeasured"}: ` +
      `cause_code=${typeof code === "string" ? code : "unreported"} observation=${JSON.stringify(observation)}`, {cause: error})
    Object.assign(failure, {birthObservation: observation})
    if (code !== undefined) Object.assign(failure, {code})
    throw failure
  }
  const request = {
    schema: "burin.process-invocation.v1", directory,
    source_sha256: fileHash(ownerPath), runtime_sha256: fileHash(runtime), mode, transport,
    ...(options.capability ? {capability: options.capability} : {}),
    runtime_path: runtime, owner_identity: ownerIdentity, argv: prepareArgv?.(directory) ?? argv, cwd: fs.realpathSync(cwd),
    controller_path: fileURLToPath(import.meta.url), controller_sha256: fileHash(fileURLToPath(import.meta.url)),
    node_path: process.execPath, guard_report_path: guardReportPath ?? null,
    admission_path: admissionPath,
    requires_launch_root: options.requireLaunchRoot ?? false,
    env: Object.fromEntries(Object.entries({...env, BURIN_PROCESS_CUSTODY_REPORT: undefined, BURIN_SCRATCH_OWNER_PID: String(child.pid)})
      .filter((entry): entry is [string, string] => entry[1] !== undefined)), stdin,
  }
  const text = JSON.stringify(request)
  const context: Context = {
    directory, request_sha256: hash(text), source_sha256: request.source_sha256,
    runtime_sha256: request.runtime_sha256, owner_identity: ownerIdentity,
    transport,
    controller_path: request.controller_path, controller_sha256: request.controller_sha256,
    node_path: request.node_path, guard_report_path: request.guard_report_path,
    admission_path: admissionPath,
  }
  try {
    if (admissionPath) {
      const expected = JSON.stringify(pendingAdmission)
      if (fs.readFileSync(admissionPath, "utf8") !== expected) throw new Error("pending native admission changed")
      const bound = `${admissionPath}.bound`
      writeExclusive(bound, {schema: "burin.native-admission.v1", phase: "bound", context})
      if (fs.readFileSync(admissionPath, "utf8") !== expected) throw new Error("pending native admission changed")
      fs.renameSync(bound, admissionPath)
      syncDirectory(path.dirname(admissionPath))
    }
    if (mode === "job") {
      report?.invocations.push({label, context, transport: "native"})
      publishReport()
    }
  } catch (error) { child.kill("SIGTERM"); throw error }
  writeExclusive(requestPath, request)
  // Environment secrets travel only in the0600 request, not adapter argv/env.
  let closed = false
  let acknowledged = false
  const acknowledge = setInterval(() => {
    if (acknowledged) return
    try {
      const row = JSON.parse(fs.readFileSync(path.join(directory, "started.json"), "utf8"))
      if (!contextMatches(row, context) || !Number.isSafeInteger(row.pid) || row.pid < 1 ||
        !Number.isSafeInteger(row.process_group_id) || row.process_group_id < 1 ||
        typeof row.command_id !== "string" || !row.command_id ||
        typeof row.handle_id !== "string" || !row.handle_id) return
      onStarted?.(row, child.pid!)
      acknowledged = true
      clearInterval(acknowledge)
    } catch { /* An absent/partial acknowledgement grants no exec authority. */ }
  }, 10)
  child.once("close", () => {
    clearInterval(acknowledge)
    closed = true
    // Failure before consumption must not leave an environment handoff behind.
    try { fs.unlinkSync(requestPath) } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") process.stderr.write("could not remove private process request\n")
    }
  })
  let strictSeen = false
  const measurementRequired = (): boolean => {
    try {
      strictSeen ||= contextMatches(JSON.parse(fs.readFileSync(path.join(directory, "measurement-required.json"), "utf8")), context)
    } catch { strictSeen ||= fs.existsSync(path.join(directory, "measurement-required.json")) }
    strictSeen ||= !!context.admission_path && fs.existsSync(context.admission_path)
    return strictSeen
  }
  const terminal = (): CustodyTerminal | undefined => readTerminal(context)
  return {
    child, context, terminal, measurementRequired,
    custody: () => terminal()?.custody ?? unknown("native_terminal_unmeasured"),
    stop: () => {
      const stop = path.join(directory, "stop")
      try { writeExclusive(stop, context) } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error
      }
    },
    settle: async () => {
      while (true) {
        const result = terminal()
        if (closed && result && (result.custody.status === "complete" || !measurementRequired())) return result.custody
        if (closed && !measurementRequired()) return unknown("native_terminal_unmeasured")
        // Strict measurement never becomes free because a receipt is absent.
        // Keep the live owner and allow a late complete receipt to reconcile.
        await pause()
      }
    },
  }
}

export type ResolvedLauncher = {kind: "native"; context: Context; custody: Custody} |
  {kind: "diagnostic"; context?: Context; custody: Custody}
const capabilities = new Map<string, Promise<ResolvedLauncher>>()

function readCapability(context: Context): Custody | undefined {
  try {
    if (!validContext(context) || context.source_sha256 !== fileHash(ownerPath) ||
      context.controller_sha256 !== fileHash(fileURLToPath(import.meta.url))) return undefined
    const row = JSON.parse(fs.readFileSync(path.join(context.directory, "capability.json"), "utf8"))
    if (!contextMatches(row.context, context) || !row.custody ||
      !["complete", "unknown"].includes(row.custody.status) || !Array.isArray(row.custody.reasons) ||
      !row.custody.reasons.every((reason: unknown) => typeof reason === "string")) return undefined
    if (row.custody.status === "complete" && (row.custody.pending !== 0 || row.custody.reasons.length !== 0 ||
      !Number.isSafeInteger(row.custody.root_pid) || row.custody.root_pid < 1)) return undefined
    if (row.custody.status === "unknown" && (row.custody.pending !== null || row.custody.reasons.length === 0)) return undefined
    return row.custody
  } catch { return undefined }
}

/** Reuse only within this invocation and the same immutable source/runtime/profile. */
export function resolveJobLauncher(selectedRuntime: string | undefined, transport: "finite" | "inherited"): Promise<ResolvedLauncher> {
  let runtime: string
  try { runtime = custodyRuntime(selectedRuntime) } catch {
    return Promise.resolve({kind: "diagnostic", custody: unknown("native_runtime_unavailable")})
  }
  const key = `${fileHash(runtime)}:${fileHash(ownerPath)}:${fileHash(fileURLToPath(import.meta.url))}:${transport}`
  let existing = capabilities.get(key)
  if (!existing) {
    existing = (async () => {
      const probe = startOwnedProcess({argv: [], cwd: process.cwd(), env: {}, runtime, mode: "probe", transport})
      probe.child.stdout?.resume()
      probe.child.stderr?.resume()
      const code = await new Promise<number | null>((resolve, reject) => {
        probe.child.once("error", reject)
        probe.child.once("close", resolve)
      })
      const custody = code === 0 ? readCapability(probe.context) ?? unknown("native_capability_unmeasured") : unknown("native_capability_probe_failed")
      return custody.status === "complete" ?
        {kind: "native" as const, context: probe.context, custody} :
        {kind: "diagnostic" as const, context: probe.context, custody}
    })().catch(() => ({kind: "diagnostic" as const, custody: unknown("native_capability_owner_unavailable")}))
    capabilities.set(key, existing)
  }
  return existing
}

if (process.argv[2] === "--guard-report" && process.argv[3] &&
  fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) {
  const result = readCapacityReport(process.argv[3], true)
  process.stdout.write(`${result.state}\t${JSON.stringify(result)}\n`)
}
if (process.argv[2] === "--init-guard" && process.argv[3] &&
  fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) initializeGuardCustody(process.argv[3])
if (process.argv[2] === "--create-guard" && process.argv[3] &&
  fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) process.stdout.write(`${createGuardCustody(process.argv[3])}\n`)
if (process.argv[2] === "--flush-receipt" && process.argv[3] && process.argv[4] &&
  fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) flushExactReceipt(process.argv[3], process.argv[4])
if (process.argv[2] === "--begin-controller-plan" && process.argv[3] &&
  fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url)))
  process.stdout.write(`${beginControllerPlan(process.argv[3], process.argv.slice(4))}\n`)
if (process.argv[2] === "--register-controller-report" && process.argv[3] && process.argv[4] && process.argv[5] &&
  fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) {
  const result = registerControllerReport(process.argv[3], process.argv[4], process.argv[5])
  process.stdout.write(`${result.sha256}\t${result.report_path}\n`)
}
if (process.argv[2] === "--seal-controller-plan" && process.argv[3] && process.argv[4] &&
  fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url)))
  process.stdout.write(`${sealControllerPlan(process.argv[3], process.argv[4])}\n`)
