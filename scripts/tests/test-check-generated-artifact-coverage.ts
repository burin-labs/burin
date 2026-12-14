#!/usr/bin/env node

// Behavioral coverage for the generated-artifact coverage ratchet.
//
// Each case builds a throwaway git repo (a controlled registry + a jobs stub +
// some generated files) and runs the REAL checker against it, so the assertions
// are about the shipped exit code CI keys on, not a re-implementation. The
// checker discovers artifacts with `git ls-files`, so every fixture is
// `git init`-ed and `git add`-ed (staged files are enough; no commit needed).

import { spawnSync } from "node:child_process"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import process from "node:process"

const CHECKER = path.resolve(
  path.dirname(new URL(import.meta.url).pathname),
  "..",
  "check-generated-artifact-coverage.ts",
)
const LIB_DIR = path.join(path.dirname(CHECKER), "lib")

type Group = {
  generator: string
  artifacts: string[]
  checkJobLabel: string | null
  unguardedReason?: string
}

type Fixture = {
  // Generator paths for FILE_BASED_GENERATORS in the fixture registry.
  generators: string[]
  groups: Group[]
  // lint:harn job labels the stub `jobs` array exposes.
  jobLabels: string[]
  // Repo-relative files to create (generated artifacts + generator scripts).
  files: string[]
}

let failures = 0

function registryModule(fixture: Fixture): string {
  return (
    `export const FILE_BASED_GENERATORS = ${JSON.stringify(fixture.generators, null, 2)}\n` +
    `export const GENERATED_ARTIFACTS = ${JSON.stringify(fixture.groups, null, 2)}\n`
  )
}

function jobsModule(labels: string[]): string {
  const jobs = labels.map((label) => ({ label, command: "true" }))
  return `export const jobs = ${JSON.stringify(jobs, null, 2)}\n`
}

function run(fixture: Fixture): { code: number; out: string } {
  const root = mkdtempSync(path.join(tmpdir(), "genart-cov-"))
  try {
    mkdirSync(path.join(root, "scripts", "lib"), { recursive: true })
    writeFileSync(
      path.join(root, "scripts", "check-generated-artifact-coverage.ts"),
      readFileSync(CHECKER, "utf8"),
    )
    writeFileSync(
      path.join(root, "scripts", "lib", "gate-evidence.ts"),
      readFileSync(path.join(LIB_DIR, "gate-evidence.ts"), "utf8"),
    )
    writeFileSync(path.join(root, "scripts", "lint-harn.ts"), jobsModule(fixture.jobLabels))
    writeFileSync(
      path.join(root, "scripts", "lib", "generated-artifacts.ts"),
      registryModule(fixture),
    )
    for (const rel of fixture.files) {
      const full = path.join(root, rel)
      mkdirSync(path.dirname(full), { recursive: true })
      writeFileSync(full, "// fixture artifact\n")
    }
    // Stage everything so `git ls-files` sees the tracked set (no commit needed,
    // so no user.name/email config is required).
    const git = (args: string[]): void => {
      const r = spawnSync("git", args, { cwd: root, encoding: "utf8" })
      if ((r.status ?? -1) !== 0) {
        throw new Error(`git ${args.join(" ")} failed: ${r.stderr}`)
      }
    }
    git(["init", "-q"])
    git(["add", "-A"])
    const result = spawnSync(
      process.execPath,
      [
        "--experimental-strip-types",
        "--no-warnings",
        path.join(root, "scripts", "check-generated-artifact-coverage.ts"),
      ],
      { encoding: "utf8" },
    )
    return { code: result.status ?? -1, out: `${result.stdout}${result.stderr}` }
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
}

function check(label: string, condition: boolean, detail = ""): void {
  if (condition) {
    process.stdout.write(`ok - ${label}\n`)
    return
  }
  failures += 1
  process.stderr.write(`not ok - ${label}${detail ? `\n    ${detail}` : ""}\n`)
}

// The happy path: one generator, its artifact, a wired check — passes.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/foo.generated.ts"], checkJobLabel: "foo-check" },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/foo.generated.ts"],
  })
  check("a claimed, generator-registered, wired artifact passes", code === 0, out)
}

// A generated file no group claims is the hole this ratchet exists to catch.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/foo.generated.ts"], checkJobLabel: "foo-check" },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/foo.generated.ts", "src/rogue.generated.ts"],
  })
  check("an unclaimed generated artifact fails the ratchet", code === 1, out)
  check("the failure names the escaped artifact", out.includes("src/rogue.generated.ts"), out)
}

