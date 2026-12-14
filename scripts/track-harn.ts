#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Read-only selector. The workflow dispatches the selected exact SHA. Harn's
// `green` tags own "this commit passed its full CI"; no expired artifact or
// unreadable tag can become a bump.
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"

import {
  type RunArtifact,
  type SourceCandidateRun,
  NATIVE_CANDIDATE_TARGETS,
  liveNativeCandidate,
  measureHarnPinLag,
  tagIsAncestor,
} from "./lib/harn-track-selection.ts"
import { parseHarnVersion } from "./lib/harn-version.ts"

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const HARN_REPO = "burin-labs/harn"
// A candidate is built on a green commit every few hours, so this many
// checkpoints always spans several candidates while their artifacts live.
const GREEN_TAG_WINDOW = 30
const GREEN_TAG = /^refs\/tags\/(green-\d{8}T\d{6}Z-\d+)$/
const SHA = /^[0-9a-f]{40}$/

function api<T>(endpoint: string, fields?: string, paginate = false): T {
  const args = ["api", endpoint]
  if (fields) args.push("--jq", fields)
  if (paginate) args.push("--paginate", "--slurp")
  const result = spawnSync("gh", args, { encoding: "utf8", cwd: ROOT, maxBuffer: 16 * 1024 * 1024 })
  if (result.error || result.status !== 0) {
    throw new Error(`GitHub API read failed at ${endpoint}: ${result.stderr || result.error}`)
  }
  return JSON.parse(result.stdout) as T
}

// Newest first. The tag name leads with its UTC time, so name order is time order.
function recentGreenTags(): Array<{ name: string; object: { type: string; sha: string } }> {
  const pages = api<Array<Array<{ ref: string; object: { type: string; sha: string } }>>>(
    `repos/${HARN_REPO}/git/matching-refs/tags/green-?per_page=100`, undefined, true,
  )
  if (!Array.isArray(pages) || pages.some((page) => !Array.isArray(page))) {
    throw new Error("Harn green tags unreadable")
  }
  return pages.flat().flatMap((entry) => {
    const name = GREEN_TAG.exec(entry.ref)?.[1]
    return name === undefined ? [] : [{ name, object: entry.object }]
  }).sort((a, b) => b.name.localeCompare(a.name)).slice(0, GREEN_TAG_WINDOW)
}

function greenCommit(tag: { name: string; object: { type: string; sha: string } }): string {
  const sha = tag.object.type === "commit"
    ? tag.object.sha
    : api<{ object?: { type?: string; sha?: string } }>(`repos/${HARN_REPO}/git/tags/${tag.object.sha}`).object?.sha
  if (!SHA.test(sha ?? "")) throw new Error(`Harn green tag ${tag.name} does not name a commit`)
  return sha!
}

function nearestTag(sha: string): string {
  const tags = api<Array<{ name: string }>>(`repos/${HARN_REPO}/tags?per_page=30`)
  if (!Array.isArray(tags) || tags.length === 0) throw new Error("Harn tags unreadable or empty")
  const ancestors: Array<{ tag: string; distance: number }> = []
  for (const entry of tags) {
    if (parseHarnVersion(entry.name, true) === null) continue
    const relation = api<{ status: string; ahead_by: number }>(
      `repos/${HARN_REPO}/compare/${encodeURIComponent(entry.name)}...${sha}`,
      "{status,ahead_by}",
    )
    if (tagIsAncestor(relation)) ancestors.push({ tag: entry.name, distance: relation.ahead_by })
    // Tags arrive newest first. The first ancestor is usually nearest, but
    // compare distance decides when a hotfix tag and main branch interleave.
    if (ancestors.length >= 3) break
  }
  ancestors.sort((a, b) => a.distance - b.distance)
  const nearest = ancestors[0]
  if (nearest === undefined) throw new Error(`no released Harn tag is an ancestor of ${sha}`)
  return nearest.tag
}

