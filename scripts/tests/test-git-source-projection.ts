#!/usr/bin/env node

import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import { mkdirSync, mkdtempSync, rmSync, unlinkSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"

import { pipelineSourceFingerprint } from "../lib/git-source-projection.ts"

const root = mkdtempSync(path.join(tmpdir(), "burin-pipeline-source-"))
const pipelineRoot = path.join(root, "Sources/BurinCore/Resources/pipelines")

function write(relative: string, body: string): void {
  const absolute = path.join(root, relative)
  mkdirSync(path.dirname(absolute), { recursive: true })
  writeFileSync(absolute, body)
}

function git(...args: string[]): void {
  execFileSync("git", args, { cwd: root, stdio: "pipe" })
}

function gitStdout(args: string[], input?: string): string {
  return execFileSync("git", args, {
    cwd: root,
    encoding: "utf8",
    input,
  }).trim()
}

function fingerprint(): string {
  return pipelineSourceFingerprint(root)
}

try {
  git("init", "-q")
  git("config", "core.symlinks", "false")
  write(".gitignore", "*.harnbc\n*.harnmod\n.precompile-stamp\n.harn/\n.burin/\n")
  write(".harn-version", "v0.10.110\n")
  write(".harn-revision", "a".repeat(40) + "\n")
  write("Sources/BurinCore/Resources/harn-static-check-capabilities.json", "{}\n")
  write("Sources/BurinCore/Resources/pipelines/AGENTS.md", "source guidance\n")
  write("Sources/BurinCore/Resources/pipelines/auto.harn", "fn main() {}\n")
  write("Sources/BurinCore/Resources/pipelines/prompt.harn.prompt", "Prompt\n")
  // Materialize the tracked symlink as a plain link-text file, matching a
  // Windows checkout with core.symlinks=false. The index still owns its true
  // 120000 mode, so the projection must match native-symlink platforms.
  write("Sources/BurinCore/Resources/pipelines/CLAUDE.md", "AGENTS.md")
  git("add", ".")
  const linkOid = gitStdout(["hash-object", "-w", "--stdin"], "AGENTS.md")
  git(
    "update-index",
    "--add",
    "--cacheinfo",
    `120000,${linkOid},Sources/BurinCore/Resources/pipelines/CLAUDE.md`,
  )

  const baseline = fingerprint()
  assert.match(baseline, /^[0-9a-f]{64}$/)

  // The same regular-file bytes mean a materialized symlink only when Git is
  // configured that way. On a native-symlink checkout they represent a dirty
  // kind change and must not alias the clean source identity.
  git("config", "core.symlinks", "true")
  assert.notEqual(
    fingerprint(),
    baseline,
    "a dirty symlink-to-regular-file replacement must change identity",
  )
  git("config", "core.symlinks", "false")
  assert.equal(fingerprint(), baseline)

  // The original defect: adjacent reproducible artifacts and runtime state
  // must not perturb source identity, even when their bodies change.
  write("Sources/BurinCore/Resources/pipelines/auto.harnbc", "bytecode-a")
  write("Sources/BurinCore/Resources/pipelines/auto.harnmod", "module-a")
  write("Sources/BurinCore/Resources/pipelines/.precompile-stamp", "stamp-a")
  write("Sources/BurinCore/Resources/pipelines/.harn/index.sqlite", "runtime-a")
  write("Sources/BurinCore/Resources/pipelines/.burin/session.json", "runtime-a")
  assert.equal(fingerprint(), baseline)
  write("Sources/BurinCore/Resources/pipelines/auto.harnbc", "bytecode-b")
  write("Sources/BurinCore/Resources/pipelines/.harn/index.sqlite", "runtime-b")
  assert.equal(fingerprint(), baseline)

  write("Sources/BurinCore/Resources/pipelines/auto.harn", "fn main() { 1 }\n")
  assert.notEqual(fingerprint(), baseline, "a tracked source edit must change identity")
  write("Sources/BurinCore/Resources/pipelines/auto.harn", "fn main() {}\n")
  assert.equal(fingerprint(), baseline)

  unlinkSync(path.join(pipelineRoot, "auto.harn"))
  assert.notEqual(fingerprint(), baseline, "a tracked deletion must be representable and distinct")
  write("Sources/BurinCore/Resources/pipelines/auto.harn", "fn main() {}\n")
  assert.equal(fingerprint(), baseline)

  git("update-index", "--chmod=+x", "Sources/BurinCore/Resources/pipelines/auto.harn")
  assert.notEqual(fingerprint(), baseline, "a tracked mode-only change must change identity")
  git("update-index", "--chmod=-x", "Sources/BurinCore/Resources/pipelines/auto.harn")
  assert.equal(fingerprint(), baseline)

  write("Sources/BurinCore/Resources/pipelines/new\nsource.harn.prompt", "new source\n")
  assert.notEqual(
    fingerprint(),
    baseline,
    "an intentional untracked source addition, including a newline path, must change identity",
  )
  unlinkSync(path.join(pipelineRoot, "new\nsource.harn.prompt"))
  assert.equal(fingerprint(), baseline)

  for (const [relative, changed] of [
    [".harn-version", "v0.10.111\n"],
    [".harn-revision", "b".repeat(40) + "\n"],
    ["Sources/BurinCore/Resources/harn-static-check-capabilities.json", '{"changed":true}\n'],
    ["Sources/BurinCore/Resources/pipelines/AGENTS.md", "changed guidance\n"],
  ] as const) {
    const original =
      relative === ".harn-version"
        ? "v0.10.110\n"
        : relative === ".harn-revision"
          ? "a".repeat(40) + "\n"
          : relative.endsWith("json")
            ? "{}\n"
            : "source guidance\n"
    write(relative, changed)
    assert.notEqual(fingerprint(), baseline, `${relative} must change source identity`)
    write(relative, original)
    assert.equal(fingerprint(), baseline)
  }

  // Symlink bytes are source-controlled, and their admitted target is hashed
  // independently. A link cannot smuggle mutable outside-repo state into an
  // otherwise Git-owned projection.
  const outside = path.join(tmpdir(), `burin-source-outside-${process.pid}`)
  writeFileSync(outside, "outside\n")
  write("Sources/BurinCore/Resources/pipelines/CLAUDE.md", outside)
  assert.throws(fingerprint, /must resolve to another admitted source file/)
  write("Sources/BurinCore/Resources/pipelines/CLAUDE.md", "AGENTS.md")
  rmSync(outside, { force: true })
  assert.equal(fingerprint(), baseline)

  write("outside.txt", "not part of the projection\n")
  assert.equal(fingerprint(), baseline, "unrelated repository files must not change identity")

  const notRepo = mkdtempSync(path.join(tmpdir(), "burin-not-git-"))
  assert.throws(() => pipelineSourceFingerprint(notRepo))
  rmSync(notRepo, { recursive: true, force: true })

  const cli = spawnSync(
    process.execPath,
    [
      "--experimental-strip-types",
      "--no-warnings",
      path.resolve("scripts/lib/git-source-projection.ts"),
      root,
    ],
    { encoding: "utf8" },
  )
  assert.equal(cli.status, 0, cli.stderr)
  assert.equal(cli.stdout, baseline)

  console.log("git source projection tests passed")
} finally {
  rmSync(root, { recursive: true, force: true })
}
