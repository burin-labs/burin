#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Unit tests for the shared harn-crate pin parser (lib/harn-crate-pins.ts).
//
// These lock in the behavior that motivated consolidating three divergent
// regexes into one module: the parser MUST find a `tag`/`rev` pin regardless of
// where it sits in the inline table, MUST surface `rev =` prerelease pins, and
// MUST ignore commented doc-template lines. A previous tag-adjacency-only regex
// (then duplicated in the catalog rate-limit gate) failed all three and so
// silently passed an engine pinned to a different harn than `.harn-version`.

import assert from "node:assert/strict"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

import {
  extractHarnCratePin,
  findHarnCratePinFiles,
  isHarnCrateGitLine,
  isHarnPinCommentLine,
  readHarnCratePinLines,
} from "../lib/harn-crate-pins.ts"

let failures = 0
function check(name: string, fn: () => void): void {
  try {
    fn()
    console.log(`  ok  ${name}`)
  } catch (err) {
    failures += 1
    console.error(`FAIL  ${name}`)
    console.error(err instanceof Error ? err.message : String(err))
  }
}

// --- single-line pin extraction ------------------------------------------

check("extracts a tag pin immediately after the git url", () => {
  const line = 'harn-serve = { git = "https://github.com/burin-labs/harn", tag = "v0.8.144" }'
  assert.deepEqual(extractHarnCratePin(line), { kind: "tag", value: "v0.8.144" })
})

check("extracts a tag pin placed AFTER features (regression: adjacency)", () => {
  // The old `harn"\s*,\s*tag` regex required `tag` to sit immediately after the
  // url and returned null here, so the drift guard passed even on a wrong tag.
  const line =
    'harn-serve = { git = "https://github.com/burin-labs/harn", features = ["hostlib"], tag = "v0.8.99" }'
  assert.deepEqual(extractHarnCratePin(line), { kind: "tag", value: "v0.8.99" })
})

check("extracts a rev pin (regression: rev pins were ignored)", () => {
  const sha = "0123456789abcdef0123456789abcdef01234567"
  const line = `harn-vm = { git = "https://github.com/burin-labs/harn.git", rev = "${sha}" }`
  assert.deepEqual(extractHarnCratePin(line), { kind: "rev", value: sha })
})

check("returns null for a harn line with no tag/rev pin", () => {
  const line = 'harn-vm = { git = "https://github.com/burin-labs/harn", branch = "main" }'
  assert.equal(extractHarnCratePin(line), null)
})

check("accepts both harn and harn.git url forms", () => {
  const a = 'harn-vm = { git = "https://github.com/burin-labs/harn", tag = "v1.2.3" }'
  const b = 'harn-vm = { git = "https://github.com/burin-labs/harn.git", tag = "v1.2.3" }'
  assert(isHarnCrateGitLine(a))
  assert(isHarnCrateGitLine(b))
})

// --- comment / non-pin classification ------------------------------------

check("treats commented doc-template lines as comments, not pins", () => {
  const line =
    '#       harn-serve = { git = "https://github.com/burin-labs/harn", tag = "<.harn-version>" }'
  assert(isHarnPinCommentLine(line))
  assert.equal(isHarnCrateGitLine(line), false)
})

check("ignores unrelated dependency lines", () => {
  const line = 'serde = { version = "1", features = ["derive"] }'
  assert.equal(isHarnCrateGitLine(line), false)
})

// --- whole-file parsing ---------------------------------------------------

check("readHarnCratePinLines parses a mixed Cargo.toml body in file order", () => {
  const cargo = [
    "[dependencies]",
    '#       harn-serve = { git = "https://github.com/burin-labs/harn", tag = "<.harn-version>" }',
    'harn-serve = { git = "https://github.com/burin-labs/harn", tag = "v0.8.144", features = ["hostlib"] }',
    'serde = { version = "1" }',
    'harn-hostlib = { git = "https://github.com/burin-labs/harn", features = ["x"], tag = "v0.8.144" }',
    'harn-vm = { git = "https://github.com/burin-labs/harn.git", rev = "00112233445566778899aabbccddeeff00112233" }',
    'harn-guard = { git = "https://github.com/burin-labs/harn", branch = "main" }',
  ].join("\n")

  const pins = readHarnCratePinLines(cargo)
  assert.deepEqual(
    pins.map((p) => ({ crate: p.crate, pin: p.pin })),
    [
      { crate: "harn-serve", pin: { kind: "tag", value: "v0.8.144" } },
      { crate: "harn-hostlib", pin: { kind: "tag", value: "v0.8.144" } },
      { crate: "harn-vm", pin: { kind: "rev", value: "00112233445566778899aabbccddeeff00112233" } },
      { crate: "harn-guard", pin: null },
    ],
  )
  // 1-based line numbers point back into the file.
  assert.equal(pins[0].lineNo, 3)
})

// --- drift-guard semantics the rate-limit check relies on -----------------

check("a rev pin and a reordered wrong tag both register as drift vs a target", () => {
  const target = "v0.8.144"
  const cargo = [
    'harn-serve = { git = "https://github.com/burin-labs/harn", features = ["hostlib"], tag = "v0.8.99" }',
    'harn-vm = { git = "https://github.com/burin-labs/harn.git", rev = "00112233445566778899aabbccddeeff00112233" }',
  ].join("\n")

  const drift = readHarnCratePinLines(cargo).filter(
    ({ pin }) => pin === null || pin.kind !== "tag" || pin.value !== target,
  )
  // Both lines must be flagged; the old guard flagged neither.
  assert.equal(drift.length, 2)
})

check("findHarnCratePinFiles discovers active pins across the TUI workspace", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "harn-pin-files-test-"))
  try {
    const engineDir = path.join(root, "crates", "burin-tui", "engine")
    const utilDir = path.join(root, "crates", "burin-tui", "util")
    const appDir = path.join(root, "crates", "burin-tui", "app")
    fs.mkdirSync(engineDir, { recursive: true })
    fs.mkdirSync(utilDir, { recursive: true })
    fs.mkdirSync(appDir, { recursive: true })
    fs.writeFileSync(
      path.join(engineDir, "Cargo.toml"),
      'harn-vm = { git = "https://github.com/burin-labs/harn", tag = "v1.2.3" }\n',
    )
    fs.writeFileSync(
      path.join(utilDir, "Cargo.toml"),
      'harn-secret-catalog = { git = "https://github.com/burin-labs/harn", tag = "v1.2.3" }\n',
    )
    fs.writeFileSync(path.join(appDir, "Cargo.toml"), 'serde = { version = "1" }\n')

    const files = findHarnCratePinFiles(root)
    assert.deepEqual(
      files.map((file) => ({
        relativePath: file.relativePath,
        crates: file.pins.map((pin) => pin.crate),
      })),
      [
        {
          relativePath: "crates/burin-tui/engine/Cargo.toml",
          crates: ["harn-vm"],
        },
        {
          relativePath: "crates/burin-tui/util/Cargo.toml",
          crates: ["harn-secret-catalog"],
        },
      ],
    )
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})

if (failures > 0) {
  console.error(`\ntest-harn-crate-pins: ${failures} test(s) failed`)
  process.exit(1)
}
console.log("\ntest-harn-crate-pins: all tests passed")
