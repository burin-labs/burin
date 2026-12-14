import { spawn, spawnSync } from "node:child_process"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

export type IsolatedTmpdirBackend = "provisioned-tmpfs" | "userns-tmpfs" | "sudo-mount-namespace-tmpfs"
export type IsolatedTmpdirMode = "saturated" | "unsaturated"

export interface IsolatedTmpdirSkipReason {
  code: "unsupported-platform" | "isolation-unavailable"
  message: string
  attempts: { backend: IsolatedTmpdirBackend; evidence: string }[]
}

export interface IsolatedTmpdirCommandResult {
  status: number
  stdout: string
  stderr: string
  signal?: NodeJS.Signals
}

export type IsolatedTmpdirResult =
  | {
      status: "ran"
      backend: IsolatedTmpdirBackend
      mode: IsolatedTmpdirMode
      availableBytes: number
      setupEvidence: string
      command: IsolatedTmpdirCommandResult
    }
  | {
      status: "skipped"
      reason: IsolatedTmpdirSkipReason
    }
  | {
      status: "infrastructure-failed"
      backend: IsolatedTmpdirBackend
      evidence: string
    }

export interface IsolatedTmpdirRequest {
  /** Owned scratch root. The mount point must be a descendant of this path. */
  scratchRoot: string
  mountPoint: string
  capacityMiB: number
  mode: IsolatedTmpdirMode
  command: string[]
  cwd: string
  env: NodeJS.ProcessEnv
  run: (command: string, args: string[], options: { cwd: string; env: NodeJS.ProcessEnv; input?: string }) => Promise<IsolatedTmpdirCommandResult>
}

interface HelperReceipt {
  schemaVersion: 1
  status: "ran" | "unavailable" | "infrastructure-failed"
  backend: IsolatedTmpdirBackend
  mode: IsolatedTmpdirMode
  availableBytes?: number
  setupEvidence?: string
  evidence?: string
  command?: IsolatedTmpdirCommandResult
}

interface BackendAttempt {
  backend: IsolatedTmpdirBackend
  launcher: string
  launcherArgs: string[]
  commandUid: number
  commandGid: number
  mountUid: number
  mountGid: number
}

const MODULE_PATH = fileURLToPath(import.meta.url)
const MAX_OUTPUT_BYTES = 64 * 1024 * 1024

function tail(text: string, lines = 12): string {
  return text.trimEnd().split("\n").slice(-lines).join("\n").trim()
}

export const SYNTHETIC_ENOSPC_CONTROL = "SYNTHETIC ENOSPC CONTROL"

function prefixSyntheticEnospc(text: string): string {
  if (text.length === 0) return text
  return text
    .split("\n")
    .map((line) => (line.length === 0 ? line : `[${SYNTHETIC_ENOSPC_CONTROL}] ${line}`))
    .join("\n")
}

function markSyntheticEnospcOutput(result: IsolatedTmpdirCommandResult): IsolatedTmpdirCommandResult {
  const banner = `${SYNTHETIC_ENOSPC_CONTROL}: private 32MiB tmpfs only; this is not host disk.`
  return {
    ...(result.signal ? { signal: result.signal } : {}),
    status: result.status,
    stdout: prefixSyntheticEnospc(result.stdout),
    stderr: `${banner}\n${prefixSyntheticEnospc(result.stderr)}\n${banner}`,
  }
}

function assertOwnedMountPoint(request: IsolatedTmpdirRequest): void {
  const scratch = fs.realpathSync(request.scratchRoot)
  const mountPoint = fs.realpathSync(request.mountPoint)
  const relative = path.relative(scratch, mountPoint)
  if (relative.length === 0 || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) {
    throw new Error(`isolated TMPDIR mount point must be inside its owned scratch root: ${mountPoint}`)
  }
  const stat = fs.statSync(mountPoint)
  if (!stat.isDirectory()) throw new Error(`isolated TMPDIR mount point is not a directory: ${mountPoint}`)
  if (fs.readdirSync(mountPoint).length !== 0) {
    throw new Error(`isolated TMPDIR mount point must start empty: ${mountPoint}`)
  }
  if (process.getuid !== undefined && stat.uid !== process.getuid()) {
    throw new Error(`isolated TMPDIR mount point is not owned by the current user: ${mountPoint}`)
  }
  if (!Number.isInteger(request.capacityMiB) || request.capacityMiB < 4 || request.capacityMiB > 256) {
    throw new Error(`isolated TMPDIR capacity must be an integer from 4 through 256 MiB`)
  }
  if (request.command.length === 0) throw new Error("isolated TMPDIR command cannot be empty")
}

