export interface RunArtifact {
  id: number
  name: string
  expired: boolean
  size_in_bytes: number
  digest?: string
}

export interface CertifiedNativeCandidate {
  candidateManifestArtifactId: number
  candidateRunId: number
}

/** A successful main-branch run of Harn's release producer at one commit. */
export interface SourceCandidateRun {
  runId: number
  artifacts: readonly RunArtifact[]
  manifest: { sourceCommit: string; archiveDigests: Record<string, string> } | null
  verifiedArchiveDigests?: Record<string, string>
}

// The native fetch installs a Darwin archive bound by the candidate manifest.
// The manifest is assembled only after every target archive was built, and
// the release files ride beside it.
export const NATIVE_CANDIDATE_TARGETS = ["aarch64-apple-darwin", "x86_64-apple-darwin"] as const

function liveArtifact(artifacts: readonly RunArtifact[], name: string): boolean {
  const matches = artifacts.filter((artifact) => artifact.name === name)
  return matches.length === 1 && !matches[0].expired && matches[0].size_in_bytes > 0
    && /^sha256:[0-9a-f]{64}$/.test(matches[0].digest ?? "")
}

/** The first producer run whose complete native candidate is still downloadable. */
export function liveNativeCandidate(
  sha: string,
  runs: readonly SourceCandidateRun[],
): CertifiedNativeCandidate | null {
  const required = [
    `candidate-manifest-${sha}`,
    "harn-release-files",
    ...NATIVE_CANDIDATE_TARGETS.map((target) => `harn-${target}`),
  ]
  const run = runs.find((candidate) =>
    candidate.manifest?.sourceCommit === sha
      && NATIVE_CANDIDATE_TARGETS.every((target) =>
        /^[0-9a-f]{64}$/.test(candidate.manifest?.archiveDigests[target] ?? "")
          && candidate.verifiedArchiveDigests?.[target] === candidate.manifest?.archiveDigests[target])
      && required.every((name) => liveArtifact(candidate.artifacts, name)),
  )
  if (run === undefined) return null
  const manifest = run.artifacts.find((artifact) => artifact.name === `candidate-manifest-${sha}`)!
  return { candidateRunId: run.runId, candidateManifestArtifactId: manifest.id }
}

export function tagIsAncestor(compare: { status: string; ahead_by: number }): boolean {
  return (
    (compare.status === "ahead" || compare.status === "identical") &&
    Number.isSafeInteger(compare.ahead_by) &&
    compare.ahead_by >= 0
  )
}

export function measureHarnPinLag(input: {
  mainTime: string
  pinTime: string
  relation: { status: string; ahead_by: number }
}): { hours: number; commits: number } {
  if (!tagIsAncestor(input.relation)) throw new Error("pinned Harn revision is not on Harn main")
  const main = Date.parse(input.mainTime)
  const pinned = Date.parse(input.pinTime)
  if (!Number.isFinite(main) || !Number.isFinite(pinned) || pinned > main) {
    throw new Error("Harn main or pinned commit time is unreadable or reversed")
  }
  return { hours: (main - pinned) / 3_600_000, commits: input.relation.ahead_by }
}
