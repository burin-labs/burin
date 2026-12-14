import assert from "node:assert/strict"
import fs from "node:fs"
import os from "node:os"
import { parseArgs } from "../run-parallel-checks.ts"
import { readCpuCapacity, type CpuCapacitySource } from "../lib/cpu-capacity.ts"

function source(values: Record<string, string>, affinity = 62): CpuCapacitySource {
  return {
    platform: "linux",
    parallelism: () => affinity,
    readText: file => {
      if (values[file] !== undefined) return values[file]
      throw Object.assign(new Error("Missing CPU controller"), { code: "ENOENT" })
    },
  }
}

const membership = { "/proc/self/cgroup": "0::/parent/child\n" }
const limited = {
  ...membership,
  "/sys/fs/cgroup/parent/child/cpu.max": "200000 100000\n",
  "/sys/fs/cgroup/parent/cpu.max": "6200000 100000\n",
}
assert.deepEqual(readCpuCapacity(source(limited)), {
  cpus: 2, nativeCpus: 62, quotaCpus: 2, quotaLevels: 2,
  source: "cgroup-v2", unmeasured: [],
})
assert.equal(readCpuCapacity(source(limited, 1)).cpus, 1)
assert.equal(readCpuCapacity(source({ ...limited, "/sys/fs/cgroup/parent/cpu.max": "10000 20000" })).cpus, 1)
assert.equal(readCpuCapacity(source({ ...limited, "/sys/fs/cgroup/parent/child/cpu.max": "250000 100000" })).cpus, 2)
assert.equal(readCpuCapacity(source({ ...limited, "/sys/fs/cgroup/parent/child/cpu.max": "10000000 1000000" })).cpus, 10)
assert.equal(readCpuCapacity(source({ ...membership, "/sys/fs/cgroup/parent/child/cpu.max": "max 100000" })).cpus, 62)
assert.equal(readCpuCapacity(source({ "/proc/self/cgroup": "0::/\n" })).source, "unmeasured")
for (const values of [
  {}, membership,
  { "/proc/self/cgroup": "0::/../outside\n" },
  { "/proc/self/cgroup": "1:cpu:/parent\n" },
  { ...limited, "/sys/fs/cgroup/parent/cpu.max": "unreadable" },
  { ...limited, "/sys/fs/cgroup/parent/cpu.max": "200000 0" },
  { ...limited, "/sys/fs/cgroup/parent/cpu.max": "9007199254740992 100000" },
]) {
  const unknown = readCpuCapacity(source(values))
  assert.equal(unknown.cpus, 1)
  assert.equal(unknown.source, "unmeasured")
  assert.equal(unknown.unmeasured.length, 1)
}
assert.equal(readCpuCapacity(source(limited, 0)).source, "unmeasured")
const readable = source(limited)
const denied = readCpuCapacity({
  ...readable,
  readText: file => {
    if (file === "/sys/fs/cgroup/parent/child/cpu.max") {
      throw Object.assign(new Error("Permission denied"), { code: "EACCES" })
    }
    return readable.readText(file)
  },
})
assert.equal(denied.cpus, 1)
assert.deepEqual(denied.unmeasured, ["cgroup_cpu_quota_unreadable"])
const unreadable = readCpuCapacity({ ...source(limited), readText: () => { throw null } })
assert.equal(unreadable.source, "unmeasured")
assert.equal(unreadable.cpus, 1)
const native = readCpuCapacity({
  platform: "darwin", parallelism: () => 8,
  readText: () => { throw new Error("Non-Linux capacity must not inspect cgroups") },
})
assert.equal(native.cpus, 8)
assert.equal(native.source, "native")

if (process.platform === "linux") {
  const originalParallelism = os.availableParallelism
  const originalRead = fs.readFileSync
  const originalOverride = process.env.PARALLEL_CHECKS_MAX_CONCURRENCY
  const recorded = new Map([
    ["/proc/self/cgroup", "0::/user.slice/user-1000.slice/worker.service\n"],
    ["/sys/fs/cgroup/user.slice/user-1000.slice/worker.service/cpu.max", "200000 100000\n"],
    ["/sys/fs/cgroup/user.slice/user-1000.slice/cpu.max", "6200000 100000\n"],
    ["/sys/fs/cgroup/user.slice/cpu.max", "max 100000\n"],
  ])
  os.availableParallelism = () => 62
  fs.readFileSync = ((file: fs.PathOrFileDescriptor, ...args: unknown[]) => {
    const name = String(file)
    if (recorded.has(name)) return recorded.get(name)
    if (name.startsWith("/sys/fs/cgroup/")) {
      throw Object.assign(new Error("No controller at this level"), { code: "ENOENT" })
    }
    return Reflect.apply(originalRead, fs, [file, ...args])
  }) as typeof fs.readFileSync
  delete process.env.PARALLEL_CHECKS_MAX_CONCURRENCY
  try {
    assert.equal(
      parseArgs(["--job", "cpu-budget-control", "node --version"]).maxConcurrency,
      2,
      "the check runner must respect the child's two CPUs, not the parent's 62",
    )
  } finally {
    os.availableParallelism = originalParallelism
    fs.readFileSync = originalRead
    if (originalOverride === undefined) delete process.env.PARALLEL_CHECKS_MAX_CONCURRENCY
    else process.env.PARALLEL_CHECKS_MAX_CONCURRENCY = originalOverride
  }
} else {
  console.log("CPU capacity: Linux cgroup runner projection skipped on this platform")
}