type PreparedTmpfs = { availableBytes: number; setupEvidence: string } | { unavailable: string }

/**
 * Brings a freshly mounted, empty tmpfs to the requested state and measures it.
 * Shared by the namespace helper and the host-provisioned mount, so both
 * backends prove saturation with the same kernel ENOSPC evidence.
 */
function prepareTmpfs(mountPoint: string, mode: IsolatedTmpdirMode): PreparedTmpfs {
  if (mode === "saturated") {
    const fillPath = path.join(mountPoint, ".repin-rehearsal-fill")
    const filled = spawnSync("dd", ["if=/dev/zero", `of=${fillPath}`, "bs=1M", "status=none"], {
      encoding: "utf8",
    })
    if (filled.status === 0) return { unavailable: "tmpfs fill unexpectedly reached EOF without exhausting space" }
    try {
      fs.writeFileSync(path.join(mountPoint, ".repin-rehearsal-enospc-probe"), "x")
      return { unavailable: "tmpfs remained writable after saturation" }
    } catch (error) {
      const code = error instanceof Error && "code" in error ? String(error.code) : "unknown"
      if (code !== "ENOSPC") return { unavailable: `saturation write failed with ${code}, not ENOSPC` }
    }
  }
  const statfs = fs.statfsSync(mountPoint)
  const availableBytes = Number(statfs.bavail) * Number(statfs.bsize)
  if (mode === "saturated" && availableBytes !== 0) {
    return { unavailable: `saturated tmpfs still reports ${availableBytes} available byte(s)` }
  }
  if (mode === "unsaturated" && availableBytes === 0) {
    return { unavailable: "unsaturated tmpfs unexpectedly reports zero available bytes" }
  }
  const setupEvidence =
    mode === "saturated"
      ? `SYNTHETIC ENOSPC CONTROL: private TMPDIR saturated: ENOSPC (No space left on device), availableBytes=${availableBytes}`
      : `private TMPDIR left unsaturated, availableBytes=${availableBytes}`
  return { availableBytes, setupEvidence }
}

function commandExists(command: string): boolean {
  const result = spawnSync("sh", ["-c", 'command -v "$1" >/dev/null 2>&1', "sh", command], {
    stdio: "ignore",
  })
  return result.status === 0
}

function readReceipt(receiptPath: string): HelperReceipt | undefined {
  try {
    const text = fs.readFileSync(receiptPath, "utf8").trim()
    if (text.length === 0) return undefined
    return JSON.parse(text) as HelperReceipt
  } catch {
    return undefined
  }
}

