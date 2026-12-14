import assert from "node:assert/strict"
import {spawnSync} from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import {fileURLToPath} from "node:url"
import test from "node:test"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..")
const runner = path.join(root, "scripts/run-parallel-checks.ts")
const workerNames = ["HARN_TEST_JOBS", "HARN_CHECK_JOBS"]

function run(args: string[], env: NodeJS.ProcessEnv = {}) {
  const isolated = {...process.env}
  for (const name of workerNames) {
    delete isolated[name]
    delete isolated[`PARALLEL_CHECKS_${name}_DERIVED`]
  }
  return spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", runner, ...args], {
    cwd: root, encoding: "utf8", timeout: 15_000,
    env: {...isolated, BURIN_HARN_BINARY: path.join(os.tmpdir(), "absent-custody-runtime"), ...env},
  })
}

test("a failed cleanup read cancels every live sibling before the runner exits", {skip: process.platform === "win32"}, () => {
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "parallel-check-custody-"))
  const ready = path.join(scratch, "ready")
  const stopped = path.join(scratch, "stopped")
  const fixture = path.join(scratch, "child.cjs")
  const bin = path.join(scratch, "bin")
  fs.mkdirSync(bin)
  fs.writeFileSync(path.join(bin, "ps"), "#!/bin/sh\nprintf '%s\\n' malformed\n", {mode: 0o755})
  fs.writeFileSync(fixture, `
const fs = require("node:fs")
const path = require("node:path")
const directory = process.argv[2]
const waiting = process.argv[3] === "waiting"
const ready = path.join(directory, "ready")
const watcher = fs.watch(directory, () => {
  if (!waiting && fs.existsSync(ready)) watcher.close()
})
if (waiting) {
  process.on("SIGTERM", () => {
    fs.writeFileSync(path.join(directory, "stopped"), String(process.pid))
    watcher.close()
  })
  fs.writeFileSync(ready, String(process.pid))
} else if (fs.existsSync(ready)) watcher.close()
`)
  try {
    const command = (mode: string) => [process.execPath, fixture, scratch, mode].map(value => JSON.stringify(value)).join(" ")
    const result = run(["--max-concurrency", "2", "--job", "finished", command("finished"),
      "--job", "waiting", command("waiting")], {PATH: `${bin}:${process.env.PATH ?? ""}`})
    assert.ifError(result.error)
    assert.equal(result.status, 1, result.stderr)
    assert.match(result.stderr, /finished: final descendant sample: ps returned an empty or malformed process table/)
    assert.ok(fs.existsSync(ready), "the sibling never reached its live resource")
    const pid = Number(fs.readFileSync(ready, "utf8"))
    assert.equal(fs.readFileSync(stopped, "utf8"), String(pid), "the live sibling never received cancellation")
    const state = spawnSync("/bin/ps", ["-p", String(pid), "-o", "state="], {encoding: "utf8"})
    assert.ok(state.status === 1 || /^Z/.test(state.stdout.trim()), `sibling ${pid} survived: ${state.stdout}`)
  } finally {
    if (fs.existsSync(ready)) {
      try { process.kill(Number(fs.readFileSync(ready, "utf8")), "SIGKILL") } catch {}
    }
    fs.rmSync(scratch, {recursive: true, force: true})
  }
})

test("nested source checks receive the same divided CPU share as tests", () => {
  const probe = `${JSON.stringify(process.execPath)} -e ${JSON.stringify(`console.log(JSON.stringify(Object.fromEntries(${JSON.stringify(workerNames)}.map(name => [name, process.env[name]]))))`)}`
  const env = {HARN_TEST_JOBS: "6", HARN_CHECK_JOBS: "6",
    PARALLEL_CHECKS_HARN_TEST_JOBS_DERIVED: "1", PARALLEL_CHECKS_HARN_CHECK_JOBS_DERIVED: "1"}
  const result = run(["--max-concurrency", "2", "--job", "a", probe, "--job", "b", probe], env)
  assert.ifError(result.error)
  assert.equal(result.status, 0, result.stderr)
  for (const name of workerNames) assert.match(result.stdout, new RegExp(`"${name}":"3"`))
  const explicit = run(["--job", "override", probe], {HARN_TEST_JOBS: "7", HARN_CHECK_JOBS: "2"})
  assert.equal(explicit.status, 0, explicit.stderr)
  assert.match(explicit.stdout, /"HARN_CHECK_JOBS":"2"/)
  for (const name of workerNames.filter(name => name !== "HARN_CHECK_JOBS")) {
    assert.match(explicit.stdout, new RegExp(`"${name}":"7"`))
  }
})
