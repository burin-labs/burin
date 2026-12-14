// Every gate in scripts/ discovers its own corpus — a directory walk, a filter
// over package.json, a parsed report — and then reports the violations it finds
// inside it. That shape has one silent failure mode: when discovery comes back
// empty, there is nothing to violate, so the gate exits clean. A gate that
// measures nothing cannot fail, and its green is indistinguishable from a green
// earned on a clean tree.
//
// Discovery returning empty is a defect in the gate, not a statement about the
// code under test. These helpers make that state loud at the point it happens,
// so the corpus a gate protects cannot be renamed out from under it.

import { existsSync, readFileSync } from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

/**
 * Fail when discovery found nothing to measure.
 *
 * `corpus` names what was being looked for, in the plural and in the gate's own
 * vocabulary ("`.harn` files under Sources", "scripts named test:script:*"),
 * because the reader's next question is always which lookup came back empty.
 */
export function requireEvidence(found: number, gate: string, corpus: string): void {
  if (found > 0) {
    return
  }
  throw new Error(
    `${gate}: discovered no ${corpus}, so this run measured nothing and cannot fail. `
      + `That is a defect in the gate, not a pass: whatever it reads has most likely moved or been `
      + `renamed. Repoint it at the corpus, or delete the gate if the corpus is gone for good.`,
  )
}

export type GateReadEntry = { root: string; extensions: string[] }
export type GateReadScope = {
  trigger: string
  reads: GateReadEntry[]
  files: Record<string, string>
}

const REGISTRY_PATH = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
  "config",
  "gate-read-scope.json",
)

let cachedRegistry: Record<string, GateReadScope> | null = null

function registry(): Record<string, GateReadScope> {
  if (cachedRegistry === null) {
    const parsed = JSON.parse(readFileSync(REGISTRY_PATH, "utf8")) as {
      gates?: Record<string, GateReadScope>
    }
    const gates = parsed.gates ?? {}
    requireEvidence(Object.keys(gates).length, "gate-read-scope", "gates in the read-scope registry")
    cachedRegistry = gates
  }
  return cachedRegistry
}

/**
 * One gate's declared read scope, from the registry both the gate and CI read.
 *
 * A gate used to hold its corpus in a private literal — `const INCLUDE_DIRS =
 * ["Sources", "scripts"]` — which made the gate's read scope invisible to
 * anything that had to keep the CI trigger a superset of it. Reading the
 * declaration back out of one file removes the second list that has to agree.
 */
export function gateReadScope(gate: string): GateReadScope {
  const scope = registry()[gate]
  if (scope === undefined) {
    throw new Error(
      `${gate}: no entry in scripts/config/gate-read-scope.json. A gate declares the paths it `
        + `reads there so its CI trigger can be checked against them; add the entry rather than `
        + `holding the corpus in a private literal.`,
    )
  }
  return scope
}

/** The directory trees this gate walks, repository-relative and in declared order. */
export function gateReadRoots(gate: string): string[] {
  return gateReadScope(gate).reads.map((entry) => entry.root)
}

/**
 * One exact file the gate opens, by the role it plays for that gate.
 *
 * Roles rather than positions, because the reader's question at the call site is
 * always "which file is this", and a role survives reordering.
 */
export function gateReadFile(gate: string, role: string): string {
  const file = gateReadScope(gate).files[role]
  if (file === undefined) {
    throw new Error(
      `${gate}: no file with role "${role}" in scripts/config/gate-read-scope.json. `
        + `Every exact file a gate opens is declared there so its CI trigger can be checked `
        + `against it.`,
    )
  }
  return file
}

/** Whether `name` carries a suffix this gate declared it reads under `root`. */
export function gateReadsName(gate: string, root: string, name: string): boolean {
  const entry = gateReadScope(gate).reads.find((candidate) => candidate.root === root)
  if (entry === undefined) {
    throw new Error(
      `${gate}: ${root} is not a declared read root in scripts/config/gate-read-scope.json.`,
    )
  }
  return entry.extensions.some((extension) => name.endsWith(extension))
}

/**
 * Resolve this gate's declared read roots, failing on any that is absent.
 *
 * The absent-directory reasoning in `requireInputDirs` applies unchanged; this
 * only removes the gate's private copy of which directories those are.
 */
export function gateInputDirs(root: string, gate: string): string[] {
  return requireInputDirs(root, gateReadRoots(gate), gate)
}

/**
 * Resolve configured input directories, failing on any that is absent.
 *
 * Skipping a missing directory is the tempting reading — "nothing there, nothing
 * to check" — but a directory named in a gate's configuration is a claim that it
 * exists. Honouring the claim silently turns the gate off when the claim breaks.
 */
export function requireInputDirs(root: string, dirs: string[], gate: string): string[] {
  const missing = dirs.filter((dir) => !existsSync(path.resolve(root, dir)))
  if (missing.length > 0) {
    const subject = missing.length === 1 ? "directory" : "directories"
    throw new Error(
      `${gate}: configured input ${subject} ${missing.join(", ")} not found under ${root}. `
        + `A gate cannot check a path that is not there; repoint it or drop the path.`,
    )
  }
  return dirs.map((dir) => path.resolve(root, dir))
}