// GitHub's artifact digest covers its ZIP, while the manifest covers the
// enclosed release archive. Measure both identities without loading a large
// native archive into Node's heap or extracting any executable.
function verifiedNativeArchives(artifacts: readonly RunArtifact[], manifest: NonNullable<SourceCandidateRun["manifest"]>): Record<string, string> {
  const temporary = fs.mkdtempSync(path.join(os.tmpdir(), "harn-candidate-proof-"))
  const digests: Record<string, string> = {}
  try {
    for (const target of NATIVE_CANDIDATE_TARGETS) {
      const matches = artifacts.filter((artifact) => artifact.name === `harn-${target}`)
      if (matches.length !== 1 || matches[0].expired || matches[0].size_in_bytes <= 0
        || matches[0].size_in_bytes > 512 * 1024 * 1024
        || !/^sha256:[0-9a-f]{64}$/.test(matches[0].digest ?? "")) return {}
      const artifact = matches[0]
      const uploadPath = path.join(temporary, "archive.zip")
      const output = fs.openSync(uploadPath, "w", 0o600)
      const started = Date.now()
      let download
      try {
        download = spawnSync("gh", ["api", `repos/${HARN_REPO}/actions/artifacts/${artifact.id}/zip`, "--allow-escape-sequences"],
          { cwd: ROOT, stdio: ["ignore", output, "pipe"], encoding: "utf8", timeout: 120_000 })
      } finally {
        fs.closeSync(output)
      }
      if (download.error || download.status !== 0) return {}
      const validation = spawnSync("python3", [path.join(ROOT, "scripts/lib/harn-candidate-manifest.py"),
        "--zip-sha256", artifact.digest!.slice(7), "--verify-archive-zip", uploadPath,
        `harn-${target}.tar.xz`, manifest.archiveDigests[target]], { encoding: "utf8", cwd: ROOT })
      console.error(`candidate ${target}: ${fs.statSync(uploadPath).size} upload bytes measured in ${Date.now() - started}ms`)
      if (validation.error || validation.status !== 0) {
        console.error(`candidate ${target}: archive admission failed: ${validation.stderr.trim()}`)
        return {}
      }
      digests[target] = validation.stdout.trim()
    }
    return digests
  } finally {
    fs.rmSync(temporary, { recursive: true, force: true })
  }
}

// Successful main-branch runs of Harn's release producer at one commit. The
// native fetch installs only archives these runs attest, so a commit without
// one cannot become a pin no matter how green its CI is.
function readSourceCandidates(sha: string): SourceCandidateRun[] {
  type ProducerRun = {
    id: number
    head_sha: string
    head_branch: string | null
    status: string
    conclusion: string | null
    path?: string
    head_repository?: { full_name?: string }
  }
  // Scope by exact candidate SHA so accumulated historical producers cannot
  // exhaust GitHub's filtered-run limit or hide evidence in another page.
  const pages = api<Array<{ total_count: number; workflow_runs: ProducerRun[] }>>(
    `repos/${HARN_REPO}/actions/workflows/build-release-binaries.yml/runs?head_sha=${sha}&branch=main&status=success&per_page=100`,
    undefined, true,
  )
  if (!Array.isArray(pages) || pages.length === 0 || pages.some((page) =>
    !Number.isSafeInteger(page?.total_count) || page.total_count < 0
    || !Array.isArray(page.workflow_runs) || page.total_count !== pages[0].total_count)) {
    throw new Error(`Harn release producer runs unreadable for ${sha}`)
  }
  const producers = pages.flatMap((page) => page.workflow_runs)
  if (producers.length !== pages[0].total_count || producers.some((run) =>
    !Number.isSafeInteger(run?.id) || run.id <= 0 || run.head_sha !== sha)
    || new Set(producers.map((run) => run.id)).size !== producers.length) {
    throw new Error(`Harn release producer runs incomplete for ${sha}: reported=${pages[0].total_count} observed=${producers.length}`)
  }
  const runs: SourceCandidateRun[] = []
  for (const run of producers) {
    if (
      run.head_branch !== "main" ||
      run.status !== "completed" ||
      run.head_repository?.full_name !== HARN_REPO ||
      run.conclusion !== "success" ||
      run.path !== ".github/workflows/build-release-binaries.yml"
    ) continue
    const listing = api<{ total_count: number; artifacts: RunArtifact[] }>(
      `repos/${HARN_REPO}/actions/runs/${run.id}/artifacts?per_page=100`,
    )
    if (!Array.isArray(listing.artifacts) || listing.total_count !== listing.artifacts.length) {
      throw new Error(`release producer artifacts unreadable or incomplete for run ${run.id}`)
    }
    const manifests = listing.artifacts.filter((artifact) =>
      artifact.name === `candidate-manifest-${sha}` && !artifact.expired
        && artifact.size_in_bytes > 0 && /^sha256:[0-9a-f]{64}$/.test(artifact.digest ?? ""))
    let manifest: SourceCandidateRun["manifest"] = null
    if (manifests.length === 1) {
      const upload = spawnSync("gh", ["api", `repos/${HARN_REPO}/actions/artifacts/${manifests[0].id}/zip`, "--allow-escape-sequences"],
        { cwd: ROOT, maxBuffer: 8 * 1024 * 1024 })
      if (!upload.error && upload.status === 0) {
        const validation = spawnSync("python3", [
          path.join(ROOT, "scripts/lib/harn-candidate-manifest.py"),
          "--revision", sha, "--zip-sha256", manifests[0].digest!.slice(7),
          ...NATIVE_CANDIDATE_TARGETS.flatMap((target) =>
            ["--archive", target, `harn-${target}.tar.xz`, "darwin"]),
        ], { input: upload.stdout, encoding: "utf8", cwd: ROOT })
        if (!validation.error && validation.status === 0) {
          manifest = JSON.parse(validation.stdout) as NonNullable<SourceCandidateRun["manifest"]>
        } else {
          console.error(`candidate run ${run.id}: manifest admission failed: ${validation.stderr.trim()}`)
        }
      } else {
        console.error(`candidate run ${run.id}: manifest upload unreadable`)
      }
    }
    const verifiedArchiveDigests = manifest === null ? {} : verifiedNativeArchives(listing.artifacts, manifest)
    runs.push({ runId: run.id, artifacts: listing.artifacts, manifest, verifiedArchiveDigests })
  }
  return runs
}

