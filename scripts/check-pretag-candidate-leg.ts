#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// The rehearsal verdict's candidate half. Run by `harn-repin-rehearsal.yml`.
//
// Reads the dispatch's candidate revision and, for every leg in
// `CANDIDATE_LEGS`, the leg's job result and the receipt it emitted as a job
// output. Refuses a candidate any leg did not actually prove. See
// scripts/lib/pretag-candidate-leg.ts for why the receipts exist at all:
// without them a skipped leg reports green.
//
// Usage (all via environment, because that is what a workflow can supply):
//   PRETAG_SOURCE_REVISION=<sha> \
//   PRETAG_LEG_RESULT=<success|failure|skipped|cancelled> \
//   PRETAG_LEG_RECEIPT='{"revision":"<sha>","suite":"harn-linked","testsRun":123,"observation":{"outcome":"passed","producerExitCode":0,"logExitCode":0}}' \
//   PRETAG_GAUNTLET_LEG_RESULT=<success|failure|skipped|cancelled> \
//   PRETAG_GAUNTLET_LEG_RECEIPT='{"revision":"<sha>","suite":"first-run-gauntlet","testsRun":5}' \
//     node scripts/check-pretag-candidate-leg.ts

import fs from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"
import { writeConsumerProductDecision } from "./lib/consumer-product-decision.ts"

import {
  CANDIDATE_LEGS,
  judgeCandidateLeg,
  parseCandidateLegReceipt,
} from "./lib/pretag-candidate-leg.ts"

function main(): number {
  const sourceRevision = process.env.PRETAG_SOURCE_REVISION ?? ""
  let refused = false
  let owed = 0
  let proven = 0
  const failedSuites: string[] = []
  for (const leg of CANDIDATE_LEGS) {
    const legResult = process.env[leg.resultEnv] ?? ""
    let receipt
    try {
      receipt = parseCandidateLegReceipt(process.env[leg.receiptEnv] ?? "")
    } catch (error) {
      // A malformed receipt is not a missing one, and must not be rounded down
      // to either "absent" or "fine". Name it and refuse.
      const message = error instanceof Error ? error.message : String(error)
      process.stderr.write(`::error::${leg.suite}: ${message}\n`)
      refused = true
      continue
    }

    const verdict = judgeCandidateLeg({ leg, sourceRevision, legResult, receipt })
    if (!verdict.owed) {
      process.stdout.write(
        `No candidate revision was rehearsed, so the ${leg.suite} leg was not owed.\n`,
      )
      continue
    }
    owed += 1

    // Report the shape even on success: "owed and proven" must read differently
    // from "not owed", or the two collapse into one green.
    process.stdout.write(
      `Candidate ${sourceRevision} ${leg.suite} leg: result=${legResult} ` +
        `receipt=${receipt === undefined ? "MISSING" : `${receipt.suite}@${receipt.revision} ` +
          `${leg.unit}=${receipt.testsRun}`}\n`,
    )
    if (verdict.errors.length === 0) {
      proven += 1
      process.stdout.write(`The candidate cleared this repository's ${leg.suite} suite.\n`)
      continue
    }
    for (const error of verdict.errors) process.stderr.write(`::error::${error}\n`)
    if (verdict.reachedFailure) failedSuites.push(leg.suite)
    refused = true
  }
  // Project only fully measured judgments. Unowed, skipped or unreported
  // checks cannot create either positive or negative product evidence.
  const output = process.env.PRODUCT_DECISION_FILE
  if (owed === CANDIDATE_LEGS.length && proven + failedSuites.length === owed && output) {
    writeConsumerProductDecision({
      source_revision: sourceRevision.trim().toLowerCase(), verdict: failedSuites.length === 0 ? "pass" : "fail",
      owed, proven, pending: 0, failed: failedSuites.length, failed_suites: failedSuites,
    }, output, process.env.GITHUB_OUTPUT)
  }
  return refused ? 1 : 0
}

if (process.argv[1] !== undefined && fs.existsSync(process.argv[1])) {
  const invoked = path.resolve(process.argv[1])
  if (invoked === path.resolve(fileURLToPath(import.meta.url))) {
    process.exitCode = main()
  }
}
