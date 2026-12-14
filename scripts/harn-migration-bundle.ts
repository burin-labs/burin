#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Writes the Harn migration bundle for a pin move. With no arguments the range
// is the pin committed at HEAD to the pin in the working tree, which is what a
// repin, a bump PR and its repair loop all mean by "old..new".
//
//   pnpm run harn:migration-bundle [-- --from <version>[@<sha>] --to <version>[@<sha>] --out <file|->]

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

import {
  HARN_MIGRATION_BUNDLE_FILE,
  buildHarnMigrationBundle,
  committedHarnPin,
  workingTreeHarnPin,
  type HarnPin,
} from "./lib/harn-migration-bundle.ts"
import { parseHarnVersion } from "./lib/harn-version.ts"

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")

function parsePin(value: string): HarnPin {
  const [versionText, revision] = value.split("@", 2)
  const version = parseHarnVersion(versionText)
  if (version === null || (revision !== undefined && !/^[0-9a-f]{40}$/.test(revision))) {
    throw new Error(`expected <version>[@<40-hex sha>], got '${value}'`)
  }
  return revision === undefined ? { version } : { version, revision }
}

function option(args: string[], name: string): string | undefined {
  const index = args.indexOf(name)
  return index === -1 ? undefined : args[index + 1]
}

try {
  const args = process.argv.slice(2).filter((arg) => arg !== "--")
  const fromArg = option(args, "--from")
  const toArg = option(args, "--to")
  const from = fromArg === undefined ? committedHarnPin(ROOT_DIR, "HEAD") : parsePin(fromArg)
  const to = toArg === undefined ? workingTreeHarnPin(ROOT_DIR) : parsePin(toArg)
  const bundle = buildHarnMigrationBundle({ from, to })
  const out = option(args, "--out") ?? path.join(ROOT_DIR, HARN_MIGRATION_BUNDLE_FILE)
  if (out === "-") {
    process.stdout.write(bundle)
  } else {
    fs.writeFileSync(out, bundle)
    process.stderr.write(`harn-migration-bundle: ${from.version.tag} -> ${to.version.tag} written to ${out}\n`)
  }
} catch (error) {
  process.stderr.write(`harn-migration-bundle: ${error instanceof Error ? error.message : String(error)}\n`)
  process.exit(1)
}