// A checkJobLabel that is not a real lint:harn job is an unwired drift guard.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/foo.generated.ts"], checkJobLabel: "does-not-exist" },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/foo.generated.ts"],
  })
  check("a checkJobLabel absent from jobs fails", code === 1, out)
  check("the failure names the dangling label", out.includes("does-not-exist"), out)
}

// A null checkJobLabel is only allowed with a written reason.
{
  const withoutReason = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/foo.generated.ts"], checkJobLabel: null },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/foo.generated.ts"],
  })
  check("a null checkJobLabel with no reason fails", withoutReason.code === 1, withoutReason.out)

  const withReason = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      {
        generator: "scripts/generate-foo.ts",
        artifacts: ["src/foo.generated.ts"],
        checkJobLabel: null,
        unguardedReason: "metadata log; nothing to drift-check",
      },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/foo.generated.ts"],
  })
  check("a null checkJobLabel WITH a reason passes", withReason.code === 0, withReason.out)
}

// A registry entry pointing at a file that no longer exists is stale.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      {
        generator: "scripts/generate-foo.ts",
        artifacts: ["src/foo.generated.ts", "src/gone.generated.ts"],
        checkJobLabel: "foo-check",
      },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/foo.generated.ts"],
  })
  check("a stale artifact entry fails", code === 1, out)
  check("the failure names the missing entry", out.includes("src/gone.generated.ts"), out)
}

// A new generator script that the registry does not list must fail.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/foo.generated.ts"], checkJobLabel: "foo-check" },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/foo.generated.ts", "scripts/generate-bar.ts"],
  })
  check("an unregistered generator script fails", code === 1, out)
  check("the failure names the new generator", out.includes("scripts/generate-bar.ts"), out)
}

// JavaScript module generators owe the same independent escape census.
{
  const registered = {
    generators: ["scripts/generate-foo.mjs"],
    groups: [{generator: "scripts/generate-foo.mjs", artifacts: ["src/foo.generated.ts"], checkJobLabel: "foo-check"}],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.mjs", "src/foo.generated.ts"],
  }
  const positive = run(registered)
  check("a registered mjs generator passes", positive.code === 0, positive.out)
  const escaped = run({...registered, files: [...registered.files, "scripts/generate-bar.mjs"]})
  check("an unregistered mjs generator is discovered independently", escaped.code === 1 && escaped.out.includes("scripts/generate-bar.mjs"), escaped.out)
}

// Two groups claiming the same file is an ambiguous-ownership defect.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts", "scripts/generate-bar.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/foo.generated.ts"], checkJobLabel: "foo-check" },
      { generator: "scripts/generate-bar.ts", artifacts: ["src/foo.generated.ts"], checkJobLabel: "foo-check" },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "scripts/generate-bar.ts", "src/foo.generated.ts"],
  })
  check("an artifact claimed by two groups fails", code === 1, out)
}

// A directory-prefix entry claims every file beneath it, including new ones.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/generated/"], checkJobLabel: "foo-check" },
    ],
    jobLabels: ["foo-check"],
    files: ["scripts/generate-foo.ts", "src/generated/a.gen.ts", "src/generated/b.gen.ts"],
  })
  check("a directory-prefix group claims all files beneath it", code === 0, out)
}

// Rename the artifact naming conventions out from under the gate and it
// discovers nothing — an empty corpus is a broken gate, not a clean repo.
{
  const { code, out } = run({
    generators: ["scripts/generate-foo.ts"],
    groups: [
      { generator: "scripts/generate-foo.ts", artifacts: ["src/foo.output"], checkJobLabel: "foo-check" },
    ],
    jobLabels: ["foo-check"],
    // src/foo.output matches no artifact convention, so the artifact corpus is
    // empty even though a generator exists.
    files: ["scripts/generate-foo.ts", "src/foo.output"],
  })
  check("an empty artifact corpus fails as vacuous (exit 2)", code === 2, out)
  check("the vacuity failure names the corpus", out.includes("generated artifacts"), out)
}

if (failures > 0) {
  process.stderr.write(`\n${failures} check(s) failed\n`)
  process.exit(1)
}
process.stdout.write("\nall checks passed\n")
