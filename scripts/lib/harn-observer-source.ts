// Which Harn commit may supply the consumer-observer code a rehearsal runs.
//
// The observer runs from the Harn commit that produced its context, so a Harn
// change to the handshake can never be refused by an older pinned copy (Harn
// #10116 moved the context to v2 and the pin refused every release). That code
// runs with this repository's read token, so the commit must already be trusted
// by Harn's own release machinery: contained in Harn main, the head of the
// Harn release run that dispatched this rehearsal, or a Release PR head the
// release opener recorded as a `release-attempt/vX.Y.Z/<sha>` ref.
// Any other pull-request revision is never checked out: a pre-merge check from
// Harn's own (non-fork) CI runs the observer from current Harn main and
// consumes only that run's built CLI.
// A manual promotion uses its admitted policy head while retaining the older
// product source and archive-producing attempt as separate identities.

import { ACTIONS_ACTIVE_RUN_STATUSES } from "./github-actions-state.ts"

export const HARN_REPOSITORY = "burin-labs/harn"

const RELEASE_WORKFLOWS = new Set([
  ".github/workflows/build-release-binaries.yml",
  ".github/workflows/promote-release.yml",
  ".github/workflows/consumer-canary.yml",
])
const SHA = /^[0-9a-f]{40}$/
const RUN_ID = /^[1-9][0-9]*$/

export type ObserverIdentity = {
  sourceRevision: string, parentRunId: string, harnCliRun: string,
  parentHeadSha?: string, parentAttempt?: number,
}

export type HarnRun = {
  id?: unknown
  run_attempt?: unknown
  status?: unknown
  conclusion?: unknown
  head_sha?: unknown
  path?: unknown
  event?: unknown
  head_branch?: unknown
  head_repository?: { full_name?: unknown } | null
}

/** Reads of the producer before refusing: GitHub's run API can lag a rerun by seconds. */
export const PRODUCER_READS = 6
export const PRODUCER_READ_DELAY_MS = 5_000

function producerIsLive(run: HarnRun, request: { runId: string, attempt: string, sourceRevision: string }): boolean {
  return isTrustedReleaseRun(run, request.sourceRevision)
    && run.path === ".github/workflows/build-release-binaries.yml"
    && String(run.id) === request.runId && String(run.run_attempt) === request.attempt
    && (ACTIONS_ACTIVE_RUN_STATUSES as readonly unknown[]).includes(run.status) && run.conclusion === null
}

