import { createHash, randomUUID } from "node:crypto"
import fs from "node:fs"
import path from "node:path"

import {
  generatedRustFiles, generatedRustKinds, generatedRustVariants, generatedSwiftKinds,
  readSessionSource, rustConsumerKinds, sessionUpdateFiles, swiftConsumerKinds,
} from "./session-update-contract.ts"

export const CANDIDATE_REPAIR_ENV = "BURIN_REPIN_CANDIDATE_REVISION"
export const CANDIDATE_REPAIR_MARKER = "CANDIDATE_SESSION_UPDATE_REPAIR"
const RECEIPT_PATH = ".harn/candidate-session-update-repair.json"
const JOURNAL_PATH = ".harn/candidate-session-update-repair.pending.json"
function consumerFiles(): string[] {
  const files = sessionUpdateFiles()
  return [files.rustConsumer, files.swiftConsumer, files.swiftHost, files.swiftRouter]
}

type FileDigest = { path: string; sha256: string }
type RepairFile = { path: string; before: string; after: string; beforeSha256: string; afterSha256: string }
type RepairJournal = { schemaVersion: 1; revision: string; generated: FileDigest[]; files: RepairFile[] }
export type CandidateRepairReceipt = {
  schemaVersion: 1
  revision: string
  observedKinds: string[]
  kinds: string[]
  files: FileDigest[]
  inputs: FileDigest[]
}

function digest(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex")
}

function same(left: readonly string[], right: readonly string[]): boolean {
  return JSON.stringify([...left].sort()) === JSON.stringify([...right].sort())
}

function revisionIsCurrent(root: string, revision: string): void {
  if (!/^[0-9a-f]{40}$/i.test(revision) || readSessionSource(root, ".harn-revision").trim().toLowerCase() !== revision.toLowerCase()) {
    throw new Error("candidate session-update repair revision does not match the source pin")
  }
}

function marker(kind: string): string {
  return `${CANDIDATE_REPAIR_MARKER}(${kind})`
}

/** Locate a block while ignoring braces in strings and comments. */
function closingBrace(source: string, anchor: string, opener: string): number {
  const start = source.indexOf(anchor)
  if (start < 0 || source.indexOf(anchor, start + anchor.length) >= 0) {
    throw new Error(`candidate session-update repair cannot uniquely locate ${anchor}`)
  }
  const open = source.indexOf(opener, start + anchor.length)
  if (open < 0) throw new Error(`candidate session-update repair cannot locate ${opener}`)
  const brace = source.indexOf("{", open)
  let depth = 0
  let state: "code" | "string" | "line" | "block" = "code"
  for (let index = brace; index < source.length; index++) {
    const char = source[index]!
    const next = source[index + 1]
    if (state === "string") {
      if (char === "\\") index++
      else if (char === '"') state = "code"
    } else if (state === "line") {
      if (char === "\n") state = "code"
    } else if (state === "block") {
      if (char === "*" && next === "/") { state = "code"; index++ }
    } else if (char === '"') state = "string"
    else if (char === "/" && next === "/") { state = "line"; index++ }
    else if (char === "/" && next === "*") { state = "block"; index++ }
    else if (char === "{") depth++
    else if (char === "}" && --depth === 0) return index
  }
  throw new Error(`candidate session-update repair found an unclosed ${opener}`)
}

function insertCases(source: string, anchor: string, opener: string, lines: string): string {
  const close = closingBrace(source, anchor, opener)
  const line = source.lastIndexOf("\n", close) + 1
  if (!/^\s*$/.test(source.slice(line, close))) {
    throw new Error(`candidate session-update repair found an unsupported ${opener} layout`)
  }
  return source.slice(0, line) + lines + source.slice(line)
}

function insertTable(source: string, lines: string): string {
  const anchor = "pub const HARN_TYPED_SESSION_UPDATE_KINDS: &[&str] = &["
  const start = source.indexOf(anchor)
  const end = source.indexOf("\n];", start + anchor.length)
  if (start < 0 || end < 0 || source.indexOf(anchor, start + anchor.length) >= 0) {
    throw new Error("candidate session-update repair cannot locate the Rust consumer table")
  }
  return source.slice(0, end + 1) + lines + source.slice(end + 1)
}

function expectedInputs(root: string): string[] {
  return [...generatedInputs(root), ...consumerFiles()].sort()
}

function generatedInputs(root: string): string[] {
  return [...generatedRustFiles(root), sessionUpdateFiles().generatedSwift].sort()
}

