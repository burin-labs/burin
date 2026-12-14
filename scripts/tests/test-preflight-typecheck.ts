// Covers scripts/preflight-typecheck.ts (bc#5726).
//
// The preflight exists to FAIL when a tsconfig's declared type packages are not
// installed, so the case that matters is the red one. Its whole purpose is to
// replace tsc's TS2688 — which is emitted INSTEAD of checking any file, so every
// real type error in the project goes unreported — with a message that says
// nothing was checked. A preflight nobody has watched fail is not known to work.
//
// The negative case is asserted twice over: once that the preflight reds, and
// once that real tsc on the same fixture stays SILENT about a deliberately
// undefined identifier. The second assertion is the one that proves the
// preflight is load-bearing rather than decorative.

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

const repoRoot = path.resolve(import.meta.dirname, "..", "..")
const script = path.join(repoRoot, "scripts", "preflight-typecheck.ts")

type Fixture = { root: string; project: string }

// Build a throwaway project whose tsconfig declares `types`, optionally
// installing a stub `@types/<name>` so resolution succeeds. The preflight walks
// up from the tsconfig directory looking for `node_modules`, so the fixture is
// created under a fresh temp root rather than inside this repo — otherwise it
// would walk up and find the repo's own real `node_modules`.
function makeFixture(types: string[], installed: string[]): Fixture {
  const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), "preflight-tc-"))
  const project = path.join(root, "tsconfig.json")
  fs.writeFileSync(
    project,
    `${JSON.stringify({ compilerOptions: { noEmit: true, types }, include: ["**/*.ts"] }, null, 2)}\n`,
  )
  for (const name of installed) {
    const dir = path.join(root, "node_modules", "@types", name)
    fs.mkdirSync(dir, { recursive: true })
    fs.writeFileSync(path.join(dir, "index.d.ts"), "export {}\n")
    fs.writeFileSync(
      path.join(dir, "package.json"),
      `${JSON.stringify({ name: `@types/${name}`, version: "1.0.0", types: "index.d.ts" }, null, 2)}\n`,
    )
  }
  return { root, project }
}

function runPreflight(project: string): { status: number; output: string } {
  const result = spawnSync(
    process.execPath,
    ["--experimental-strip-types", "--no-warnings", script, "--project", project],
    { encoding: "utf8" },
  )
  return { status: result.status ?? -1, output: `${result.stdout}${result.stderr}` }
}

// Case 1 — the red one. A declared type package that is not installed must fail
// with a message naming the package and the remedy, not a type error.
{
  const { root, project } = makeFixture(["node"], [])
  const { status, output } = runPreflight(project)
  assert.notEqual(status, 0, "preflight must exit non-zero when a declared type package is absent")
  assert.match(output, /'node'/, "the message must name the unresolved package")
  assert.match(output, /NOTHING was type-checked/, "the message must say nothing was checked")
  assert.match(output, /setup:worktree/, "the message must name the remedy")
  assert.match(output, /not a code error/, "the message must disclaim a defect in the code")
  fs.rmSync(root, { recursive: true, force: true })
}

// Case 2 — the falsifier for case 1. On that same missing-types fixture, real
// tsc reports ONLY TS2688 and stays silent about a genuine undefined identifier.
// If this ever stops holding, the preflight has stopped being load-bearing and
// this suite should be revisited rather than deleted.
{
  const { root, project } = makeFixture(["node"], [])
  fs.writeFileSync(path.join(root, "probe.ts"), "export const boom = DELIBERATELY_UNDEFINED\n")
  const tsc = path.join(repoRoot, "node_modules", ".bin", "tsc")
  if (fs.existsSync(tsc)) {
    const result = spawnSync(tsc, ["--noEmit", "--project", project], { encoding: "utf8" })
    const output = `${result.stdout}${result.stderr}`
    assert.match(output, /TS2688/, "tsc is expected to report the missing type library")
    assert.doesNotMatch(
      output,
      /DELIBERATELY_UNDEFINED/,
      "tsc is expected to SUPPRESS the real error when types are missing — this is exactly "
        + "what the preflight exists to make visible (bc#5726)",
    )
  }
  fs.rmSync(root, { recursive: true, force: true })
}

// Case 3 — the green one. An installed type package resolves and the preflight
// gets out of the way.
{
  const { root, project } = makeFixture(["node"], ["node"])
  const { status, output } = runPreflight(project)
  assert.equal(status, 0, `preflight must pass when declared types resolve: ${output}`)
  assert.match(output, /OK/, "the passing message should state what it verified")
  fs.rmSync(root, { recursive: true, force: true })
}

// Case 4 — a tsconfig declaring no `types` at all is vacuously fine, and must
// not be turned into a red by an empty-array edge case.
{
  const { root, project } = makeFixture([], [])
  const { status } = runPreflight(project)
  assert.equal(status, 0, "a tsconfig with no declared types must pass")
  fs.rmSync(root, { recursive: true, force: true })
}

// Case 5 — the real repo tsconfig. This is the configuration the CI job actually
// runs, so it is the one whose green has to mean something.
{
  const { status, output } = runPreflight(path.join(repoRoot, "scripts", "tsconfig.json"))
  assert.equal(status, 0, `the repo's scripts/tsconfig.json must pass the preflight: ${output}`)
}

// Case 6 — a package shipping its own declarations (no `@types/` twin) satisfies
// a `types` entry. `burin-portal` and `editor-extension` both declare such
// entries, so treating only `@types/*` as resolvable would red them falsely.
{
  const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), "preflight-tc-self-"))
  const project = path.join(root, "tsconfig.json")
  fs.writeFileSync(
    project,
    `${JSON.stringify({ compilerOptions: { types: ["vite/client"] } }, null, 2)}\n`,
  )
  const dir = path.join(root, "node_modules", "vite")
  fs.mkdirSync(dir, { recursive: true })
  fs.writeFileSync(path.join(dir, "client.d.ts"), "export {}\n")
  const { status, output } = runPreflight(project)
  assert.equal(status, 0, `a self-typed package must satisfy a types entry: ${output}`)
  fs.rmSync(root, { recursive: true, force: true })
}

console.log("test-preflight-typecheck: OK — 6 cases")
