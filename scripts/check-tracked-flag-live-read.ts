#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Fails when a flag declared in `tracked_flags()` is never named by any live
// (non-test) code — an ORPHAN DECLARATION, the static half of the dead-wire
// class (#2183).
//
// Source of truth for the tracked set: scripts/lib/eval-flag-catalog.harn's
// `tracked_flags()` return list. A flag lands there so the eval harness folds it
// into per-run overlays and the reachability suite probes it. But adding the key
// to that list wires nothing on its own: the flag only does something once live
// code READS it (via a `*_flag_key()`/`*_flag()` accessor, a `const …_FLAG_KEY =
// "…"` module constant, or a direct `treatment_enabled("…")`/`feature_flag("…")`
// call). A key added to the list but never read is inert — armed in every eval
// vector, changing nothing.
//
// This gate asserts every tracked flag's literal appears in a NON-COMMENT code
// position in at least one non-test .harn file other than its own declaration.
// The check is deliberately convention-AGNOSTIC: it does not enumerate the read
// idioms (there are three accessor spellings across two layers — pipelines/**
// for the live agent and scripts/run-eval.harn for the eval orchestration — and
// that set drifts). It asks only the durable question "does live code name this
// flag at all," so a new read spelling never silently disarms the gate.
//
// SCOPE / LIMITATION (documented so no one over-trusts it): this proves
// INTEGRATION (the flag is named in live code), NOT runtime reachability — a
// read sitting on a dead branch would still pass. The behavioral probes in
// Sources/BurinCore/Resources/pipeline-tests/tests/test_tracked_flag_reachability.harn
// carry the stronger "flipping it changes observable output on the live path"
// guarantee. This gate is the cheap, all-flags floor beneath them.

import { readdirSync, readFileSync, lstatSync } from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

import {
  gateInputDirs,
  gateReadFile,
  gateReadRoots,
  gateReadsName,
  requireEvidence,
} from "./lib/gate-evidence.ts"
import { stripComments as stripCommentsWithDialect } from "./lib/strip-comments.ts"
import { loadEvalFlagCatalog } from "./lib/eval-flag-catalog.ts"

const GATE = "check-tracked-flag-live-read"
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const INCLUDE_DIRS = gateReadRoots(GATE)
const SKIP_DIRS = new Set([".build", "node_modules", "dist", ".git", ".harn-tmp"])
const TEST_DIRS = new Set(["tests", "pipeline-tests"])

// The file that DECLARES the tracked set (and the sibling base/frontier lists):
// a flag appearing here is a declaration, not a read, so it never counts as
// wiring.
const CATALOG_REL = gateReadFile(GATE, "trackedFlagCatalog")

/** A .harn file is "test code" — not live wiring — if it lives under a test
 *  tree or is a `test_*`/`*_test_helpers` file. Flags named only in tests are
 *  probed, not wired. */
function isTestFile(repoRel: string): boolean {
  const segments = repoRel.split("/")
  if (segments.some((s) => TEST_DIRS.has(s))) return true
  const base = segments[segments.length - 1]
  return base.startsWith("test_") || base.includes("_test_helpers")
}

function toRepoPath(absolutePath: string): string {
  return path.relative(ROOT, absolutePath).split(path.sep).join("/")
}

/**
 * Strip `//` line comments and block comments, string-aware so a `//` or `/*`
 * inside a string literal (a URL, a glob) is never mistaken for a comment.
 *
 * A thin adapter over `scripts/lib/strip-comments.ts`, which owns the lexer.
 * This file and check-host-alias-fold.ts each grew their own copy of it before
 * a third caller needed the same thing; one owner is what keeps two gates from
 * disagreeing about what a string literal is.
 */
function stripComments(src: string): string {
  return stripCommentsWithDialect(src, "slash")
}

function listLiveHarnFiles(): string[] {
  const files: string[] = []
  const absoluteDirs = gateInputDirs(ROOT, GATE)
  function visit(root: string, dir: string): void {
    for (const name of readdirSync(dir).sort()) {
      const abs = path.join(dir, name)
      // Prune excluded trees before stat: concurrent test teardown can remove
      // a scratch directory between enumeration and inspection.
      if (SKIP_DIRS.has(name) || TEST_DIRS.has(name)) continue
      const stat = lstatSync(abs)
      if (stat.isSymbolicLink()) continue
      if (stat.isDirectory()) {
        if (!SKIP_DIRS.has(name)) visit(root, abs)
        continue
      }
      if (!stat.isFile() || !gateReadsName(GATE, root, name)) continue
      const rel = toRepoPath(abs)
      if (rel === CATALOG_REL) continue
      if (isTestFile(rel)) continue
      files.push(abs)
    }
  }
  for (const [index, dir] of absoluteDirs.entries()) visit(INCLUDE_DIRS[index], dir)
  requireEvidence(files.length, GATE, `live .harn files under ${INCLUDE_DIRS.join(", ")}`)
  return files.sort()
}

/** The tracked flags whose literal appears in NO code position of any live
 *  file — the orphan declarations. Pure over its inputs so tests can assert the
 *  committed tree is clean without spawning the CLI. */
function findOrphanFlags(tracked: string[], files: string[]): string[] {
  const wired = new Set<string>()
  const needle = new Map(tracked.map((f) => [f, `"${f}"`] as const))
  for (const file of files) {
    const code = stripComments(readFileSync(file, "utf8"))
    for (const flag of tracked) {
      if (wired.has(flag)) continue
      if (code.includes(needle.get(flag)!)) wired.add(flag)
    }
  }
  return tracked.filter((f) => !wired.has(f))
}

function main(): void {
  const tracked = loadEvalFlagCatalog().flags
  const files = listLiveHarnFiles()
  const orphans = findOrphanFlags(tracked, files)
  if (orphans.length === 0) {
    console.log(
      `${GATE}: OK — all ${tracked.length} tracked flags are named by live (non-test) code.`,
    )
    return
  }
  console.error(
    `${GATE}: ORPHAN DECLARATION — these flags are in tracked_flags() but no live\n` +
      "  (non-test) code names their literal, so they are armed in every eval vector yet\n" +
      "  wire nothing (dead-wire class #2183). Either add a live read (an accessor /\n" +
      "  `const …_FLAG_KEY = \"…\"` / `treatment_enabled(\"…\")`) or remove the key from\n" +
      `  ${CATALOG_REL}::tracked_flags():\n`,
  )
  for (const flag of orphans) console.error(`    ${flag}`)
  process.exit(1)
}

// Run as a CLI; importing the module (for tests) must not execute the gate.
if (import.meta.url === `file://${process.argv[1]}`) {
  main()
}

export { stripComments, isTestFile, listLiveHarnFiles, findOrphanFlags }
