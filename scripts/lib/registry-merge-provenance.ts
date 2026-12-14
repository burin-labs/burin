import { execFileSync } from "node:child_process"

// Only the PR merged AS this commit can supply discarded branch messages.
// Associated open PRs, PR prose, and neighboring merges are not provenance.
type SourceCommit = { sha: string; message: string }

function repositoryApi(repository: string): (endpoint: string) => unknown {
  if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repository)) {
    throw new Error("registry merge provenance: invalid repository")
  }
  return (endpoint: string): unknown => JSON.parse(execFileSync(
    "gh", ["api", "--paginate", "--slurp", `repos/${repository}/${endpoint}`],
    { encoding: "utf8", maxBuffer: 16 * 1024 * 1024 },
  ))
}

function pages(value: unknown): Record<string, unknown>[] {
    if (!Array.isArray(value) || value.length === 0 || !value.every(Array.isArray)) {
      throw new Error("registry merge provenance: expected complete API pages")
    }
    const rows: unknown[] = value.flat()
    if (!rows.every(row => row !== null && typeof row === "object" && !Array.isArray(row))) {
      throw new Error("registry merge provenance: invalid API record")
    }
    return rows as Record<string, unknown>[]
}

function mergedSourceCommits(repository: string, mergeSha: string): SourceCommit[] {
  const api = repositoryApi(repository)
  if (!/^[a-f0-9]{40}$/.test(mergeSha)) throw new Error("registry merge provenance: invalid commit")
  const matches = pages(api(`commits/${mergeSha}/pulls?per_page=100`))
    .filter(pr => pr.merge_commit_sha === mergeSha && typeof pr.merged_at === "string")
  if (matches.length === 0) return [] // A direct push still needs its own trailer.
  if (matches.length !== 1 || !Number.isSafeInteger(matches[0].number)) {
    throw new Error("registry merge provenance: ambiguous merged PR")
  }
  const number = matches[0].number
  const detailPages = api(`pulls/${number}`)
  if (!Array.isArray(detailPages) || detailPages.length !== 1) {
    throw new Error("registry merge provenance: missing PR detail")
  }
  const pr = detailPages[0]
  if (pr?.merged !== true || pr.merge_commit_sha !== mergeSha
    || pr.base?.repo?.full_name !== repository || !/^[a-f0-9]{40}$/.test(pr.head?.sha ?? "")
    || !Number.isSafeInteger(pr.commits) || pr.commits < 1) {
    throw new Error("registry merge provenance: merged PR identity mismatch")
  }
  const commits = pages(api(`pulls/${number}/commits?per_page=100`))
  // GitHub caps this endpoint at 250 commits. Refuse partial history, including
  // that cap, rather than silently losing the message carrying an allowance.
  if (commits.length !== pr.commits || commits.at(-1)?.sha !== pr.head.sha
    || new Set(commits.map(commit => commit.sha)).size !== commits.length) {
    throw new Error("registry merge provenance: incomplete PR commit history")
  }
  const messages = commits.map(commit => {
    const data = commit.commit as { message?: unknown } | undefined
    if (!/^[a-f0-9]{40}$/.test(String(commit.sha)) || typeof data?.message !== "string") {
      throw new Error("registry merge provenance: invalid commit message record")
    }
    return { sha: String(commit.sha), message: data.message }
  })
  process.stdout.write(`registry merge provenance: ${mergeSha.slice(0, 9)} PR #${number}, ${commits.length} commits\n`)
  return messages
}

export function mergedCommitMessages(repository: string, mergeSha: string): string[] {
  return mergedSourceCommits(repository, mergeSha).map(commit => commit.message)
}

// A stacked branch retains original source commits after its parent is squashed.
// Only authenticated membership in a completed merge on the selected base can
// retire their allowances. Tree equality and open associated PRs prove neither.
export function integratedSourceReader(repository: string, isOnBase: (sha: string) => boolean): (sha: string) => boolean {
  const api = repositoryApi(repository)
  const cache = new Map<string, Set<string>>()
  return sourceSha => {
    if (!/^[a-f0-9]{40}$/.test(sourceSha)) throw new Error("registry merge provenance: invalid source commit")
    for (const pr of pages(api(`commits/${sourceSha}/pulls?per_page=100`))) {
      if (typeof pr.merged_at !== "string") continue
      if (typeof pr.merge_commit_sha !== "string" || !/^[a-f0-9]{40}$/.test(pr.merge_commit_sha)) {
        throw new Error("registry merge provenance: invalid merged source identity")
      }
      const mergeSha = pr.merge_commit_sha as string
      if (!isOnBase(mergeSha)) continue
      let sources = cache.get(mergeSha)
      if (!sources) {
        sources = new Set(mergedSourceCommits(repository, mergeSha).map(commit => commit.sha))
        cache.set(mergeSha, sources)
      }
      if (sources.has(sourceSha)) return true
    }
    return false
  }
}