async function runAttempt(
  request: IsolatedTmpdirRequest,
  attempt: BackendAttempt,
): Promise<IsolatedTmpdirResult | { status: "try-next"; evidence: string }> {
  const receiptPath = path.join(request.scratchRoot, `.isolated-tmpdir-${attempt.backend}.json`)
  fs.writeFileSync(receiptPath, "", { mode: 0o600 })
  const helperArgs = [
    ...attempt.launcherArgs,
    process.execPath,
    "--experimental-strip-types",
    "--no-warnings",
    MODULE_PATH,
    "--helper",
    attempt.backend,
    request.mode,
    request.mountPoint,
    String(request.capacityMiB),
    receiptPath,
    request.cwd,
    String(attempt.commandUid),
    String(attempt.commandGid),
    String(attempt.mountUid),
    String(attempt.mountGid),
    "--",
    ...request.command,
  ]
  const launched = await request.run(attempt.launcher, helperArgs, {
    cwd: request.cwd,
    // The intended command environment travels over the helper's anonymous
    // stdin pipe. In particular, no token value is serialized into argv, a
    // receipt, or a scratch file, and the sudo fallback does not depend on the
    // runner's `sudo -E` policy preserving it.
    env: process.env,
    input: JSON.stringify(request.env),
  })
  const receipt = readReceipt(receiptPath)
  fs.rmSync(receiptPath, { force: true })

  if (launched.signal) {
    return { status: "ran", backend: attempt.backend, mode: request.mode, availableBytes: -1,
      setupEvidence: "isolated TMPDIR launcher interrupted", command: launched }
  }

  if (receipt?.status === "ran" && receipt.command !== undefined) {
    return {
      status: "ran",
      backend: attempt.backend,
      mode: request.mode,
      availableBytes: receipt.availableBytes ?? -1,
      setupEvidence: receipt.setupEvidence ?? "isolated TMPDIR setup completed",
      command: receipt.command,
    }
  }
  if (receipt?.status === "infrastructure-failed") {
    return {
      status: "infrastructure-failed",
      backend: attempt.backend,
      evidence: receipt.evidence ?? "isolated TMPDIR helper failed after setup",
    }
  }

  const launcherEvidence = tail(`${launched.stdout ?? ""}\n${launched.stderr ?? ""}`)
  const evidence = receipt?.evidence ?? (launcherEvidence || `launcher exited ${launched.status ?? 1}`)
  return { status: "try-next", evidence }
}

/**
 * Where `scripts/fleet/provision-runner-tmpfs.sh` mounts one bounded tmpfs per
 * runner, named by the runner and openable only by that runner's jobs through
 * a group that only its service holds. Hosts that keep Ubuntu's AppArmor user-namespace
 * restriction and give the runner user no sudo have no other way
 * to offer this leg a bounded filesystem.
 */
const PROVISIONED_TMPFS_ROOT = "/srv/ci-tmpfs"
const MAX_PROVISIONED_BYTES = 256 * 1024 * 1024

function mountedFilesystemType(mountPoint: string): string | undefined {
  let mountinfo: string
  try {
    mountinfo = fs.readFileSync("/proc/self/mountinfo", "utf8")
  } catch {
    return undefined
  }
  let found: string | undefined
  for (const line of mountinfo.split("\n")) {
    const [fields, rest] = line.split(" - ")
    if (fields === undefined || rest === undefined) continue
    if (fields.split(" ")[4] === mountPoint) found = rest.split(" ")[0]
  }
  return found
}

/**
 * This runner's host-provisioned tmpfs: absent (try the namespace backends),
 * usable, or present but not the bounded, private mount it must be.
 */
function provisionedTmpfs(): { path: string } | { evidence: string } | undefined {
  const runner = process.env.RUNNER_NAME ?? ""
  if (!/^[A-Za-z0-9._-]+$/.test(runner)) return undefined
  const mountPoint = path.join(PROVISIONED_TMPFS_ROOT, runner)
  let stat: fs.Stats
  try {
    stat = fs.statSync(mountPoint)
  } catch {
    return undefined
  }
  if (mountedFilesystemType(mountPoint) !== "tmpfs") return { evidence: `${mountPoint} is not a mounted tmpfs` }
  // root:<this runner's own group> mode 0770: only processes of the runner's
  // service hold that group, so no other runner's job can open the mount.
  if (stat.uid !== 0) return { evidence: `${mountPoint} is not owned by root` }
  if (!(process.getgroups?.() ?? []).includes(stat.gid)) {
    return { evidence: `${mountPoint} belongs to group ${stat.gid}, which this runner's service does not hold` }
  }
  if ((stat.mode & 0o777) !== 0o770) return { evidence: `${mountPoint} is not mode 0770` }
  const statfs = fs.statfsSync(mountPoint)
  const totalBytes = Number(statfs.blocks) * Number(statfs.bsize)
  if (totalBytes <= 0 || totalBytes > MAX_PROVISIONED_BYTES) {
    return { evidence: `${mountPoint} holds ${totalBytes} bytes, outside 1 byte through 256 MiB` }
  }
  return { path: mountPoint }
}

