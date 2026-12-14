#!/usr/bin/env -S node --experimental-strip-types --no-warnings
//
// `pnpm run codegen` — every generated artifact, rewritten by its own writer.
//
// ONE COMMAND, BECAUSE THE FIX-FORWARD USED TO BE A HUNT.
//
// A stale generated artifact turns main red, and clearing it meant finding
// which of nineteen `codegen:*` scripts owns that file, in a list whose names
// do not match the check labels that report the staleness (#8423). There was
// no command that ran them all, so "regenerate everything" was a person
// reading package.json.
//
// The plan is derived, not typed here. Every `projection` row in
// `lint-harn.ts` declares either the writer that makes it pass or who writes
// the artifact instead, so a new projection joins this command at the same
// registry that wires its check into CI. A policy row whose check also has
// a writer declares it the same way and joins. `--check-registry` asserts that
// join is total in both directions: no projection row without a disposition,
// and no `codegen:*` package script this command would not run.
//
// Writers run ONE AT A TIME. They mutate the tree, several read files other
// writers produce, and a parallel pool would make the result depend on the
// interleaving. `writeLast` rows run after the rest, because a manifest that
// enumerates the tree must read it finished.

import { spawnSync } from "node:child_process"
import path from "node:path"
import process from "node:process"
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"

import { jobs } from "./lint-harn.ts"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")

export type WriterStep = {
  /** The projection check this writer makes pass, or the package script name. */
  label: string
  /** What is actually run: a package script name, or a whole command. */
  write: string
  last: boolean
}

/** The writers, in the order they run. */
export function codegenPlan(
  registry: typeof jobs = jobs,
): WriterStep[] {
  const steps: WriterStep[] = []
  for (const job of registry) {
    // Any row that declares its writer joins, projection or not.
    if (job.write === undefined) continue
    steps.push({ label: job.label, write: job.write, last: job.writeLast === true })
  }
  return [...steps.filter((step) => !step.last), ...steps.filter((step) => step.last)]
}

/**
 * Both directions of the join, so neither list can grow past the other.
 *
 * A projection row with no disposition is a check nobody can clear. A
 * `codegen:*` script this command does not run is an artifact "regenerate
 * everything" silently leaves stale, which is the same absence-reads-as-success
 * shape the aggregate exists to remove.
 */
export function registryFindings(
  registry: typeof jobs = jobs,
  packageScripts: Record<string, string> = readPackageScripts(),
): string[] {
  const findings: string[] = []
  for (const job of registry) {
    if (job.projection !== true) continue
    const declared = [job.write, job.writtenBy].filter((value) => value !== undefined)
    if (declared.length !== 1) {
      findings.push(
        `lint-harn.ts: projection ${job.label} must declare exactly one of write or writtenBy ` +
          `(declared ${declared.length})`,
      )
    }
    if (job.writeLast === true && job.write === undefined) {
      findings.push(`lint-harn.ts: projection ${job.label} is writeLast with no writer`)
    }
  }
  const planned = new Set(codegenPlan(registry).map((step) => step.write))
  for (const script of Object.keys(packageScripts)) {
    if (!script.startsWith("codegen:") || script.endsWith(":check")) continue
    if (planned.has(script)) continue
    findings.push(
      `package.json: ${script} writes a generated artifact that \`pnpm run codegen\` would not run; ` +
        "give its projection row a write",
    )
  }
  for (const step of codegenPlan(registry)) {
    if (!step.write.startsWith("codegen:")) continue
    if (packageScripts[step.write] !== undefined) continue
    findings.push(`lint-harn.ts: projection ${step.label} names missing package script ${step.write}`)
  }
  return findings
}

function readPackageScripts(): Record<string, string> {
  const manifest = JSON.parse(readFileSync(path.join(repoRoot, "package.json"), "utf8")) as {
    scripts?: Record<string, string>
  }
  return manifest.scripts ?? {}
}

function runStep(step: WriterStep): number {
  const command = step.write.startsWith("codegen:") ? `pnpm run ${step.write}` : step.write
  const result = spawnSync(command, { cwd: repoRoot, shell: true, stdio: "inherit" })
  if (result.error !== undefined) {
    process.stderr.write(`codegen: ${step.label} could not start: ${result.error.message}\n`)
    return 1
  }
  return result.status ?? 1
}

export function main(argv: string[]): number {
  const plan = codegenPlan()
  if (argv.includes("--check-registry")) {
    const findings = registryFindings()
    for (const finding of findings) process.stderr.write(`${finding}\n`)
    if (findings.length > 0) return 1
    process.stdout.write(
      `codegen registry: ${plan.length} writers, every projection row disposed, ` +
        "every codegen script planned\n",
    )
    return 0
  }
  if (argv.includes("--list")) {
    for (const step of plan) process.stdout.write(`${step.label}\t${step.write}\n`)
    return 0
  }
  const findings = registryFindings()
  if (findings.length > 0) {
    // Refused before writing anything: a plan that does not cover the registry
    // would rewrite most of the tree and still leave the artifact someone ran
    // this command for.
    for (const finding of findings) process.stderr.write(`${finding}\n`)
    process.stderr.write("codegen: refusing to run an incomplete plan\n")
    return 1
  }
  for (const [index, step] of plan.entries()) {
    process.stdout.write(`codegen (${index + 1}/${plan.length}): ${step.label}\n`)
    const status = runStep(step)
    if (status !== 0) {
      // BY NAME, AND WITH WHAT IS LEFT. A writer that fails halfway leaves the
      // tree partly regenerated, so the operator needs the failing writer and
      // the ones that never ran, not a single non-zero exit.
      const remaining = plan.slice(index + 1).map((rest) => rest.label)
      process.stderr.write(`codegen: ${step.label} failed (exit ${status}), running \`${step.write}\`\n`)
      process.stderr.write(
        remaining.length === 0
          ? "codegen: it was the last writer; every other writer ran\n"
          : `codegen: ${remaining.length} writer(s) did not run: ${remaining.join(", ")}\n`,
      )
      return status
    }
  }
  process.stdout.write(`codegen: ${plan.length} writers ran\n`)
  return 0
}

if (process.argv[1] !== undefined && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.exitCode = main(process.argv.slice(2))
}
