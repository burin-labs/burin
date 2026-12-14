// Census the Harn source every crate in this build actually resolves from.
//
// The question this answers is "which Harn is compiled in", and the only
// artifact that can answer it is Cargo's own resolution. `Cargo.lock` cannot:
// a `paths` override redirects a package without leaving any trace in the lock,
// which is exactly how a build came to redirect the provider catalog while the
// lock still read the release tag for everything else.
//
// A partial redirect is the defect this exists to name. It is invisible from
// either end — the build stamp claimed one commit, the lock recorded another,
// and neither said the two disagreed — so the census reports the SOURCES it
// found and the packages under each, never a bare verdict.
//
// Every second source is drift. The provider catalog crate once rode on its
// own revision, and that is how the reader of the catalog artifact came to lag
// the `harn` binary writing it (#8902); every Harn package now resolves from
// the one source that carries the runtime.

import { spawnSync } from "node:child_process"
import path from "node:path"

/** One resolved Harn package and where Cargo actually took it from. */
export type HarnPackage = {
  name: string
  version: string
  /** `git` when resolved from the Harn repository, `path` from a local checkout. */
  origin: "git" | "path"
  /** The tag or revision for a git origin; the directory for a path origin. */
  locator: string
}

/** One resolved source and the packages Cargo took from it. */
export type HarnSource = {
  locator: string
  origin: "git" | "path"
  packages: HarnPackage[]
  /** `runtime` for the source carrying `harn-vm`, `null` for any other. */
  role: "runtime" | null
}

export type HarnSourceCensus = {
  packages: HarnPackage[]
  sources: HarnSource[]
  /** The source carrying `harn-vm`, which is the Harn the product runs. */
  runtime: HarnSource | null
  /** Sources other than the runtime, and a graph without exactly one runtime. */
  drift: { locator: string; reason: string; packages: string[] }[]
  coherent: boolean
}

const HARN_REPOSITORY = "burin-labs/harn"
const RUNTIME_PACKAGE = "harn-vm"