const CLAIM_FILE = ".repin-rehearsal-claim"

/** Empties the mount, keeping only this run's claim. */
function emptyDirectory(directory: string): boolean {
  for (const entry of fs.readdirSync(directory)) {
    if (entry === CLAIM_FILE) continue
    fs.rmSync(path.join(directory, entry), { recursive: true, force: true })
  }
  return fs.readdirSync(directory).every((entry) => entry === CLAIM_FILE)
}

function processAlive(pid: number): boolean {
  try {
    process.kill(pid, 0)
    return true
  } catch (error) {
    return error instanceof Error && "code" in error && error.code === "EPERM"
  }
}

/**
 * Takes the mount for this process with an exclusive-create claim file, so two
 * rehearsals can never empty or fill one mount under each other. A claim left
 * by a process that no longer exists is stale and is replaced once.
 */
function claimMount(mountPoint: string): string | undefined {
  const claim = path.join(mountPoint, CLAIM_FILE)
  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      fs.writeFileSync(claim, String(process.pid), { flag: "wx", mode: 0o600 })
      return undefined
    } catch (error) {
      if (!(error instanceof Error && "code" in error && error.code === "EEXIST")) {
        return `could not claim ${mountPoint}: ${error instanceof Error ? error.message : String(error)}`
      }
    }
    const holder = Number(fs.readFileSync(claim, "utf8").trim())
    if (Number.isInteger(holder) && holder > 0 && processAlive(holder)) {
      return `${mountPoint} is claimed by running process ${holder}`
    }
    fs.rmSync(claim, { force: true })
  }
  return `could not claim ${mountPoint} after clearing a stale claim`
}

/**
 * Runs the command against the runner's provisioned tmpfs, which only this
 * runner's jobs can open. An exclusive claim held for the whole command keeps a
 * second rehearsal on the same runner off it, and emptying it before and after
 * gives the command a known, bounded TMPDIR without any namespace or privilege.
 */
async function runProvisioned(
  request: IsolatedTmpdirRequest,
  mountPoint: string,
): Promise<IsolatedTmpdirResult | { status: "try-next"; evidence: string }> {
  const refused = claimMount(mountPoint)
  if (refused !== undefined) return { status: "try-next", evidence: refused }
  try {
    return await runClaimed(request, mountPoint)
  } finally {
    fs.rmSync(path.join(mountPoint, CLAIM_FILE), { force: true })
  }
}

async function runClaimed(
  request: IsolatedTmpdirRequest,
  mountPoint: string,
): Promise<IsolatedTmpdirResult | { status: "try-next"; evidence: string }> {
  if (!emptyDirectory(mountPoint)) return { status: "try-next", evidence: `${mountPoint} could not be emptied` }
  const prepared = prepareTmpfs(mountPoint, request.mode)
  if ("unavailable" in prepared) {
    emptyDirectory(mountPoint)
    return { status: "try-next", evidence: prepared.unavailable }
  }
  const env: NodeJS.ProcessEnv = {}
  for (const [key, value] of Object.entries(request.env)) {
    env[key] = value === request.mountPoint ? mountPoint : value
  }
  if (request.mode === "saturated") env.BURIN_HARN_SYNTHETIC_ENOSPC = "1"
  const rawCommand = await request.run(request.command[0]!, request.command.slice(1), {
    cwd: request.cwd,
    env,
  })
  if (!emptyDirectory(mountPoint)) {
    return {
      status: "infrastructure-failed",
      backend: "provisioned-tmpfs",
      evidence: `command ran but ${mountPoint} could not be emptied afterwards`,
    }
  }
  return {
    status: "ran",
    backend: "provisioned-tmpfs",
    mode: request.mode,
    availableBytes: prepared.availableBytes,
    setupEvidence: `${prepared.setupEvidence} (host-provisioned ${mountPoint})`,
    command: request.mode === "saturated" ? markSyntheticEnospcOutput(rawCommand) : rawCommand,
  }
}