/** Archive rehearsal is an explicit projection of the admitted live observer. */
export async function admitRehearsalProducer(
  raw: string,
  request: { runId: string, attempt: string, sourceRevision: string, harnCliRun: string },
  reader: Pick<ObserverSourceReader, "run"> & {
    qualifyArchive?: (request: { sourceRevision: string, runId: string, attempt: number }) => Promise<{
      source_sha: string, producer_run: string, producer_attempt: number, verdict: string,
    }>
  },
  delayMs: number = PRODUCER_READ_DELAY_MS,
): Promise<{ runId: string, attempt: string } | null> {
  if (request.runId === "" && request.attempt === "") return null
  const context = JSON.parse(raw) as Record<string, unknown>
  if (request.runId !== context.parent_run_id && RUN_ID.test(request.runId) && RUN_ID.test(request.attempt)
    && context.parent_repository === HARN_REPOSITORY && context.source_revision === request.sourceRevision
    && request.harnCliRun === "" && typeof context.parent_run_id === "string"
    && RUN_ID.test(context.parent_run_id) && reader.qualifyArchive) {
    const parent = await reader.run(context.parent_run_id)
    if (!isTrustedReleaseRun(parent, String(context.parent_head_sha))
      || String(parent.id) !== context.parent_run_id || parent.run_attempt !== context.parent_run_attempt
      || parent.path !== ".github/workflows/promote-release.yml" || parent.event !== "workflow_dispatch"
      || parent.head_branch !== "main" || !(ACTIONS_ACTIVE_RUN_STATUSES as readonly unknown[]).includes(parent.status)
      || parent.conclusion !== null) throw new Error("archive recovery parent is not live and trusted")
    const proof = await reader.qualifyArchive({sourceRevision: request.sourceRevision,
      runId: request.runId, attempt: Number(request.attempt)})
    if (proof.verdict !== "pass" || proof.source_sha !== request.sourceRevision
      || proof.producer_run !== request.runId || proof.producer_attempt !== Number(request.attempt)) {
      throw new Error("archive recovery producer proof differs")
    }
    return {runId: request.runId, attempt: request.attempt}
  }
  if (!RUN_ID.test(request.runId) || !RUN_ID.test(request.attempt)
    || request.harnCliRun !== "" || context.parent_repository !== HARN_REPOSITORY
    || context.parent_run_id !== request.runId
    || context.parent_run_attempt !== Number(request.attempt)
    || context.source_revision !== request.sourceRevision
    || context.parent_head_sha !== request.sourceRevision) {
    throw new Error("archive rehearsal is not the exact observer producer")
  }
  let seen = ""
  for (let read = 1; read <= PRODUCER_READS; read++) {
    const run = await reader.run(request.runId, request.attempt)
    if (producerIsLive(run, request)) return { runId: request.runId, attempt: request.attempt }
    seen = `attempt=${String(run.run_attempt)} status=${String(run.status)} conclusion=${String(run.conclusion)}`
      + ` event=${String(run.event)} branch=${String(run.head_branch)} path=${String(run.path)}`
    if (read < PRODUCER_READS) await new Promise((resolve) => setTimeout(resolve, delayMs))
  }
  throw new Error(`archive rehearsal producer is not the live current attempt (wanted attempt=${request.attempt}`
    + ` not completed on ${request.sourceRevision}; read ${PRODUCER_READS} times, last saw ${seen})`)
}

export type ObserverSourceReader = {
  containedInMain(sha: string): Promise<boolean>
  mainHead(): Promise<string>
  /** One run, or one attempt of it when `attempt` is given. */
  run(id: string, attempt?: string): Promise<HarnRun>
  /** Whether `release-attempt/<tag>/<sha>` exists and names `sha`. */
  releaseAttempt(tag: string, sha: string): Promise<boolean>
}

export type ObserverSourceVerdict =
  | { admitted: true, sha: string, reason: "main" | "release_run" | "release_pull_request" | "pull_request_cli" | "promotion_policy" }
  | { admitted: false, reason: string }

/** Bind the second admission to the exact checkout selected by the first. */
export function checkedObserverPolicy(selected: string, checkout: string): string {
  if (!SHA.test(selected) || selected !== checkout) {
    throw new Error("observer policy checkout differs from its admitted commit")
  }
  return selected
}

/** Read only the fields the trust decision needs; the observer validates the rest. */
export function observerIdentity(raw: string, harnCliRun = ""): ObserverIdentity {
  const value: unknown = JSON.parse(raw)
  if (!value || typeof value !== "object") throw new Error("observer context is not an object")
  const { source_revision: sourceRevision, parent_run_id: parentRunId, parent_repository: parent } =
    value as Record<string, unknown>
  if (parent !== HARN_REPOSITORY) throw new Error("observer parent is not Harn")
  if (typeof sourceRevision !== "string" || !SHA.test(sourceRevision)) {
    throw new Error("observer source revision is not a full commit")
  }
  if (typeof parentRunId !== "string" || !RUN_ID.test(parentRunId)) {
    throw new Error("observer parent run is not a run id")
  }
  if (harnCliRun !== "" && !RUN_ID.test(harnCliRun)) throw new Error("harn_cli_run is not a run id")
  const parentHeadSha = (value as Record<string, unknown>).parent_head_sha
  const parentAttempt = (value as Record<string, unknown>).parent_run_attempt
  if (parentHeadSha !== undefined && (typeof parentHeadSha !== "string" || !SHA.test(parentHeadSha))) {
    throw new Error("observer parent head is not a full commit")
  }
  if (parentAttempt !== undefined && (typeof parentAttempt !== "number" || !Number.isSafeInteger(parentAttempt) || parentAttempt < 1)) {
    throw new Error("observer parent attempt is invalid")
  }
  return { sourceRevision, parentRunId, harnCliRun,
    ...(parentHeadSha === undefined ? {} : {parentHeadSha: parentHeadSha as string}),
    ...(parentAttempt === undefined ? {} : {parentAttempt: parentAttempt as number}),
  }
}

