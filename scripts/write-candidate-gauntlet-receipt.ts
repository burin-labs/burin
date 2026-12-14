#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Writes the first-run gauntlet leg's receipt for a Harn candidate. Run by
// `harn-repin-rehearsal.yml` after the current gauntlet invocation completed.
// A measured required-stage failure remains negative evidence; setup and
// incomplete or mismatched producer evidence cannot supply a receipt.
//
// The receipt's revision is read off the bundle `fetch-harn` built, and the
// bundle is tied to the gauntlet's run by the digest of the binary the
// gauntlet says it executed. See `gauntletReceipt` for why the dispatch input
// is not simply echoed.
//
// The tie is a digest, not a path, because the gauntlet never executes the
// bundle directory itself: SwiftPM copies it into the build's resource bundle
// (on Linux `.build/<triple>/debug/burin_BurinCore.resources/bin/harn`) and
// the host resolves that copy. `--bundle-dir` names the directory `fetch-harn`
// wrote, which alone carries the `.harn-source-revision` marker.
//
// Usage:
//   node scripts/write-candidate-gauntlet-receipt.ts \
//     --report .build/first-run-gauntlet.json \
//     --producer-receipt <current-invocation>/producer.json \
//     --bundle-dir Sources/BurinCore/Resources/bin
//
// Prints the receipt JSON on stdout; exits 1 with a named cause otherwise.

import fs from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

import { candidateGauntletReceipt } from "./check-first-run-gauntlet.ts"

function option(argv: string[], name: string): string {
  const at = argv.indexOf(name)
  const value = at === -1 ? undefined : argv[at + 1]
  if (value === undefined || value === "") throw new Error(`${name} is required`)
  return value
}

function main(argv: string[]): number {
  try {
    const receipt = candidateGauntletReceipt(option(argv, "--report"),
      option(argv, "--producer-receipt"), option(argv, "--bundle-dir"))
    process.stderr.write(
      `The gauntlet reached the candidate bundle built from ${receipt.revision}; ` +
        `${receipt.testsRun} stages executed, ${receipt.observation?.outcome}.\n`,
    )
    process.stdout.write(`${JSON.stringify(receipt)}\n`)
    return 0
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    process.stderr.write(`::error::No first-run gauntlet receipt: ${message}\n`)
    return 1
  }
}

if (process.argv[1] !== undefined && fs.existsSync(process.argv[1])) {
  const invoked = path.resolve(process.argv[1])
  if (invoked === path.resolve(fileURLToPath(import.meta.url))) {
    process.exitCode = main(process.argv.slice(2))
  }
}