/**
 * Runs one command against a bounded, private tmpfs. A host-provisioned
 * per-runner tmpfs comes first when this runner has one. Otherwise the
 * preferred backend is an unprivileged user+mount namespace, and hosted Linux
 * runners that disable user namespaces can use passwordless `sudo -n` solely to
 * create a private mount namespace; that tmpfs is never mounted in the host
 * namespace and disappears with the helper even if explicit unmounting fails.
 */
export async function runInIsolatedTmpdir(request: IsolatedTmpdirRequest): Promise<IsolatedTmpdirResult> {
  // Guards the caller's own scratch TMPDIR, which every backend needs. The
  // provisioned mount is a different, root-owned path that `provisionedTmpfs`
  // validates on its own terms, so this guard never sees it.
  assertOwnedMountPoint(request)
  if (process.platform !== "linux") {
    return {
      status: "skipped",
      reason: {
        code: "unsupported-platform",
        message: `bounded private TMPDIR requires Linux mount namespaces; current platform is ${process.platform}`,
        attempts: [],
      },
    }
  }

  const missing = ["unshare", "mount", "umount", "dd"].filter((command) => !commandExists(command))
  if (missing.length > 0) {
    return {
      status: "skipped",
      reason: {
        code: "isolation-unavailable",
        message: `bounded private TMPDIR tools are unavailable: ${missing.join(", ")}`,
        attempts: [],
      },
    }
  }

  const uid = process.getuid?.() ?? 0
  const gid = process.getgid?.() ?? 0
  const attempts: BackendAttempt[] = [
    {
      backend: "userns-tmpfs",
      launcher: "unshare",
      launcherArgs: ["--user", "--map-root-user", "--mount", "--fork"],
      commandUid: 0,
      commandGid: 0,
      mountUid: 0,
      mountGid: 0,
    },
  ]
  if (commandExists("sudo")) {
    attempts.push({
      backend: "sudo-mount-namespace-tmpfs",
      launcher: "sudo",
      launcherArgs: ["-n", "unshare", "--mount", "--fork"],
      commandUid: uid,
      commandGid: gid,
      mountUid: uid,
      mountGid: gid,
    })
  }

  const failures: IsolatedTmpdirSkipReason["attempts"] = []
  const provisioned = provisionedTmpfs()
  if (provisioned !== undefined) {
    if ("path" in provisioned) {
      const result = await runProvisioned(request, provisioned.path)
      if (result.status !== "try-next") return result
      failures.push({ backend: "provisioned-tmpfs", evidence: result.evidence })
    } else {
      failures.push({ backend: "provisioned-tmpfs", evidence: provisioned.evidence })
    }
  }
  for (const attempt of attempts) {
    const result = await runAttempt(request, attempt)
    if (result.status !== "try-next") return result
    failures.push({ backend: attempt.backend, evidence: result.evidence })
  }
  return {
    status: "skipped",
    reason: {
      code: "isolation-unavailable",
      message:
        "no usable provisioned runner tmpfs, and neither unprivileged user namespaces nor noninteractive sudo could create a private tmpfs",
      attempts: failures,
    },
  }
}

function writeReceipt(pathname: string, receipt: HelperReceipt): void {
  fs.writeFileSync(pathname, `${JSON.stringify(receipt)}\n`, { mode: 0o600 })
}

