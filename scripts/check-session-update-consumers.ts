#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Protocol-drift gate for Harn's typed `session/update` payloads.
//
// Harn owns the set of session-update extensions and generates a typed union
// for each host language. Burin has one consumer table per surface — the Rust
// `HARN_TYPED_SESSION_UPDATE_KINDS` and the Swift `HarnSessionUpdatePayload
// .kind(of:)` switch — and both must name exactly the kinds the generated
// unions carry. A kind Harn adds therefore cannot reach the product as an
// untyped update: this gate goes red, and the exhaustive match/switch behind
// each table stops compiling.
//
// This is the structural half of the gate. The behavioural half lives in
// `crates/burin-tui/protocol/tests/typed_session_updates.rs` and
// `Tests/BurinCoreTests/TypedSessionUpdateTests.swift`, which prove every
// required identity field survives the decode. Neither half substitutes for
// the other: this one would pass with every field silently dropped, and those
// would pass with a whole kind missing from both surfaces at once.

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"

import { gateReadsName, requireEvidence } from "./lib/gate-evidence.ts"
import {
  SESSION_UPDATE_GATE, sessionUpdateFiles, swiftTranscriptDir,
  generatedRustKinds, generatedSwiftKinds, readSessionSource,
  rustConsumerKinds, swiftConsumerKinds,
} from "./lib/session-update-contract.ts"
import { stripComments } from "./lib/strip-comments.ts"
import {
  CANDIDATE_REPAIR_ENV, CANDIDATE_REPAIR_MARKER, readCandidateRepairReceipt,
} from "./lib/candidate-session-update-repair.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")

// Every path this gate opens is declared in `scripts/config/gate-read-scope.json`
// under this key, which is what lets CI prove the job running it is triggered
// by the files it reads.
const GATE = SESSION_UPDATE_GATE
const SESSION_UPDATE_FILES = sessionUpdateFiles()
const SWIFT_TRANSCRIPT_DIR = swiftTranscriptDir()
const SWIFT_HANDOFF = SESSION_UPDATE_FILES.swiftHandoff
const RUST_PROJECTION = SESSION_UPDATE_FILES.rustProjection
const read = readSessionSource

/**
 * Renderers consume the generated payload, not its wire namespace. Walk the
 * Swift transcript directory so a new helper cannot escape the rule by moving
 * the lookup out of the router. Handoff and the Rust event projection live in
 * their own modules and are declared by role in the same read-scope registry.
 * Core ACP chunks and unmodeled channel/drain receipts retain their own decoder
 * seams; this rule covers the projections of Harn's advertised typed updates.
 */
function projectionFiles(root: string): string[] {
  const files: string[] = []
  function walk(relative: string): void {
    for (const entry of fs.readdirSync(path.join(root, relative), { withFileTypes: true })) {
      const file = path.posix.join(relative, entry.name)
      if (entry.isDirectory()) walk(file)
      else if (entry.isFile() && gateReadsName(GATE, SWIFT_TRANSCRIPT_DIR, entry.name)) files.push(file)
    }
  }
  walk(SWIFT_TRANSCRIPT_DIR)
  requireEvidence(files.length, GATE, "Swift transcript projection files")
  return [...files, SWIFT_HANDOFF, RUST_PROJECTION].sort()
}

function rawMetadataReads(root: string, files: string[]): string[] {
  const failures: string[] = []
  for (const file of files) {
    const source = stripComments(read(root, file), "slash")
    // A lookup of the namespace itself is forbidden, including a split lookup
    // that reads `harn` on the next line. Both host languages use these access
    // forms; comments about the protocol are not reads.
    const accesses = /\[\s*"_meta"\s*\]|\.get\s*\(\s*"_meta"\s*\)|\.pointer\s*\(\s*"\/_meta(?:\/[^"\n]*)?"\s*\)/g
    for (const match of source.matchAll(accesses)) {
      const line = source.slice(0, match.index).split("\n").length
      failures.push(`${file}:${line} reads raw session-update metadata; pass the generated typed payload from the decoder`)
    }
  }
  return failures
}

export function checkSessionUpdateConsumers(
  root: string = ROOT_DIR,
  candidateRevision?: string,
): {
  kinds: string[]
  projectionCount: number
  failures: string[]
  provisionalKinds: string[]
} {
  const surfaces: [string, string[]][] = [
    ["generated Rust union", generatedRustKinds(root)],
    ["generated Swift union", generatedSwiftKinds(root)],
    ["Rust consumer (HARN_TYPED_SESSION_UPDATE_KINDS)", rustConsumerKinds(root)],
    ["Swift consumer (HarnSessionUpdatePayload.kind(of:))", swiftConsumerKinds(root)],
  ]

  const [, reference] = surfaces[0]
  if (reference.length === 0) {
    throw new Error(
      "check-session-update-consumers: the generated Rust union named no session updates, " +
        "so every comparison below would pass vacuously",
    )
  }

  const failures: string[] = []
  for (const [label, kinds] of surfaces.slice(1)) {
    const missing = reference.filter((kind) => !kinds.includes(kind))
    const extra = kinds.filter((kind) => !reference.includes(kind))
    if (missing.length > 0) {
      failures.push(`${label} does not consume: ${missing.join(", ")}`)
    }
    if (extra.length > 0) {
      failures.push(`${label} names kinds Harn does not advertise: ${extra.join(", ")}`)
    }
  }

  const projections = projectionFiles(root)
  failures.push(...rawMetadataReads(root, projections))
  let provisionalKinds: string[] = []
  const repairFiles = [SESSION_UPDATE_FILES.rustConsumer, SESSION_UPDATE_FILES.swiftConsumer,
    SESSION_UPDATE_FILES.swiftHost, SESSION_UPDATE_FILES.swiftRouter]
  if (repairFiles.some((file) => read(root, file).includes(CANDIDATE_REPAIR_MARKER))) {
    try {
      if (!candidateRevision) throw new Error("no candidate revision was supplied")
      provisionalKinds = readCandidateRepairReceipt(root, candidateRevision).kinds
    } catch (error) {
      failures.push(`candidate session-update repair requires a matching candidate receipt: ${String(error)}`)
    }
  }
  return { kinds: reference, projectionCount: projections.length, failures, provisionalKinds }
}

function main(): void {
  const { kinds, projectionCount, failures, provisionalKinds } = checkSessionUpdateConsumers(ROOT_DIR, process.env[CANDIDATE_REPAIR_ENV])
  if (failures.length > 0) {
    process.stderr.write(
      `check-session-update-consumers: Harn's typed session updates and Burin's consumers disagree.\n` +
        failures.map((failure) => `  ${failure}\n`).join("") +
        `  Harn advertises ${kinds.length}: ${kinds.join(", ")}\n`,
    )
    process.exit(1)
  }

  const status = provisionalKinds.length
    ? `${kinds.length} typed session updates matched, provisional cases need real handling: ${provisionalKinds.join(", ")}`
    : `${kinds.length} typed session updates consumed on both surfaces`
  process.stdout.write(`check-session-update-consumers: ${status}; ${projectionCount} projection files checked, 0 raw metadata reads\n`)
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) main()