/** Publish a complete file at once; a killed process leaves either old or new bytes. */
function atomicWrite(root: string, relative: string, content: string, exclusive = false): void {
  const state = path.join(root, ".harn")
  const destination = path.join(root, relative)
  fs.mkdirSync(state, { recursive: true })
  const temporary = path.join(state, `candidate-session-update-${randomUUID()}.tmp`)
  const mode = fs.existsSync(destination) ? fs.statSync(destination).mode & 0o777 : 0o600
  try {
    fs.writeFileSync(temporary, content, { flag: "wx", mode })
    if (exclusive) fs.linkSync(temporary, destination)
    else fs.renameSync(temporary, destination)
  } finally {
    fs.rmSync(temporary, { force: true })
  }
}

/** Restore only an interrupted transaction's exact files, never later edits. */
function recoverCandidateRepair(root: string, revision: string): void {
  const journalPath = path.join(root, JOURNAL_PATH)
  if (!fs.existsSync(journalPath)) return
  const journal = JSON.parse(readSessionSource(root, JOURNAL_PATH)) as RepairJournal
  const generated = generatedInputs(root)
  const consumers = consumerFiles()
  if (journal?.schemaVersion !== 1 || journal.revision !== revision || !Array.isArray(journal.generated) ||
      !Array.isArray(journal.files) || !same(journal.generated.map((item) => item.path), generated) ||
      !same(journal.files.map((item) => item.path), consumers)) {
    throw new Error("candidate session-update repair journal is incomplete or foreign")
  }
  for (const item of journal.generated) {
    if (digest(readSessionSource(root, item.path)) !== item.sha256) {
      throw new Error(`candidate session-update repair journal does not match ${item.path}`)
    }
  }
  for (const item of journal.files) {
    if (typeof item.before !== "string" || typeof item.after !== "string" || item.before === item.after ||
        digest(item.before) !== item.beforeSha256 || digest(item.after) !== item.afterSha256) {
      throw new Error(`candidate session-update repair journal is invalid for ${item.path}`)
    }
    const current = readSessionSource(root, item.path)
    if (current !== item.before && current !== item.after) {
      throw new Error(`candidate session-update repair will not overwrite a later edit to ${item.path}`)
    }
  }
  let completed = false
  try {
    readCandidateRepairReceipt(root, revision)
    completed = true
  } catch {
    // Without a complete receipt, restore the exact pre-transaction tree.
  }
  if (completed) {
    fs.unlinkSync(journalPath)
    return
  }
  for (const item of journal.files) {
    if (readSessionSource(root, item.path) === item.after) atomicWrite(root, item.path, item.before)
  }
  fs.unlinkSync(journalPath)
}

