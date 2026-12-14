import fs from "node:fs"
import os from "node:os"
import path from "node:path"

export interface CpuCapacity {
  cpus: number
  nativeCpus: number | null
  quotaCpus: number | null
  quotaLevels: number
  source: "native" | "cgroup-v2" | "unmeasured"
  unmeasured: string[]
}

export interface CpuCapacitySource {
  platform: NodeJS.Platform
  parallelism(): number
  readText(file: string): string
}

const systemSource: CpuCapacitySource = {
  platform: process.platform,
  parallelism: () => typeof os.availableParallelism === "function"
    ? os.availableParallelism() : os.cpus().length,
  readText: file => fs.readFileSync(file, "utf8"),
}

/** libuv can report an outer cgroup quota instead of a stricter child quota. */
export function readCpuCapacity(input: CpuCapacitySource = systemSource): CpuCapacity {
  const result: CpuCapacity = {
    cpus: 1, nativeCpus: null, quotaCpus: null, quotaLevels: 0,
    source: "unmeasured", unmeasured: [],
  }
  const unknown = (reason: string): CpuCapacity => ({
    ...result, cpus: 1, source: "unmeasured", unmeasured: [reason],
  })
  let nativeCpus: number
  try {
    nativeCpus = input.parallelism()
    if (!Number.isSafeInteger(nativeCpus) || nativeCpus < 1) return unknown("native_cpu_estimate_invalid")
    result.nativeCpus = nativeCpus
    result.cpus = nativeCpus
  } catch { return unknown("native_cpu_estimate_unavailable") }
  if (input.platform !== "linux") return { ...result, source: "native" }

  const root = "/sys/fs/cgroup"
  let directory: string
  try {
    const rows = input.readText("/proc/self/cgroup").trim().split("\n")
      .filter(line => line.startsWith("0::"))
    if (rows.length !== 1) return unknown("unified_cgroup_unavailable")
    const member = rows[0].slice(3)
    if (!member.startsWith("/") || member.includes("\0") || member.split("/").includes("..")) {
      return unknown("cgroup_membership_invalid")
    }
    directory = path.posix.resolve(root, `.${member}`)
  } catch { return unknown("cgroup_membership_unavailable") }

  while (directory === root || directory.startsWith(`${root}/`)) {
    let raw: string | undefined
    try { raw = input.readText(`${directory}/cpu.max`).trim() }
    catch (error) {
      if ((error as NodeJS.ErrnoException | null)?.code !== "ENOENT") {
        return unknown("cgroup_cpu_quota_unreadable")
      }
    }
    if (raw !== undefined) {
      const fields = /^(max|[1-9][0-9]*)\s+([1-9][0-9]*)$/.exec(raw)
      if (!fields) return unknown("cgroup_cpu_quota_invalid")
      const period = Number(fields[2])
      if (!Number.isSafeInteger(period)) return unknown("cgroup_cpu_quota_invalid")
      if (fields[1] !== "max") {
        const quota = Number(fields[1])
        if (!Number.isSafeInteger(quota)) return unknown("cgroup_cpu_quota_invalid")
        const cpus = quota / period
        result.quotaCpus = result.quotaCpus === null ? cpus : Math.min(result.quotaCpus, cpus)
      }
      result.quotaLevels += 1
    }
    if (directory === root) break
    directory = path.posix.dirname(directory)
  }
  if (result.quotaLevels === 0) return unknown("cgroup_cpu_quota_unmeasured")
  return {
    ...result,
    cpus: Math.max(1, Math.floor(Math.min(nativeCpus, result.quotaCpus ?? Infinity))),
    source: "cgroup-v2",
  }
}
