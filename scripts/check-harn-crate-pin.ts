#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Verify every Harn crate pin and Cargo's resolved sources name the one bundled
// Harn release. The provider catalog crate is held to the same pin: it reads the
// artifact the pinned `harn` binary writes, and a crate that lags that binary
// refuses the artifact (#8902).

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

import { findHarnCratePinFiles } from "./lib/harn-crate-pins.ts"
import { inspectHarnCargoLock } from "./lib/harn-cargo-lock.ts"
import { inspectCommittedHarnPinSites } from "./lib/harn-repin-surfaces.ts"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const HARN_VERSION_PATH = path.join(ROOT_DIR, ".harn-version")
const HARN_REVISION_PATH = path.join(ROOT_DIR, ".harn-revision")
const CARGO_LOCK_PATH = path.join(ROOT_DIR, "crates", "burin-tui", "Cargo.lock")
const BUNDLED_SOURCE_REVISION_PATH = path.join(
  ROOT_DIR,
  "Sources",
  "BurinCore",
  "Resources",
  "bin",
  ".harn-source-revision",
)

const args = process.argv.slice(2)
const evalSourcePin = args.length === 1 && args[0] === "--eval-source-pin"
if (args.length > 0 && !evalSourcePin) {
  console.error(
    "check-harn-crate-pin: usage: check-harn-crate-pin.ts [--eval-source-pin]",
  )
  process.exit(1)
}

const expectedVersion = fs.readFileSync(HARN_VERSION_PATH, "utf8").trim()
if (expectedVersion.length === 0) {
  console.error(
    `check-harn-crate-pin: .harn-version is empty (${HARN_VERSION_PATH})`,
  )
  process.exit(1)
}

const expectedRevision = fs.existsSync(HARN_REVISION_PATH)
  ? fs.readFileSync(HARN_REVISION_PATH, "utf8").trim().toLowerCase()
  : ""
if (expectedRevision.length > 0 && !/^[0-9a-f]{40}$/.test(expectedRevision)) {
  console.error(
    `check-harn-crate-pin: .harn-revision must be one 40-character lowercase hex commit (${HARN_REVISION_PATH}); got ${expectedRevision}`,
  )
  process.exit(1)
}
if (evalSourcePin && expectedRevision.length === 0) {
  console.error(
    `check-harn-crate-pin: --eval-source-pin requires an exact .harn-revision (${HARN_REVISION_PATH})`,
  )
  process.exit(1)
}

// The release-info projection is checked before crate pins so a stale display
// version is named directly instead of surfacing as a crate mismatch.
const committedDrift = inspectCommittedHarnPinSites({ rootDir: ROOT_DIR })
if (committedDrift.length > 0) {
  console.error(
    "check-harn-crate-pin: the Harn pin sites in this commit disagree.\n" +
      "  Every site must name the same Harn:",
  )
  for (const { site, detail } of committedDrift) {
    console.error(`    ${site}: ${detail}`)
  }
  process.exit(1)
}

if (evalSourcePin) {
  if (!fs.existsSync(BUNDLED_SOURCE_REVISION_PATH)) {
    console.error(
      "check-harn-crate-pin: --eval-source-pin cannot prove the bundled Harn source; " +
        `missing ${BUNDLED_SOURCE_REVISION_PATH}`,
    )
    process.exit(1)
  }
  const bundledSourceRevision = fs
    .readFileSync(BUNDLED_SOURCE_REVISION_PATH, "utf8")
    .trim()
    .toLowerCase()
  if (bundledSourceRevision !== expectedRevision) {
    console.error(
      "check-harn-crate-pin: bundled Harn source revision drifted from .harn-revision.\n" +
        `    ${BUNDLED_SOURCE_REVISION_PATH}: ${bundledSourceRevision || "<empty>"}\n` +
        `    ${HARN_REVISION_PATH}: ${expectedRevision}`,
    )
    process.exit(1)
  }
}

type PinKind = "tag" | "rev"
type PinMismatch = {
  relativePath: string
  lineNo: number
  crate: string
  foundKind: PinKind | "missing"
  foundPin: string
}

const expectedPinKind: PinKind = expectedRevision.length > 0 ? "rev" : "tag"
const expectedPin =
  expectedRevision.length > 0 ? expectedRevision : expectedVersion
const expectedSource =
  expectedPinKind === "rev"
    ? `.harn-revision (${expectedRevision})`
    : `.harn-version (${expectedVersion})`

