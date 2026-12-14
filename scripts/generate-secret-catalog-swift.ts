#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Vendors the high-precision half of the canonical Harn secret catalog into a
// generated Swift file so BurinCore's `CredentialSecretValueRedactor` shares one
// source of truth with the Harn runtime (`secret_scan`/redaction) and the Rust
// TUI redactor instead of hand-maintaining a parallel regex list that drifts and
// leaks real credentials.
//
// SOURCE: `crates/harn-secret-catalog/src/lib.rs` in `burin-labs/harn`, at the
// pin in `.harn-version` (or the exact `.harn-revision` commit). That crate is a
// pure, dependency-free DATA crate exactly so off-runtime consumers can compile
// its `SecretPatternSpec.regex` strings with their own regex engine. Only
// `PRECISION_HIGH` specs are emitted: they are self-identifying token shapes
// (provider prefix + charset + length, or a delimited key block) safe to match
// anywhere in free text. The `PRECISION_HEURISTIC` keyword/context detectors are
// excluded — the redactor's own assignment/authorization arms cover that ground
// with broader, host-local matching, mirroring the TUI consumer.
//
// Run `--check` to fail when the committed Swift file is stale for the pin.

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

import {
  fetchHarnRepoFile,
  guardSourceFetch,
  readPinnedHarnRef,
} from "./lib/harn-source-fetch.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const CATALOG_SOURCE_PATH = "crates/harn-secret-catalog/src/lib.rs"
const DESTINATION = path.join(
  ROOT_DIR,
  "Sources",
  "BurinCore",
  "Security",
  "CredentialSecretCatalog.generated.swift",
)
// A self-identifying-token catalog realistically carries more than a handful of
// detectors; a parse that yields fewer means the Rust struct layout changed and
// the extractor silently under-collected. Fail loudly instead of vendoring a
// catalog that quietly stopped redacting most token shapes.
const MIN_HIGH_PRECISION_SPECS = 10

interface CatalogSpec {
  detector: string
  regex: string
}

// Parse one Rust raw string literal (`r"..."`, `r#"..."#`, ...) starting at the
// `r`. Returns the inner text and the offset just past the closing delimiter.
// Parsing the delimiter explicitly (rather than a regex) is what makes this
// robust to the `"`, `#`, `{`, `}`, and `]` that appear inside the detector
// regexes themselves.
function parseRustRawString(source: string, start: number): { value: string; end: number } {
  if (source[start] !== "r") {
    throw new Error(`expected a Rust raw string at offset ${start}`)
  }
  let cursor = start + 1
  let hashes = 0
  while (source[cursor] === "#") {
    hashes += 1
    cursor += 1
  }
  if (source[cursor] !== '"') {
    throw new Error(`malformed raw string opener at offset ${start}`)
  }
  cursor += 1
  const bodyStart = cursor
  const closing = `"${"#".repeat(hashes)}`
  const closeIndex = source.indexOf(closing, bodyStart)
  if (closeIndex === -1) {
    throw new Error(`unterminated raw string at offset ${start}`)
  }
  return { value: source.slice(bodyStart, closeIndex), end: closeIndex + closing.length }
}

// Extract the `PRECISION_HIGH` specs from the catalog crate. `SecretPatternSpec`
// fields are declared in a fixed order (detector before regex before precision),
// so each `regex:` marks one spec: the detector is the nearest preceding
// `detector: "..."` and the precision the nearest following `precision:
// PRECISION_*`.
function parseHighPrecisionSpecs(source: string): CatalogSpec[] {
  const declIndex = source.indexOf("DEFAULT_SECRET_PATTERN_SPECS")
  if (declIndex === -1) {
    throw new Error(`could not find DEFAULT_SECRET_PATTERN_SPECS in ${CATALOG_SOURCE_PATH}`)
  }
  // The trailing `#[cfg(test)]` module references `spec.regex` (dotted, no
  // colon) and never a `regex:` field, so scanning to end-of-file is safe.
  const body = source.slice(declIndex)

  const specs: CatalogSpec[] = []
  const regexKey = /\bregex:\s*/g
  let match: RegExpExecArray | null
  while ((match = regexKey.exec(body)) !== null) {
    const rawStart = match.index + match[0].length
    const parsed = parseRustRawString(body, rawStart)

    const before = body.slice(0, match.index)
    const detectorMatches = [...before.matchAll(/\bdetector:\s*"([^"]*)"/g)]
    const detector = detectorMatches.at(-1)?.[1] ?? ""

    const after = body.slice(parsed.end)
    const precision = after.match(/\bprecision:\s*(PRECISION_[A-Z_]+)/)?.[1] ?? ""

    if (precision === "PRECISION_HIGH") {
      if (detector.length === 0) {
        throw new Error(`high-precision spec with regex ${parsed.value} has no detector id`)
      }
      specs.push({ detector, regex: parsed.value })
    }
    regexKey.lastIndex = parsed.end
  }

  if (specs.length < MIN_HIGH_PRECISION_SPECS) {
    throw new Error(
      `parsed only ${specs.length} high-precision secret specs from ${CATALOG_SOURCE_PATH} ` +
        `(expected at least ${MIN_HIGH_PRECISION_SPECS}); the Rust struct layout likely changed — ` +
        `update the extractor in scripts/generate-secret-catalog-swift.ts`,
    )
  }
  return specs
}