/** Stage only newly advertised kinds; the real repin must supply product handling. */
export function applyCandidateRepairs(root: string, revision: string): CandidateRepairReceipt {
  revisionIsCurrent(root, revision)
  recoverCandidateRepair(root, revision)
  try {
    return readCandidateRepairReceipt(root, revision)
  } catch {
    // A missing receipt is normal on the first run. Existing markers are
    // refused below, including after an interrupted or tampered write.
  }
  const variants = generatedRustVariants(root)
  const kinds = [...variants.keys()].sort()
  const swift = generatedSwiftKinds(root)
  const rustConsumer = rustConsumerKinds(root)
  const swiftConsumer = swiftConsumerKinds(root)
  if (!same(kinds, swift) || !same(rustConsumer, swiftConsumer) || rustConsumer.some((kind) => !variants.has(kind))) {
    throw new Error("candidate session-update consumers disagree or the change is not additive")
  }
  const added = kinds.filter((kind) => !rustConsumer.includes(kind))
  const consumers = consumerFiles()
  const sessionFiles = sessionUpdateFiles()
  const before = new Map(consumers.map((file) => [file, readSessionSource(root, file)]))
  if ([...before.values()].some((source) => source.includes(CANDIDATE_REPAIR_MARKER))) {
    throw new Error("candidate session-update repair found an existing temporary repair")
  }
  const after = new Map(before)
  if (added.length > 0) {
    const rust = sessionFiles.rustConsumer
    const kind = sessionFiles.swiftConsumer
    const host = sessionFiles.swiftHost
    const router = sessionFiles.swiftRouter
    const rustSource = before.get(rust)!
    const present = [...rustSource.matchAll(/ACPTypedSessionUpdate::([A-Za-z][A-Za-z0-9_]*)\(_\)\s*=>\s*"([a-z_][a-z0-9_]*)"/g)]
    if (present.length !== rustConsumer.length || present.some((match) => variants.get(match[2]!) !== match[1])) {
      throw new Error("candidate session-update Rust table and match disagree")
    }
    for (const name of added) {
      const probe = new RegExp(`\\.${name}\\b`)
      if ([kind, host, router].some((file) => probe.test(before.get(file)!))) {
        throw new Error(`candidate session-update ${name} is partially consumed`)
      }
    }
    const table = added.map((name) => `    "${name}", // ${marker(name)}\n`).join("")
    const matches = added.map((name) => `        ACPTypedSessionUpdate::${variants.get(name)}(_) => "${name}", // ${marker(name)}\n`).join("")
    after.set(rust, insertCases(insertTable(rustSource, table), "pub fn typed_payload_kind(", "match payload", matches))
    after.set(kind, insertCases(before.get(kind)!, "public static func kind(of payload:", "switch payload", added.map((name) => `        case .${name}: return "${name}" // ${marker(name)}\n`).join("")))
    after.set(host, insertCases(before.get(host)!, "private func dispatchTypedSessionUpdate(", "switch payload", added.map((name) => `        case .${name}: return false // ${marker(name)}\n`).join("")))
    after.set(router, insertCases(before.get(router)!, "public func route(_ payload:", "switch payload", added.map((name) => `        case .${name}: return nil // ${marker(name)}\n`).join("")))
  }
  const changed = consumers.filter((file) => before.get(file) !== after.get(file))
  if (changed.length > 0) {
    const journal: RepairJournal = {
      schemaVersion: 1, revision,
      generated: generatedInputs(root).map((file) => ({ path: file, sha256: digest(readSessionSource(root, file)) })),
      files: changed.map((file) => ({ path: file, before: before.get(file)!, after: after.get(file)!,
        beforeSha256: digest(before.get(file)!), afterSha256: digest(after.get(file)!) })),
    }
    atomicWrite(root, JOURNAL_PATH, `${JSON.stringify(journal)}\n`, true)
    for (const file of changed) atomicWrite(root, file, after.get(file)!)
  }
  const files = changed.map((file) => ({ path: file, sha256: digest(after.get(file)!) }))
  const inputs = expectedInputs(root).map((file) => ({ path: file, sha256: digest(readSessionSource(root, file)) }))
  const receipt: CandidateRepairReceipt = { schemaVersion: 1, revision, observedKinds: kinds, kinds: added, files, inputs }
  atomicWrite(root, RECEIPT_PATH, `${JSON.stringify(receipt, null, 2)}\n`)
  if (changed.length > 0) fs.unlinkSync(path.join(root, JOURNAL_PATH))
  return receipt
}

/** A receipt is valid only for this revision and the exact files the gate reads. */
export function readCandidateRepairReceipt(root: string, revision: string): CandidateRepairReceipt {
  revisionIsCurrent(root, revision)
  const receipt = JSON.parse(readSessionSource(root, RECEIPT_PATH)) as CandidateRepairReceipt
  const expected = expectedInputs(root)
  const consumers = consumerFiles()
  const rustConsumer = sessionUpdateFiles().rustConsumer
  if (receipt?.schemaVersion !== 1 || receipt.revision !== revision || !Array.isArray(receipt.observedKinds) || receipt.observedKinds.length === 0 ||
      !Array.isArray(receipt.kinds) || !Array.isArray(receipt.files) || !Array.isArray(receipt.inputs) ||
      !same(receipt.inputs.map((item) => item.path), expected) ||
      !same(receipt.observedKinds, generatedRustKinds(root)) || !same(receipt.observedKinds, generatedSwiftKinds(root)) ||
      receipt.kinds.some((kind) => !receipt.observedKinds.includes(kind)) ||
      new Set(receipt.kinds).size !== receipt.kinds.length ||
      !same(receipt.files.map((item) => item.path), receipt.kinds.length ? consumers : [])) {
    throw new Error("candidate session-update repair receipt is incomplete or foreign")
  }
  for (const item of [...receipt.inputs, ...receipt.files]) {
    if (!expected.includes(item.path) || digest(readSessionSource(root, item.path)) !== item.sha256) {
      throw new Error(`candidate session-update repair receipt does not match ${item.path}`)
    }
  }
  for (const file of consumers) {
    const source = readSessionSource(root, file)
    for (const kind of receipt.kinds) {
      const count = source.split(marker(kind)).length - 1
      const expectedCount = file === rustConsumer ? 2 : 1
      if (count !== expectedCount) throw new Error(`candidate session-update repair marker mismatch in ${file}`)
    }
    const total = source.split(CANDIDATE_REPAIR_MARKER).length - 1
    if (total !== receipt.kinds.length * (file === rustConsumer ? 2 : 1)) {
      throw new Error(`candidate session-update repair has unknown markers in ${file}`)
    }
  }
  return receipt
}