// Pin shapes, file discovery, and the doc-template comment exclusion are
// handled by the shared parser in `lib/harn-crate-pins.ts`.
const mismatches: PinMismatch[] = []
let pinnedCount = 0

const pinFiles = findHarnCratePinFiles(ROOT_DIR)
for (const file of pinFiles) {
  for (const { lineNo, crate, pin } of file.pins) {
    if (pin === null) {
      mismatches.push({
        relativePath: file.relativePath,
        lineNo,
        crate,
        foundKind: "missing",
        foundPin: "",
      })
      continue
    }
    pinnedCount += 1
    const foundPin = pin.kind === "rev" ? pin.value.toLowerCase() : pin.value
    if (pin.kind !== expectedPinKind || foundPin !== expectedPin) {
      mismatches.push({
        relativePath: file.relativePath,
        lineNo,
        crate,
        foundKind: pin.kind,
        foundPin,
      })
    }
  }
}

if (pinnedCount === 0) {
  console.error(
    "check-harn-crate-pin: found NO active git-pinned harn crates under crates/burin-tui.\n" +
      '  Expected lines like: harn-serve = { git = ".../harn", tag = "vX.Y.Z" } or rev = "<sha>".\n' +
      "  The pin format or workspace layout changed — update lib/harn-crate-pins.ts so drift is still caught.",
  )
  process.exit(1)
}

if (mismatches.length > 0) {
  const fixPin = `${expectedPinKind} = "${expectedPin}"`
  console.error(
    `check-harn-crate-pin: in-process harn crate pins drift from ${expectedSource}.\n` +
      "  The Rust TUI/eval binary links these crates IN-PROCESS, so a stale tag means\n" +
      "  the eval agent runs an OLDER harn than .harn-version claims (meter-integrity bug).\n" +
      `  Fix: set ${fixPin} for these lines under crates/burin-tui, then rerun ` +
      "`pnpm run repin -- <version>`:",
  )
  for (const m of mismatches) {
    const found =
      m.foundKind === "missing"
        ? "no tag/rev pin"
        : `${m.foundKind} = "${m.foundPin}"`
    console.error(
      `    ${m.relativePath}:${m.lineNo}: ${m.crate} pinned at ${found} (expected ${fixPin})`,
    )
  }
  process.exit(1)
}

if (!fs.existsSync(CARGO_LOCK_PATH)) {
  console.error(
    `check-harn-crate-pin: Cargo resolver artifact is missing (${CARGO_LOCK_PATH}); ` +
      "cannot prove which Harn source the TUI/headless binaries will link.",
  )
  process.exit(1)
}

const lockInspection = inspectHarnCargoLock(
  fs.readFileSync(CARGO_LOCK_PATH, "utf8"),
  {
    kind: expectedPinKind,
    value: expectedPin,
  },
)
const runtimeCount = lockInspection.entries.filter(({ crate }) => crate === "harn-vm").length
if (runtimeCount !== 1) {
  console.error(
    `check-harn-crate-pin: Cargo.lock requires exactly one harn-vm; found ${runtimeCount}.`,
  )
  process.exit(1)
}

if (lockInspection.mismatches.length > 0) {
  console.error(
    `check-harn-crate-pin: Cargo.lock does not realize ${expectedSource}.\n` +
      "  Cargo.toml records pin intent; Cargo.lock records the source revision the " +
      "TUI/headless build will actually consume. Refresh the lockfile with the pinned " +
      "Harn source before claiming the repin is complete:",
  )
  for (const mismatch of lockInspection.mismatches) {
    const requested =
      mismatch.requestedPin === null
        ? "no tag/rev query"
        : `${mismatch.requestedPin.kind} = "${mismatch.requestedPin.value}"`
    console.error(
      `    crates/burin-tui/Cargo.lock:${mismatch.lineNo}: ${mismatch.crate} ` +
        `${mismatch.reason}; requested ${requested}, resolved ${mismatch.resolvedRevision}`,
    )
  }
  process.exit(1)
}

console.log(
  `check-harn-crate-pin: OK — ${pinnedCount} manifest pin(s) and ` +
    `${lockInspection.entries.length} Cargo.lock package(s) checked; every package matches ${expectedSource}; ` +
    `the resolver artifact selects ${lockInspection.resolvedRevisions[0]}; ` +
    (evalSourcePin
      ? `release-info agrees and bundled source sidecar matches ${expectedRevision}.`
      : "release-info agrees with the nearest released tag."),
)