function renderSwift(specs: CatalogSpec[], harnRef: string): string {
  const lines: string[] = []
  lines.push(
    `// GENERATED by scripts/generate-secret-catalog-swift.ts from the pinned`,
    `// harn-secret-catalog crate (${CATALOG_SOURCE_PATH} @ ${harnRef}). Do not edit by hand.`,
    `//`,
    `// The single source of truth for high-precision, self-identifying secret`,
    `// token detectors, shared with the Harn runtime's secret_scan/redaction and`,
    `// the Rust TUI redactor. Regenerate with \`pnpm run codegen:secret-catalog\`.`,
    ``,
    `import Foundation`,
    ``,
    `public enum CredentialSecretCatalog {`,
    `    /// One canonical high-precision detector: its stable catalog id and the`,
    `    /// source-text regex, compiled by the consumer.`,
    `    public struct Pattern: Sendable {`,
    `        public let detector: String`,
    `        public let regex: String`,
    `    }`,
    ``,
    `    /// High-precision detectors in catalog order. Applied case-sensitively:`,
    `    /// prefixes like \`AKIA\`, \`eyJ\`, and \`AIza\` rely on case to stay`,
    `    /// high-precision, matching secret_scan and the TUI. Earlier patterns win`,
    `    /// when two would match the same substring.`,
    `    public static let highPrecisionPatterns: [Pattern] = [`,
  )
  for (const spec of specs) {
    // The regexes are emitted into a Swift `#"..."#` raw literal; a `"#` inside
    // one would close it early. No current high-precision detector contains
    // that sequence — guard so a future one fails the generator loudly instead
    // of silently corrupting the vendored Swift.
    if (spec.regex.includes('"#')) {
      throw new Error(
        `detector ${spec.detector} regex contains '"#', which breaks the Swift raw-string ` +
          `delimiter; widen the delimiter in renderSwift()`,
      )
    }
    lines.push(`        Pattern(detector: "${spec.detector}", regex: #"${spec.regex}"#),`)
  }
  lines.push(`    ]`, `}`, ``)
  return lines.join("\n")
}

function main(): void {
  const checkOnly = process.argv.includes("--check")
  const harnRef = readPinnedHarnRef()
  const source = fetchHarnRepoFile(CATALOG_SOURCE_PATH, harnRef)
  if (process.argv.includes("--prefetch")) return
  const specs = parseHighPrecisionSpecs(source)
  const fresh = renderSwift(specs, harnRef)

  if (checkOnly) {
    const existing = fs.existsSync(DESTINATION) ? fs.readFileSync(DESTINATION, "utf8") : ""
    if (existing !== fresh) {
      process.stderr.write(
        `error: Sources/BurinCore/Security/CredentialSecretCatalog.generated.swift is stale ` +
          `for harn ${harnRef}.\n` +
          `hint: run \`pnpm run codegen:secret-catalog\`\n`,
      )
      process.exit(1)
    }
    process.stdout.write(`secret catalog Swift is in sync (harn ${harnRef})\n`)
    return
  }

  fs.mkdirSync(path.dirname(DESTINATION), { recursive: true })
  fs.writeFileSync(DESTINATION, fresh)
  process.stdout.write(
    `wrote Sources/BurinCore/Security/CredentialSecretCatalog.generated.swift ` +
      `(${specs.length} high-precision detectors, harn ${harnRef})\n`,
  )
}

guardSourceFetch(main)
