#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Print which Harn every crate in this build resolves from, and refuse a graph
// that is split across more than one.
//
// `check-harn-crate-pin.ts` reads the committed pins and the lockfile, which is
// what a repository gate needs. This reads Cargo's resolution instead, so it
// also sees a `paths` override, the one redirect that leaves no trace in the
// lock and the mechanism behind a build that once redirected a single crate
// while claiming the whole runtime had moved.
//
//   pnpm run check:harn-source-census
//   BURIN_HARN_SOURCE_ROOT=/path/to/harn pnpm run check:harn-source-census

import path from "node:path"
import { fileURLToPath } from "node:url"

import { censusHarnSources, formatHarnSourceCensus } from "./lib/harn-source-census.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const MANIFEST_DIR = path.join(ROOT_DIR, "crates", "burin-tui")

const sourceRoot = process.env.BURIN_HARN_SOURCE_ROOT?.trim()

let census
try {
  census = censusHarnSources({
    rootDir: ROOT_DIR,
    manifestDir: MANIFEST_DIR,
    sourceRoot: sourceRoot && sourceRoot.length > 0 ? sourceRoot : undefined,
  })
} catch (error) {
  console.error(
    `check-harn-source-census: could not measure this build's Harn sources.\n  ${
      error instanceof Error ? error.message : String(error)
    }`,
  )
  process.exit(1)
}

const rendered = formatHarnSourceCensus(census)

if (census.coherent) {
  console.log(`check-harn-source-census: OK — ${rendered}`)
  process.exit(0)
}

console.error(
  "check-harn-source-census: this build resolves Harn from more than one source.\n" +
    "  Every Harn package must come from the one source that carries the runtime. Setting\n" +
    "  BURIN_HARN_SOURCE_ROOT alone does not move the graph: repin to the checkout's pushed\n" +
    "  commit, which rewrites every crate pin.\n" +
    `  ${rendered.split("\n").join("\n  ")}\n` +
    "  Fix: node scripts/repin-harn.ts <version> --source-revision <commit> --skip-verify",
)
process.exit(1)
