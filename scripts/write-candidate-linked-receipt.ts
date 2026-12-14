#!/usr/bin/env -S node --experimental-strip-types --no-warnings
import fs from "node:fs"
import path from "node:path"
import process from "node:process"
import { linkedSuiteReceipt } from "./lib/pretag-candidate-leg.ts"

try {
  const directory = process.env.CANDIDATE_LINKED_RECEIPT_DIR
  if (!directory) throw new Error("CANDIDATE_LINKED_RECEIPT_DIR is required")
  const read = (name: string): string => {
    const file = path.join(directory, name)
    return fs.existsSync(file) ? fs.readFileSync(file, "utf8") : ""
  }
  const receipt = linkedSuiteReceipt({
    revision: process.env.REVISION ?? "",
    stepResult: process.env.SUITE_RESULT ?? "",
    producerText: read("candidate-harn-linked-producer.json"),
    logText: read("candidate-harn-linked.log"),
    optionalLiveProbesUnmeasured: JSON.parse(process.env.OPTIONAL_LIVE_PROBES_UNMEASURED ?? ""),
  })
  const text = JSON.stringify(receipt)
  fs.mkdirSync(directory, { recursive: true })
  fs.writeFileSync(path.join(directory, "candidate-harn-linked-receipt.json"), `${text}\n`)
  process.stdout.write(`${text}\n`)
} catch (error) {
  process.stderr.write(`::error::No linked candidate receipt: ${error instanceof Error ? error.message : String(error)}\n`)
  process.exitCode = 1
}
