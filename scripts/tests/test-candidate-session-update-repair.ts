import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs, { appendFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync, type PathLike } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"
import { test } from "node:test"

import { checkSessionUpdateConsumers } from "../check-session-update-consumers.ts"
import { gateReadFile, gateReadScope } from "../lib/gate-evidence.ts"
import { applyCandidateRepairs, readCandidateRepairReceipt } from "../lib/candidate-session-update-repair.ts"

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..")
const GATE = "check-session-update-consumers"
const REVISION = "a".repeat(40)

function fixture(t: { after(fn: () => void): void }): string {
  const root = mkdtempSync(path.join(tmpdir(), "burin-candidate-updates-"))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  const scope = gateReadScope(GATE)
  for (const relative of [...scope.reads.map((entry) => entry.root), ...Object.values(scope.files)]) {
    const destination = path.join(root, relative)
    mkdirSync(path.dirname(destination), { recursive: true })
    cpSync(path.join(ROOT, relative), destination, { recursive: true })
  }
  writeFileSync(path.join(root, ".harn-revision"), `${REVISION}\n`)
  return root
}

function replaceExactly(root: string, relative: string, before: string, after: string): void {
  const file = path.join(root, relative)
  const source = readFileSync(file, "utf8")
  assert.equal(source.split(before).length, 2, `${relative} must contain one control target`)
  writeFileSync(file, source.replace(before, after))
}

function removeStateConsumers(root: string): void {
  const rust = gateReadFile(GATE, "rustConsumer")
  const swift = gateReadFile(GATE, "swiftConsumer")
  replaceExactly(root, rust, '    "state_update",\n', "")
  replaceExactly(root, rust, '        ACPTypedSessionUpdate::State(_) => "state_update",\n', "")
  replaceExactly(root, swift, '        case .state_update: return "state_update"\n', "")
  replaceExactly(root, "Sources/BurinCore/Harn/HarnHostServer+SessionUpdate.swift",
    "        case .state_update:\n            // The VM bridge owns turn state; the update has no transcript entry.\n            return true\n", "")
  replaceExactly(root, "Sources/BurinCore/Transcript/TranscriptACPRouter.swift", ".state_update, ", "")
}

test("candidate repairs reach both typed consumers while the ordinary drift gate stays strict", (t) => {
  const root = fixture(t)
  assert.equal(checkSessionUpdateConsumers(root).failures.length, 0)
  removeStateConsumers(root)
  assert.match(checkSessionUpdateConsumers(root).failures.join("\n"), /does not consume: state_update/)

  const receipt = applyCandidateRepairs(root, REVISION)
  assert.deepEqual(receipt.kinds, ["state_update"])
  assert.equal(receipt.files.length, 4)
  assert.deepEqual(readCandidateRepairReceipt(root, REVISION).kinds, ["state_update"])
  assert.match(checkSessionUpdateConsumers(root).failures.join("\n"), /candidate.*repair/i)
  const candidateGate = checkSessionUpdateConsumers(root, REVISION)
  assert.deepEqual(candidateGate.failures, [])
  assert.deepEqual(candidateGate.provisionalKinds, ["state_update"])
  assert.match(checkSessionUpdateConsumers(root, "b".repeat(40)).failures.join("\n"), /candidate.*repair/i)

  const rust = gateReadFile(GATE, "rustConsumer")
  const file = path.join(root, rust)
  writeFileSync(file, readFileSync(file, "utf8") + "\n// unexpected change\n")
  assert.match(checkSessionUpdateConsumers(root, REVISION).failures.join("\n"), /candidate.*repair/i)
})

test("a measured zero is distinct from an absent or malformed candidate receipt", (t) => {
  const root = fixture(t)
  assert.ok(checkSessionUpdateConsumers(root).kinds.length > 0)
  assert.throws(() => readCandidateRepairReceipt(root, REVISION))
  const receipt = applyCandidateRepairs(root, REVISION)
  assert.deepEqual(receipt.kinds, [])
  assert.deepEqual(receipt.files, [])
  assert.deepEqual(readCandidateRepairReceipt(root, REVISION).kinds, [])
  assert.throws(() => readCandidateRepairReceipt(root, "b".repeat(40)))
  writeFileSync(path.join(root, ".harn/candidate-session-update-repair.json"), "{")
  assert.throws(() => readCandidateRepairReceipt(root, REVISION), SyntaxError)
})

test("candidate repairs do not hide an unrelated raw metadata regression", (t) => {
  const root = fixture(t)
  removeStateConsumers(root)
  applyCandidateRepairs(root, REVISION)
  const transcript = path.join(root, gateReadScope(GATE).reads[1]!.root, "CandidateRawMetadata.swift")
  writeFileSync(transcript, 'let value = payload["_meta"]\n')
  assert.match(checkSessionUpdateConsumers(root, REVISION).failures.join("\n"), /reads raw session-update metadata/)
})

test("non-additive or cross-surface drift is refused before any consumer changes", (t) => {
  const root = fixture(t)
  const rust = gateReadFile(GATE, "rustConsumer")
  replaceExactly(root, rust, '    "state_update",\n', "")
  const before = readFileSync(path.join(root, rust), "utf8")
  assert.throws(() => applyCandidateRepairs(root, REVISION), /consumers disagree/i)
  assert.equal(readFileSync(path.join(root, rust), "utf8"), before)
})

