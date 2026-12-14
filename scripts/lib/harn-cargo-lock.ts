import type { HarnCratePin } from "./harn-crate-pins.ts"

const PACKAGE_HEADER = "[[package]]"
const NAME_RE = /^name\s*=\s*"([^"]+)"$/
const VERSION_RE = /^version\s*=\s*"([^"]+)"$/
const SOURCE_RE = /^source\s*=\s*"([^"]+)"$/
/** Cargo Harn-source grammar, also projected into source-linked admission. */
export const HARN_CARGO_SOURCE_PATTERN =
  String.raw`^git\+https://github\.com/burin-labs/harn(?:\.git)?(\?[^#]*)?#([0-9a-f]{40})$`
const HARN_SOURCE_RE = new RegExp(HARN_CARGO_SOURCE_PATTERN)

export interface HarnCargoLockEntry {
  crate: string
  version: string
  lineNo: number
  source: string
  requestedPin: HarnCratePin | null
  resolvedRevision: string
}

export interface HarnCargoLockMismatch {
  crate: string
  lineNo: number
  reason: "requested_pin_missing" | "requested_pin_drift" | "resolved_revision_drift"
  requestedPin: HarnCratePin | null
  resolvedRevision: string
}

export interface HarnCargoLockInspection {
  entries: HarnCargoLockEntry[]
  mismatches: HarnCargoLockMismatch[]
  resolvedRevisions: string[]
}

function requestedPinFromQuery(query: string | undefined): HarnCratePin | null {
  if (query === undefined || query.length <= 1) {
    return null
  }
  const params = new URLSearchParams(query.slice(1))
  const tag = params.get("tag")
  const revision = params.get("rev")
  if (tag !== null && revision === null) {
    return { kind: "tag", value: tag }
  }
  if (revision !== null && tag === null) {
    return { kind: "rev", value: revision.toLowerCase() }
  }
  return null
}

/**
 * Read every package Cargo actually resolved from the Harn git repository.
 *
 * Cargo.lock is generated TOML with one-line package fields. Parsing package
 * blocks here keeps this guard dependency-free while still binding each source
 * line to the package name and line number used in diagnostics.
 */
export function readHarnCargoLockEntries(
  cargoLock: string,
): HarnCargoLockEntry[] {
  const entries: HarnCargoLockEntry[] = []
  let crate = ""
  let version = ""

  cargoLock.split("\n").forEach((rawLine, index) => {
    const line = rawLine.trim()
    if (line === PACKAGE_HEADER) {
      crate = ""
      version = ""
      return
    }
    const nameMatch = NAME_RE.exec(line)
    if (nameMatch !== null) {
      crate = nameMatch[1]
      return
    }
    const versionMatch = VERSION_RE.exec(line)
    if (versionMatch !== null) {
      version = versionMatch[1]
      return
    }
    const sourceMatch = SOURCE_RE.exec(line)
    if (sourceMatch === null) {
      return
    }
    const source = sourceMatch[1]
    const harnMatch = HARN_SOURCE_RE.exec(source)
    if (harnMatch === null) {
      return
    }
    entries.push({
      crate,
      version,
      lineNo: index + 1,
      source,
      requestedPin: requestedPinFromQuery(harnMatch[1]),
      resolvedRevision: harnMatch[2].toLowerCase(),
    })
  })

  return entries
}

/** Compare declared pin intent with Cargo's concrete resolver artifact. */
export function inspectHarnCargoLock(
  cargoLock: string,
  expectedPin: HarnCratePin,
): HarnCargoLockInspection {
  const entries = readHarnCargoLockEntries(cargoLock)
  const resolvedRevisions = [...new Set(entries.map((entry) => entry.resolvedRevision))].sort()
  const mismatches: HarnCargoLockMismatch[] = []

  for (const entry of entries) {
    const requested = entry.requestedPin
    if (requested === null) {
      mismatches.push({ ...entry, reason: "requested_pin_missing" })
    } else if (
      requested.kind !== expectedPin.kind ||
      requested.value !== expectedPin.value
    ) {
      mismatches.push({ ...entry, reason: "requested_pin_drift" })
    }
    if (
      resolvedRevisions.length > 1 ||
      (expectedPin.kind === "rev" && entry.resolvedRevision !== expectedPin.value)
    ) {
      mismatches.push({ ...entry, reason: "resolved_revision_drift" })
    }
  }

  return { entries, mismatches, resolvedRevisions }
}