function classifyGitSource(source: string): string | null {
  if (!source.startsWith("git+") || !source.includes(HARN_REPOSITORY)) return null
  const tag = /[?&]tag=([^&#]+)/.exec(source)
  if (tag) return `tag=${tag[1]}`
  const rev = /[?&]rev=([^&#]+)/.exec(source)
  if (rev) return `rev=${rev[1]}`
  const pinned = /#([0-9a-f]{40})$/.exec(source)
  return pinned ? `rev=${pinned[1]}` : "unpinned"
}

export type CensusOptions = {
  /** The repository root, where the build wrapper lives. */
  rootDir: string
  /** The `crates/burin-tui` workspace whose resolution is being measured. */
  manifestDir: string
  /** `BURIN_HARN_SOURCE_ROOT`, when the build sets one. */
  sourceRoot?: string
  /** Extra Cargo arguments, so the census can reuse the build's own override. */
  cargoArgs?: readonly string[]
}

/**
 * Measure the Harn sources this build resolves.
 *
 * Throws rather than returning an empty census when Cargo fails or the graph
 * contains no Harn at all. A census that measured nothing must never read as a
 * coherent one: "no package disagreed" and "no package was examined" are the
 * same sentence to a caller that only checks a boolean.
 */
export function censusHarnSources(options: CensusOptions): HarnSourceCensus {
  // Through the build wrapper, never a bare `cargo`. The wrapper is what
  // applies a source-root override, so a census that called Cargo directly
  // would measure a graph the build does not compile and report a redirect as
  // absent purely because it asked the wrong question.
  const wrapper = path.join(options.rootDir, "scripts", "tui-cargo.sh")
  const result = spawnSync(
    wrapper,
    ["metadata", "--format-version", "1", ...(options.cargoArgs ?? [])],
    { cwd: options.rootDir, encoding: "utf8", maxBuffer: 256 * 1024 * 1024 },
  )
  if (result.status !== 0) {
    throw new Error(
      `${wrapper} metadata failed (exit ${result.status ?? "signal"}).\n` +
        `${result.stderr ?? ""}`.trim(),
    )
  }

  const metadata = JSON.parse(result.stdout) as {
    packages: { name: string; version: string; source: string | null; manifest_path: string }[]
  }
  const sourceRoot = options.sourceRoot ? path.resolve(options.sourceRoot) : null

  const packages: HarnPackage[] = []
  for (const pkg of metadata.packages) {
    if (typeof pkg.source === "string") {
      const locator = classifyGitSource(pkg.source)
      if (locator === null) continue
      packages.push({ name: pkg.name, version: pkg.version, origin: "git", locator })
      continue
    }
    // A path-resolved package is Harn only when it lives under the checkout the
    // build named. Matching on the `harn-` name prefix instead would count this
    // repository's own crates on any day someone adds one.
    if (sourceRoot === null) continue
    const manifest = path.resolve(pkg.manifest_path)
    if (manifest.startsWith(`${sourceRoot}${path.sep}`)) {
      packages.push({ name: pkg.name, version: pkg.version, origin: "path", locator: sourceRoot })
    }
  }

  return auditHarnSources(packages)
}

/**
 * Decide the verdict over an already-measured package list.
 *
 * Split from the measurement so the rule can be driven by fixtures. Cargo is
 * needed to learn what resolved; it is not needed to decide whether what
 * resolved is coherent, and a rule that can only be exercised by running a real
 * build is a rule nobody tests.
 */
export function auditHarnSources(packages: HarnPackage[]): HarnSourceCensus {
  if (packages.length === 0) {
    throw new Error(
      "no Harn packages resolved. The census measured nothing, which is not the same as " +
        "measuring a clean graph; the pin format or workspace layout changed and this " +
        "instrument no longer sees the dependency it exists to check.",
    )
  }

  const grouped = new Map<string, HarnPackage[]>()
  for (const pkg of packages) {
    const bucket = grouped.get(pkg.locator)
    if (bucket) bucket.push(pkg)
    else grouped.set(pkg.locator, [pkg])
  }

  const sources: HarnSource[] = []
  const drift: HarnSourceCensus["drift"] = []
  for (const [locator, members] of grouped) {
    const carriesRuntime = members.some((member) => member.name === RUNTIME_PACKAGE)
    const role: HarnSource["role"] = carriesRuntime ? "runtime" : null
    if (!carriesRuntime) {
      drift.push({
        locator,
        reason: "this source does not carry the runtime; every Harn package must",
        packages: members.map((member) => member.name).sort(),
      })
    }
    sources.push({ locator, origin: members[0].origin, packages: members, role })
  }

  const runtimeSources = sources.filter((source) => source.role === "runtime")
  if (runtimeSources.length !== 1) {
    drift.push({
      locator: runtimeSources.map((source) => source.locator).join(", ") || "<none>",
      reason: `the graph must carry exactly one ${RUNTIME_PACKAGE}; found ${runtimeSources.length}`,
      packages: [],
    })
  }

  return {
    packages,
    sources,
    runtime: runtimeSources[0] ?? null,
    drift,
    coherent: drift.length === 0,
  }
}

/**
 * Render the census as the lines a person reads.
 *
 * Every source is listed with its role and package count, and a drifting source
 * also lists its packages. Naming them is the point: "3 packages did not move"
 * sends the reader back to Cargo, while naming `harn-vm` tells them the runtime
 * itself came from the tag.
 */
export function formatHarnSourceCensus(census: HarnSourceCensus): string {
  const lines: string[] = []
  lines.push(
    `${census.packages.length} Harn package(s) resolved from ${census.sources.length} source(s):`,
  )
  const ordered = [...census.sources].sort((a, b) => b.packages.length - a.packages.length)
  for (const source of ordered) {
    const kind = source.origin === "path" ? "local checkout" : "repository"
    const role = source.role === "runtime" ? "runtime" : "UNDECLARED"
    lines.push(`  ${kind} ${source.locator} [${role}]: ${source.packages.length} package(s)`)
    if (source.role === null) {
      lines.push(`    ${source.packages.map((pkg) => pkg.name).sort().join(", ")}`)
    }
  }
  for (const entry of census.drift) {
    lines.push(`  drift at ${entry.locator}: ${entry.reason}`)
    if (entry.packages.length > 0) lines.push(`    ${entry.packages.join(", ")}`)
  }
  return lines.join("\n")
}
