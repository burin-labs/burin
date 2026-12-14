// Runs the real .github/actions/setup-pnpm/install.mjs against fixture pnpm
// packages served from loopback (bc#10717). A layout or shim regression in that
// action breaks every job that installs pnpm, so this drives the entry point the
// runner executes: valid and invalid pins, both declared executables, and both
// Node branches each shim chooses between.
import assert from "node:assert/strict"
import { execSync, spawn, spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { createServer } from "node:http"
import type { AddressInfo } from "node:net"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"

const action = resolve(process.argv[2] ?? ".github/actions/setup-pnpm/install.mjs")
const root = mkdtempSync(join(tmpdir(), "setup pnpm "))
const tarballs = new Map<string, Buffer>()

// A fixture pnpm package: `bin` maps each executable to a script that prints
// its name, the version, and its arguments, so a shim that execs the wrong
// entry or drops arguments is visible.
function pack(version: string, bin: Record<string, string>): string {
  const src = join(root, `src-${version}`)
  mkdirSync(join(src, "package", "bin"), { recursive: true })
  writeFileSync(join(src, "package", "package.json"), JSON.stringify({ name: "pnpm", version, bin }))
  for (const [name, entry] of Object.entries(bin)) {
    writeFileSync(join(src, "package", entry),
      `const args = process.argv.slice(2)\n` +
      `console.log(args[0] === "--version" ? ${JSON.stringify(version)} : ` +
      `[${JSON.stringify(name)}, ${JSON.stringify(version)}, JSON.stringify(args)].join(" "))\n`)
  }
  const tgz = join(root, `pnpm-${version}.tgz`)
  const tar = spawnSync("tar", ["-czf", tgz, "-C", src, "package"], { encoding: "utf8" })
  assert.equal(tar.status, 0, tar.stderr)
  const body = readFileSync(tgz)
  tarballs.set(version, body)
  return createHash("sha512").update(body).digest("hex")
}

const good = pack("11.0.1", { pnpm: "bin/pnpm.cjs", pnpx: "bin/pnpx.cjs" })
const noPnpx = pack("11.0.2", { pnpm: "bin/pnpm.cjs" })

const server = createServer((request, response) => {
  const version = /^\/pnpm\/-\/pnpm-(.+)\.tgz$/.exec(request.url ?? "")?.[1]
  const body = version ? tarballs.get(version) : undefined
  response.writeHead(body ? 200 : 404).end(body)
})
await new Promise<void>(done => server.listen(0, "127.0.0.1", done))
const registry = `http://127.0.0.1:${(server.address() as AddressInfo).port}`

type Outcome = { status: number | null, out: string, bin: string, githubPath: string, githubEnv: string }

async function install(name: string, packageManager: unknown, pathPrefix = ""): Promise<Outcome> {
  const workspace = join(root, name)
  mkdirSync(workspace, { recursive: true })
  writeFileSync(join(workspace, "package.json"), JSON.stringify({ packageManager }))
  const githubPath = join(workspace, "GITHUB_PATH")
  const githubEnv = join(workspace, "GITHUB_ENV")
  writeFileSync(githubPath, "")
  writeFileSync(githubEnv, "")
  const dest = join(workspace, "dest")
  // Asynchronous so this process keeps serving the fixture registry.
  const child = await new Promise<{ status: number | null, out: string }>(done => {
    const proc = spawn(process.execPath, [action], {
      env: {
        ...process.env,
        PATH: pathPrefix + (process.env.PATH ?? ""), GITHUB_WORKSPACE: workspace, RUNNER_TEMP: workspace,
        INPUT_DEST: dest, GITHUB_PATH: githubPath, GITHUB_ENV: githubEnv, SETUP_PNPM_REGISTRY: registry,
      },
    })
    let out = ""
    proc.stdout?.on("data", chunk => { out += chunk })
    proc.stderr?.on("data", chunk => { out += chunk })
    proc.on("close", status => done({ status, out }))
  })
  return {
    ...child, bin: join(dest, "bin"),
    githubPath: readFileSync(githubPath, "utf8"), githubEnv: readFileSync(githubEnv, "utf8"),
  }
}


// A `node` on PATH that either passes through to this Node (the new-enough
// branch) or reports Node 18 (the fallback branch). Each records that it ran.
function pathNode(kind: "current" | "old"): { dir: string, log: string } {
  const dir = join(root, `path-node-${kind}`)
  const log = join(dir, "calls")
  mkdirSync(dir, { recursive: true })
  const body = kind === "current"
    ? `#!/bin/sh\necho "$1" >> ${JSON.stringify(log)}\nexec ${JSON.stringify(process.execPath)} "$@"\n`
    : `#!/bin/sh\necho "$1" >> ${JSON.stringify(log)}\n` +
      `if [ "$1" = -e ]; then exec ${JSON.stringify(process.execPath)} -e "Object.defineProperty(process.versions, 'node', {value: '18.20.0'}); $2"; fi\n` +
      `echo "old PATH node must not run pnpm" >&2\nexit 97\n`
  writeFileSync(join(dir, "node"), body)
  chmodSync(join(dir, "node"), 0o755)
  return { dir, log }
}

function runShim(bin: string, name: string, node: { dir: string, log: string }, args: string[]): string {
  rmSync(node.log, { force: true })
  const run = spawnSync(join(bin, name), args, {
    encoding: "utf8", env: { PATH: `${node.dir}:/usr/bin:/bin` },
  })
  assert.equal(run.status, 0, `${name} shim failed: ${run.stderr}`)
  return run.stdout.trim()
}

function runWindowsShim(bin: string, name: string, args: string[], searchPath: string): string {
  // Fixed fixture arguments; the quoted launcher lives in a path with spaces.
  return execSync(`"${join(bin, `${name}.cmd`)}" ${args.map(arg => `"${arg}"`).join(" ")}`, {
    encoding: "utf8", env: { ...process.env, PATH: searchPath },
  }).trim()
}

let checked = 0
try {
  // A valid pin installs both shims, reports the pinned version, and exports
  // the shim directory to later steps.
  const systemBin = join(root, "read-only-system-bin")
  mkdirSync(systemBin)
  const sentinel = join(systemBin, "existing-tool")
  writeFileSync(sentinel, "system installation must remain unchanged\n")
  if (process.platform !== "win32") {
    chmodSync(systemBin, 0o555)
    const denied = spawnSync(process.execPath, ["-e", "require('node:fs').writeFileSync(process.argv[1], 'forbidden')", join(systemBin, "pnpm")], { encoding: "utf8" })
    assert.notEqual(denied.status, 0, "control must prove the system install prefix is actually unwritable")
    assert.match(denied.stderr, /EACCES|EPERM/)
  }
  let ok: Outcome
  try {
    ok = await install("valid", `pnpm@11.0.1+sha512.${good}`, systemBin + (process.platform === "win32" ? ";" : ":"))
    assert.equal(readFileSync(sentinel, "utf8"), "system installation must remain unchanged\n")
  } finally {
    chmodSync(systemBin, 0o755)
  }
  assert.equal(ok.status, 0, ok.out)
  assert.match(ok.out, /pnpm 11\.0\.1 from packageManager, sha512 verified/)
  assert.equal(ok.githubPath, `${ok.bin}\n`)
  assert.equal(ok.githubEnv, `PNPM_HOME=${ok.bin}\n`)

  if (process.platform === "win32") {
    assert.equal(runWindowsShim(ok.bin, "pnpm", ["install", "a b"], process.env.PATH ?? ""),
      'pnpm 11.0.1 ["install","a b"]')
    assert.equal(runWindowsShim(ok.bin, "pnpx", ["create"], process.env.PATH ?? ""),
      'pnpx 11.0.1 ["create"]')
    const noNode = join(root, "no-path-node")
    mkdirSync(noNode)
    assert.equal(runWindowsShim(ok.bin, "pnpm", ["--version"], noNode), "11.0.1",
      "a missing PATH Node must use the action's qualified Node")
    assert.equal(runWindowsShim(ok.bin, "pnpx", ["create"], noNode), 'pnpx 11.0.1 ["create"]')
    // A `shell: bash` step resolves a bare `pnpm` without PATHEXT, so the
    // release candidate's Git Bash install step needs the extensionless launcher.
    const gitBash = spawnSync("bash", ["--noprofile", "--norc", "-e", "-c", 'pnpm install "a b"'], {
      encoding: "utf8", env: { ...process.env, PATH: `${ok.bin};${process.env.PATH ?? ""}` },
    })
    assert.equal(gitBash.status, 0, `Git Bash could not run pnpm: ${gitBash.stderr}`)
    assert.equal(gitBash.stdout.trim(), 'pnpm 11.0.1 ["install","a b"]')
  } else {
    const current = pathNode("current")
    // A native child inherits PATH, not an absolute installer path. Drive the
    // exported search path with a bare project-verifier command.
    const missingTools = join(root, "missing-tools")
    mkdirSync(missingTools)
    const missing = spawnSync("pnpm", ["test"], {
      encoding: "utf8", env: { PATH: missingTools },
    })
    assert.equal((missing.error as NodeJS.ErrnoException | undefined)?.code, "ENOENT",
      "the controlled unprovisioned child must expose the original missing tool")
    const projectVerifier = spawnSync("pnpm", ["test"], {
      encoding: "utf8", env: { PATH: `${ok.githubPath.trim()}:${current.dir}:/usr/bin:/bin` },
    })
    assert.equal(projectVerifier.status, 0, projectVerifier.stderr)
    assert.equal(projectVerifier.stdout.trim(), 'pnpm 11.0.1 ["test"]')
    assert.equal(runShim(ok.bin, "pnpm", current, ["install", "a b"]), 'pnpm 11.0.1 ["install","a b"]')
    assert.deepEqual(readFileSync(current.log, "utf8").trim().split("\n"), ["-e", resolve(ok.bin, ".pnpm", "package", "bin/pnpm.cjs")],
      "a new-enough PATH node must both pass the version probe and run pnpm")
    assert.equal(runShim(ok.bin, "pnpx", current, ["create"]), 'pnpx 11.0.1 ["create"]')

    const old = pathNode("old")
    assert.equal(runShim(ok.bin, "pnpm", old, ["--version"]), "11.0.1")
    assert.deepEqual(readFileSync(old.log, "utf8").trim().split("\n"), ["-e"],
      "an old PATH node must fail the probe and leave pnpm to the action's node")
    assert.equal(runShim(ok.bin, "pnpx", old, ["create"]), 'pnpx 11.0.1 ["create"]')
  }
  checked += 1

  // Refusals: each names its cause and installs nothing on PATH.
  for (const [name, pin, message] of [
    ["unpinned", "pnpm@11.0.1", /packageManager must be pnpm@<x\.y\.z>\+sha512\.<hex>/],
    ["other-manager", `yarn@4.0.0+sha512.${good}`, /packageManager must be pnpm@/],
    ["missing", undefined, /packageManager must be pnpm@/],
    ["wrong-digest", `pnpm@11.0.1+sha512.${noPnpx}`, /has sha512 [0-9a-f]{128}, but packageManager pins/],
    ["no-pnpx", `pnpm@11.0.2+sha512.${noPnpx}`, /pnpm 11\.0\.2 declares no "pnpx" executable/],
  ] as const) {
    const refused = await install(name, pin)
    assert.equal(refused.status, 1, `${name} must be refused: ${refused.out}`)
    assert.match(refused.out, message, name)
    assert.equal(refused.githubPath, "", `${name} must not put pnpm on PATH`)
    checked += 1
  }
} finally {
  server.close()
  rmSync(root, { recursive: true, force: true })
}

assert.equal(checked, 6, "every case must be reached")
console.log(`test-setup-pnpm: ${checked} cases OK`)
