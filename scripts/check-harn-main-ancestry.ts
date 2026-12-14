#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import { spawnSync } from "node:child_process"
import fs from "node:fs"
import {dirname, resolve} from "node:path"
import {fileURLToPath} from "node:url"

import { tagIsAncestor } from "./lib/harn-track-selection.ts"
import fleetProjections from "./config/fleet-owned-projections.json" with { type: "json" }
import { readPremergePair, validatePremergePair, type HarnSourcePr, type PairPr } from "./lib/harn-premerge-pair.ts"
import {loadRuntimePinAdmission, type RuntimePinAdmission} from "./lib/runtime-pin-admission.ts"

function api<T>(endpoint: string, fields?: string): T {
  const args = ["api", endpoint]
  if (fields) args.push("--jq", fields)
  const result = spawnSync("gh", args, { encoding: "utf8" })
  if (result.error || result.status !== 0) {
    throw new Error(`could not read ${endpoint}: ${result.stderr || result.error}`)
  }
  return JSON.parse(result.stdout) as T
}

// No .harn-revision is a tag-only pin: `.harn-version` names a published tag
// and no Harn main commit is claimed, so there is no ancestry to prove. A
// present but empty or malformed file still fails below.
if (!fs.existsSync(".harn-revision")) {
  console.log("Harn revision: tag-only pin; no .harn-revision is committed, so no Harn main ancestry is claimed")
  process.exit(0)
}
const revision = fs.readFileSync(".harn-revision", "utf8").trim()
if (!/^[0-9a-f]{40}$/.test(revision)) {
  throw new Error(".harn-revision must name one full lowercase Harn commit")
}
const ref = process.env.GITHUB_REF ?? ""
const validatesMain = process.env.GITHUB_EVENT_NAME === "merge_group" ||
  ref === "refs/heads/main" ||
  ref.startsWith("refs/heads/ci-checkpoint/") ||
  ref.startsWith("refs/heads/ci-bisect/")
if (validatesMain) {
  const root = resolve(dirname(fileURLToPath(import.meta.url)), "..")
  let admission: RuntimePinAdmission
  try {
    admission = loadRuntimePinAdmission(root, {
      pin: {version: null, source_revision_present: true}, runtime: null,
    })
  } catch (error) {
    throw new Error(`Released Harn pin admission evidence is unavailable; a released pin is required: ${String(error)}`)
  }
  if (!admission.admitted) throw new Error(admission.reason)
}

const relation = api<{ status: string; ahead_by: number }>(
  `repos/burin-labs/harn/compare/${revision}...main`,
  "{status,ahead_by}",
)
if (tagIsAncestor(relation)) {
  console.log(`Harn revision ${revision} is on main, ${relation.ahead_by} commit(s) behind`)
} else {
  // A paired repair must compile against an unmerged Harn PR head. Admit that
  // state only on an attributed paired Burin PR, at this exact event head. Merge-group
  // and main remain strict, so a provisional green PR cannot land early.
  // The repository running this check is the one whose PR pairs with Harn.
  const repository = process.env.GITHUB_REPOSITORY
  const eventPath = process.env.GITHUB_EVENT_PATH
  if (process.env.GITHUB_EVENT_NAME !== "pull_request" ||
      !repository || !eventPath) {
    throw new Error(`.harn-revision ${revision} is not an ancestor of Harn main (${relation.status})`)
  }
  const event = JSON.parse(fs.readFileSync(eventPath, "utf8")) as { pull_request?: PairPr }
  const eventPr = event.pull_request
  if (!eventPr || !Number.isSafeInteger(eventPr.number) || eventPr.number < 1) {
    throw new Error("pull request event has no exact pairing identity")
  }
  const currentPr = api<PairPr>(`repos/${repository}/pulls/${eventPr.number}`)
  const pair = readPremergePair(currentPr)
  if ("reason" in pair) throw new Error(`premerge Harn pair refused: ${pair.reason}`)
  const harnPr = api<HarnSourcePr>(`repos/burin-labs/harn/pulls/${pair.pullRequest}`)
  const reason = validatePremergePair(
    revision, eventPr, currentPr, harnPr, pair, fleetProjections.projectionAuthors, repository,
  )
  if (reason) throw new Error(`premerge Harn pair refused: ${reason}`)
  console.log(`Harn revision ${revision} is provisional on paired PR #${eventPr.number}; return to a released tag before merging`)
}
