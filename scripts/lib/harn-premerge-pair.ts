/** Narrow PR-only provenance for a Harn head that has not merged yet. */
export interface PairPr {
  number: number
  state: string
  base: { ref: string }
  head: { sha: string; ref: string; repo: { full_name: string } }
  user: { login: string }
  author_association?: string
  body: string | null
  auto_merge: object | null
}

export type PremergePairIdentity =
  | { kind: "canary"; pullRequest: number; revisionPrefix: string }
  | { kind: "repair"; pullRequest: number; revision: string }

/** Normalize the one explicit repair declaration or the existing bot projection. */
export function readPremergePair(pr: PairPr): PremergePairIdentity | { reason: string } {
  const declarations = (pr.body ?? "").split(/\r?\n/)
    .filter((line) => line.startsWith("Harn-Premerge-Pair:"))
  if (declarations.length > 0) {
    if (declarations.length !== 1) return { reason: "Burin PR has ambiguous Harn pairing declarations" }
    let value: unknown
    try { value = JSON.parse(declarations[0].slice("Harn-Premerge-Pair:".length).trim()) }
    catch { return { reason: "Burin PR has malformed Harn pairing JSON" } }
    if (value === null || typeof value !== "object" || Array.isArray(value)) {
      return { reason: "Burin PR Harn pairing must be an object" }
    }
    const record = value as Record<string, unknown>
    if (Object.keys(record).length !== 2 ||
        !Number.isSafeInteger(record.pullRequest) || (record.pullRequest as number) < 1 ||
        typeof record.revision !== "string" || !/^[0-9a-f]{40}$/.test(record.revision)) {
      return { reason: "Burin PR Harn pairing requires only a positive pullRequest and full lowercase revision" }
    }
    return { kind: "repair", pullRequest: record.pullRequest as number, revision: record.revision }
  }
  const branch = /^automation\/canary-harn-([1-9][0-9]*)-([0-9a-f]{12})$/.exec(pr.head.ref)
  const pullRequest = Number(branch?.[1])
  if (!branch || !Number.isSafeInteger(pullRequest)) {
    return { reason: "Burin PR has no explicit Harn repair pair or canary pairing branch" }
  }
  return { kind: "canary", pullRequest, revisionPrefix: branch[2] }
}

export interface HarnSourcePr {
  number: number
  state: string
  base: { ref: string }
  head: { sha: string; repo: { full_name: string } }
}

/** A green PR check is provisional; merge-group and main still require ancestry. */
export function validatePremergePair(
  revision: string,
  eventPr: PairPr,
  currentPr: PairPr,
  harnPr: HarnSourcePr,
  pair: PremergePairIdentity,
  trustedAuthors: readonly string[],
  repository: string,
): string | null {
  if (!/^[0-9a-f]{40}$/.test(revision) ||
      (pair.kind === "canary" ? !revision.startsWith(pair.revisionPrefix) : pair.revision !== revision)) {
    return "Burin PR pairing does not name this exact Harn revision"
  }
  if (pair.pullRequest !== harnPr.number) {
    return "Burin PR pairing does not name the read Harn PR"
  }
  if (currentPr.state !== "open" || currentPr.base.ref !== "main" ||
      currentPr.head.repo.full_name !== repository || currentPr.auto_merge !== null) {
    return "Burin PR is not an open, unarmed, same-repository adaptation"
  }
  if (pair.kind === "canary") {
    if (trustedAuthors.length === 0 || !trustedAuthors.includes(currentPr.user?.login)) {
      return "Burin canary PR is not release-bot authored"
    }
    if (!(currentPr.body ?? "").includes(`Target Harn source revision: \`${revision}\`.`)) {
      return "Burin bot PR does not name the exact Harn source revision"
    }
  } else if (typeof currentPr.user?.login !== "string" || currentPr.user.login.trim() === "" ||
      !["OWNER", "MEMBER", "COLLABORATOR"].includes(currentPr.author_association ?? "")) {
    return "Burin repair PR author is not an owner, member, or collaborator"
  }
  if (eventPr.number !== currentPr.number || eventPr.head.sha !== currentPr.head.sha ||
      eventPr.head.ref !== currentPr.head.ref ||
      eventPr.head.repo.full_name !== repository ||
      !/^[0-9a-f]{40}$/.test(currentPr.head.sha)) {
    return "Burin PR moved since this CI event"
  }
  if (harnPr.state !== "open" || harnPr.base.ref !== "main" ||
      harnPr.head.repo.full_name !== "burin-labs/harn" || harnPr.head.sha !== revision) {
    return "Harn PR is not an open same-repository main candidate at the pinned head"
  }
  return null
}