// Newest green commit first, stopping at the first live candidate, so one
// selection downloads one candidate's archives instead of every candidate's.
function selectGreenCandidate() {
  const tags = recentGreenTags()
  if (tags.length === 0) throw new Error("Harn has no readable green tags")
  for (const tag of tags) {
    const sha = greenCommit(tag)
    const candidate = liveNativeCandidate(sha, readSourceCandidates(sha))
    if (candidate !== null) return { sha, greenTag: tag.name, ...candidate }
  }
  throw new Error(`no green Harn commit with a live signed native candidate among ${tags.length} green tags`)
}

function main(): void {
  const commits = api<Array<{ sha: string; commit?: { committer?: { date?: string } } }>>(
    `repos/${HARN_REPO}/commits?sha=main&per_page=1`,
  )
  if (!Array.isArray(commits) || commits.length === 0) throw new Error("Harn main history is unreadable")
  const selected = selectGreenCandidate()
  const tag = nearestTag(selected.sha)
  const currentRevisionPath = path.join(ROOT, ".harn-revision")
  const currentRevision = fs.existsSync(currentRevisionPath)
    ? fs.readFileSync(currentRevisionPath, "utf8").trim()
    : ""
  let pinLagHours: number | null = null
  let pinBehindBy: number | null = null
  if (currentRevision !== "") {
    if (!/^[0-9a-f]{40}$/.test(currentRevision)) throw new Error("committed Harn revision is unreadable")
    const relation = api<{ status: string; ahead_by: number }>(
      `repos/${HARN_REPO}/compare/${currentRevision}...${commits[0].sha}`,
      "{status,ahead_by}",
    )
    const pinned = api<{ commit?: { committer?: { date?: string } } }>(
      `repos/${HARN_REPO}/commits/${currentRevision}`,
    )
    const lag = measureHarnPinLag({
      mainTime: commits[0].commit?.committer?.date ?? "",
      pinTime: pinned.commit?.committer?.date ?? "",
      relation,
    })
    pinLagHours = lag.hours
    pinBehindBy = lag.commits
  }
  const result = {
    schema: "burin.harn_main_tracking.v1", observedAt: new Date().toISOString(),
    ...selected, tag, mainSha: commits[0].sha, currentRevision,
    alreadyPinned: selected.sha === currentRevision, pinLagHours, pinBehindBy,
  }
  process.stdout.write(`${JSON.stringify(result)}\n`)
}

try {
  main()
} catch (error) {
  console.error(`track-harn: ${error instanceof Error ? error.message : String(error)}`)
  process.exitCode = 1
}