/** Harn's own pull-request CI that built the CLI this check consumes; never a fork. */
export function isTrustedPullRequestCliRun(run: HarnRun, identity: ObserverIdentity): boolean {
  return identity.harnCliRun !== ""
    && identity.harnCliRun === identity.parentRunId
    && run.head_repository?.full_name === HARN_REPOSITORY
    && run.path === ".github/workflows/ci.yml"
    && run.event === "pull_request"
}

/** A trusted release run: Harn's own release workflow, on main or its merge queue. */
export function isTrustedReleaseRun(run: HarnRun, sha: string): boolean {
  if (run.head_repository?.full_name !== HARN_REPOSITORY) return false
  if (typeof run.path !== "string" || !RELEASE_WORKFLOWS.has(run.path)) return false
  if (run.head_sha !== sha) return false
  const branch = typeof run.head_branch === "string" ? run.head_branch : ""
  switch (run.event) {
    case "merge_group":
      return branch.startsWith("gh-readonly-queue/main/")
    case "push":
    case "workflow_dispatch":
    case "schedule":
      return branch === "main"
    default:
      return false
  }
}

const RELEASE_BRANCH = /^release-attempt\/(v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))\/([0-9a-f]{40})$/

/** The Release PR's own exact-head candidate build: the tag it releases, or "". */
export function releasePullRequestTag(run: HarnRun, sha: string): string {
  if (run.head_repository?.full_name !== HARN_REPOSITORY) return ""
  if (run.path !== ".github/workflows/build-release-binaries.yml") return ""
  if (run.event !== "pull_request" || run.head_sha !== sha) return ""
  const branch = typeof run.head_branch === "string" ? run.head_branch : ""
  const match = RELEASE_BRANCH.exec(branch)
  return match !== null && match[5] === sha ? match[1] : ""
}

export async function admitObserverSource(
  identity: ObserverIdentity,
  reader: ObserverSourceReader,
  checkedOutPolicy?: string,
): Promise<ObserverSourceVerdict> {
  const sha = identity.sourceRevision
  if (identity.parentHeadSha && identity.parentHeadSha !== sha) {
    const parent = await reader.run(identity.parentRunId)
    if (parent.path === ".github/workflows/promote-release.yml") {
      if (!isTrustedReleaseRun(parent, identity.parentHeadSha) || String(parent.id) !== identity.parentRunId
        || parent.run_attempt !== identity.parentAttempt || parent.event !== "workflow_dispatch"
        || parent.head_branch !== "main" || !await reader.containedInMain(sha)
        || !await reader.containedInMain(identity.parentHeadSha)) {
        return {admitted: false, reason: "promotion_policy_untrusted"}
      }
      return {admitted: true, sha: identity.parentHeadSha, reason: "promotion_policy"}
    }
  }
  if (await reader.containedInMain(sha)) return { admitted: true, sha, reason: "main" }
  const run = await reader.run(identity.parentRunId)
  if (isTrustedReleaseRun(run, sha)) return { admitted: true, sha, reason: "release_run" }
  const tag = releasePullRequestTag(run, sha)
  if (tag !== "" && await reader.releaseAttempt(tag, sha)) {
    return { admitted: true, sha, reason: "release_pull_request" }
  }
  if (isTrustedPullRequestCliRun(run, identity)) {
    const head = checkedOutPolicy ?? await reader.mainHead()
    if (!SHA.test(head)) return { admitted: false, reason: "main_unreadable" }
    if (checkedOutPolicy !== undefined && !await reader.containedInMain(head)) {
      return { admitted: false, reason: "checked_out_policy_untrusted" }
    }
    return { admitted: true, sha: head, reason: "pull_request_cli" }
  }
  return { admitted: false, reason: "source_not_trusted" }
}