test("candidate repair refuses a kind already handled by another consumer", (t) => {
  const root = fixture(t)
  const rust = gateReadFile(GATE, "rustConsumer")
  const swift = gateReadFile(GATE, "swiftConsumer")
  replaceExactly(root, rust, '    "state_update",\n', "")
  replaceExactly(root, rust, '        ACPTypedSessionUpdate::State(_) => "state_update",\n', "")
  replaceExactly(root, swift, '        case .state_update: return "state_update"\n', "")
  const before = readFileSync(path.join(root, rust), "utf8")
  assert.throws(() => applyCandidateRepairs(root, REVISION), /partially consumed/i)
  assert.equal(readFileSync(path.join(root, rust), "utf8"), before)
})

test("an interrupted multi-file repair resumes without manual cleanup", (t) => {
  const root = fixture(t)
  removeStateConsumers(root)
  const swift = path.join(root, gateReadFile(GATE, "swiftConsumer"))
  const rust = path.join(root, gateReadFile(GATE, "rustConsumer"))
  const module = pathToFileURL(path.join(ROOT, "scripts/lib/candidate-session-update-repair.ts")).href
  const script = `import fs from "node:fs"; import { applyCandidateRepairs } from ${JSON.stringify(module)};
    const rename = fs.renameSync.bind(fs);
    fs.renameSync = (from, to) => { rename(from, to); if (String(to) === process.argv[2]) process.kill(process.pid, "SIGKILL"); };
    applyCandidateRepairs(process.argv[1], ${JSON.stringify(REVISION)});`
  const child = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "--input-type=module", "-e", script, root, rust], { encoding: "utf8" })
  assert.equal(child.signal, "SIGKILL", child.stderr)
  assert.match(readFileSync(rust, "utf8"), /CANDIDATE_SESSION_UPDATE_REPAIR/)
  assert.doesNotMatch(readFileSync(swift, "utf8"), /CANDIDATE_SESSION_UPDATE_REPAIR/)
  assert.deepEqual(applyCandidateRepairs(root, REVISION).kinds, ["state_update"])
  assert.deepEqual(checkSessionUpdateConsumers(root, REVISION).failures, [])
  assert.equal(fs.existsSync(path.join(root, ".harn/candidate-session-update-repair.pending.json")), false)
})

test("recovery refuses to overwrite a later edit after interruption", (t) => {
  const root = fixture(t)
  removeStateConsumers(root)
  const swift = path.join(root, gateReadFile(GATE, "swiftConsumer"))
  const rust = path.join(root, gateReadFile(GATE, "rustConsumer"))
  const rename = fs.renameSync.bind(fs)
  t.mock.method(fs, "renameSync", (from: PathLike, to: PathLike) => {
    if (String(to) === swift) throw new Error("injected interruption")
    return rename(from, to)
  })
  assert.throws(() => applyCandidateRepairs(root, REVISION), /injected interruption/)
  t.mock.restoreAll()
  appendFileSync(rust, "\n// later edit\n")
  const edited = readFileSync(rust, "utf8")
  assert.throws(() => applyCandidateRepairs(root, REVISION), /will not overwrite a later edit/)
  assert.equal(readFileSync(rust, "utf8"), edited)
})

test("recovery refuses a journal from different generated bindings", (t) => {
  const root = fixture(t)
  removeStateConsumers(root)
  const swift = path.join(root, gateReadFile(GATE, "swiftConsumer"))
  const rust = path.join(root, gateReadFile(GATE, "rustConsumer"))
  const rename = fs.renameSync.bind(fs)
  t.mock.method(fs, "renameSync", (from: PathLike, to: PathLike) => {
    if (String(to) === swift) throw new Error("injected interruption")
    return rename(from, to)
  })
  assert.throws(() => applyCandidateRepairs(root, REVISION), /injected interruption/)
  t.mock.restoreAll()
  const partial = readFileSync(rust, "utf8")
  appendFileSync(path.join(root, gateReadFile(GATE, "generatedSwift")), "\n// different binding\n")
  assert.throws(() => applyCandidateRepairs(root, REVISION), /journal does not match/)
  assert.equal(readFileSync(rust, "utf8"), partial)
})

test("a complete receipt survives interruption before journal cleanup", (t) => {
  const root = fixture(t)
  removeStateConsumers(root)
  const journal = path.join(root, ".harn/candidate-session-update-repair.pending.json")
  const unlink = fs.unlinkSync.bind(fs)
  t.mock.method(fs, "unlinkSync", (file: PathLike) => {
    if (String(file) === journal) throw new Error("injected interruption")
    return unlink(file)
  })
  assert.throws(() => applyCandidateRepairs(root, REVISION), /injected interruption/)
  t.mock.restoreAll()
  assert.deepEqual(readCandidateRepairReceipt(root, REVISION).kinds, ["state_update"])
  assert.deepEqual(applyCandidateRepairs(root, REVISION).kinds, ["state_update"])
  assert.equal(fs.existsSync(journal), false)
})