async function helperMain(argv: string[]): Promise<void> {
  const separator = argv.indexOf("--")
  if (separator < 0) throw new Error("isolated TMPDIR helper is missing its command separator")
  const fixed = argv.slice(0, separator)
  const command = argv.slice(separator + 1)
  const [
    backendRaw,
    modeRaw,
    mountPoint,
    capacityRaw,
    receiptPath,
    cwd,
    commandUidRaw,
    commandGidRaw,
    mountUidRaw,
    mountGidRaw,
  ] = fixed
  const backend = backendRaw as IsolatedTmpdirBackend
  const mode = modeRaw as IsolatedTmpdirMode
  const capacityMiB = Number(capacityRaw)
  const commandUid = Number(commandUidRaw)
  const commandGid = Number(commandGidRaw)
  const mountUid = Number(mountUidRaw)
  const mountGid = Number(mountGidRaw)
  const commandEnv = {
    ...(JSON.parse(fs.readFileSync(0, "utf8")) as NodeJS.ProcessEnv),
    ...(mode === "saturated" ? { BURIN_HARN_SYNTHETIC_ENOSPC: "1" } : {}),
  }
  let mounted = false

  const unavailable = (evidence: string): never => {
    writeReceipt(receiptPath!, {
      schemaVersion: 1,
      status: "unavailable",
      backend,
      mode,
      evidence,
    })
    process.exit(125)
  }

  try {
    // Do not rely on util-linux's version-dependent mount-propagation default.
    // A private root makes it structurally impossible for the tmpfs mount to
    // propagate back into the host namespace.
    const privateRoot = spawnSync("mount", ["--make-rprivate", "/"], {
      encoding: "utf8",
    })
    if (privateRoot.status !== 0) {
      unavailable(`could not make the mount namespace private: ${tail(privateRoot.stderr ?? privateRoot.stdout ?? "")}`)
    }
    const mountedResult = spawnSync(
      "mount",
      [
        "-t",
        "tmpfs",
        "-o",
        // TMPDIR is allowed to host executable intermediates. Keeping `noexec`
        // here would test a second adversarial input, so the matched control
        // could not isolate saturation as the cause.
        `size=${capacityMiB}m,nr_inodes=4096,mode=0700,uid=${mountUid},gid=${mountGid},nodev,nosuid`,
        "repin-rehearsal-tmpfs",
        mountPoint!,
      ],
      { encoding: "utf8" },
    )
    if (mountedResult.status !== 0) {
      unavailable(`private tmpfs mount failed: ${tail(mountedResult.stderr ?? mountedResult.stdout ?? "")}`)
    }
    mounted = true

    const prepared = prepareTmpfs(mountPoint!, mode)
    if ("unavailable" in prepared) unavailable(prepared.unavailable)
    const { availableBytes, setupEvidence } = prepared as { availableBytes: number; setupEvidence: string }

    const rawCommand = await new Promise<IsolatedTmpdirCommandResult>((resolve, reject) => {
      const child = spawn(command[0]!, command.slice(1), {
        cwd, env: commandEnv, stdio: ["ignore", "pipe", "pipe"], uid: commandUid, gid: commandGid,
      })
      let stdout = ""
      let stderr = ""
      child.stdout.on("data", (chunk: Buffer) => {
        stdout = (stdout + chunk.toString()).slice(-MAX_OUTPUT_BYTES)
        process.stdout.write(chunk)
      })
      child.stderr.on("data", (chunk: Buffer) => {
        stderr = (stderr + chunk.toString()).slice(-MAX_OUTPUT_BYTES)
        process.stderr.write(chunk)
      })
      child.once("error", reject)
      child.once("close", (status, signal) => resolve({ status: status ?? 1, stdout, stderr,
        ...(signal ? { signal } : {}),
      }))
    })
    const commandResult = mode === "saturated" ? markSyntheticEnospcOutput(rawCommand) : rawCommand
    const unmounted = spawnSync("umount", [mountPoint!], { encoding: "utf8" })
    if (unmounted.status !== 0) {
      writeReceipt(receiptPath!, {
        schemaVersion: 1,
        status: "infrastructure-failed",
        backend,
        mode,
        evidence: `command ran but private TMPDIR cleanup failed: ${tail(unmounted.stderr ?? unmounted.stdout ?? "")}`,
      })
      process.exit(126)
    }
    mounted = false
    writeReceipt(receiptPath!, {
      schemaVersion: 1,
      status: "ran",
      backend,
      mode,
      availableBytes,
      setupEvidence,
      command: commandResult,
    })
    process.exit(0)
  } catch (error) {
    writeReceipt(receiptPath!, {
      schemaVersion: 1,
      status: mounted ? "infrastructure-failed" : "unavailable",
      backend,
      mode,
      evidence: error instanceof Error ? error.message : String(error),
    })
    process.exit(mounted ? 126 : 125)
  } finally {
    if (mounted) spawnSync("umount", [mountPoint!], { stdio: "ignore" })
  }
}

if (process.argv[2] === "--helper") await helperMain(process.argv.slice(3))
