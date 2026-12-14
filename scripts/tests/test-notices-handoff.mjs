import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { sealNotices } from "../release/third-party-notices.mjs"

const tool = fileURLToPath(new URL("../release/notices-handoff.mjs", import.meta.url))
const owner = new URL("../release/third-party-notices.mjs", import.meta.url).href
const temporary = mkdtempSync(join(tmpdir(), "burin-notices-handoff-"))
const source = join(temporary, "older-green-source")
const output = join(temporary, "downloaded-producer")
const revision = "a".repeat(40)
mkdirSync(join(source, "scripts/release"), { recursive: true })
mkdirSync(join(source, "npm/cli/tools"), { recursive: true })
writeFileSync(join(source, "inputs.txt"), "pinned license inputs")
writeFileSync(join(source, "scripts/release/third-party-notices.mjs"), `
import { createHash } from "node:crypto"
import { appendFileSync, existsSync, readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import { SECTION, sealNotices, verifyNotices } from ${JSON.stringify(owner)}
export { verifyNotices }
const root = fileURLToPath(new URL("../../", import.meta.url))
export function computeFingerprint() {
  const digest = createHash("sha256").update(readFileSync(root + "inputs.txt")).digest("hex")
  return { digest, entries: [{ path: "inputs.txt", digest }] }
}
export function bundledVersions() { return [] }
export async function renderCurrentNotices() {
  if (existsSync(root + "forbid-scan")) throw new Error("cargo-about must not run in a consumer")
  appendFileSync(root + "scans", "collected\\n")
  const fingerprint = computeFingerprint()
  const body = ["Canonical fixture notices", "Input fingerprint: sha256:" + fingerprint.digest, "",
    ...Object.values(SECTION).flatMap(title => [title, "Permission is hereby granted.", ""])].join("\\n")
  return { fingerprint, versions: [], text: sealNotices(body) }
}
`)
writeFileSync(join(source, "npm/cli/tools/build.mjs"), `
import assert from "node:assert/strict"
import { appendFileSync, readFileSync, realpathSync, writeFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import { renderCurrentNotices } from "../../../scripts/release/third-party-notices.mjs"
const root = fileURLToPath(new URL("../../../", import.meta.url))
export async function buildPackage({ argv = process.argv.slice(2), renderExpectedNotices = renderCurrentNotices } = {}) {
  const expected = await renderExpectedNotices()
  const notices = argv[argv.indexOf("--notices") + 1]
  assert.equal(readFileSync(notices, "utf8"), expected.text)
  appendFileSync(root + "packages", "packaged\\n")
  writeFileSync(root + "packaged-notices.txt", expected.text)
}
if (realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) await buildPackage()
`)
const invoke = (stage, selectedRevision = revision, run = "42", attempt = "1") => spawnSync(process.execPath,
  [tool, stage, source, output, selectedRevision, run, attempt, ...(stage === "package" ? ["0.2.11"] : [])], {
    encoding: "utf8", env: { ...process.env, GITHUB_RUN_ATTEMPT: "2", CARGO_ABOUT: "/must-not-run/cargo-about" },
  })
function lastStatus(stream) {
  const records = stream.split("\n").flatMap(line => {
    try {
      const value = JSON.parse(line)
      return value?.schema === "burin.release_notices_status.v1" ? [value] : []
    } catch { return [] }
  })
  assert.equal(records.length, 1, `expected one measured notices status: ${stream}`)
  return records[0]
}
let refusals = 0
function refused(result, pattern) {
  assert.notEqual(result.status, 0, result.stdout)
  const status = lastStatus(result.stderr)
  assert.equal(status.schema, "burin.release_notices_status.v1")
  assert.equal(status.verdict, "failed")
  assert.equal(status.pending, 0)
  assert.ok(status.failingChecks.length > 0)
  assert.match(status.reason, pattern)
  refusals++
}
try {
  const generated = invoke("generate")
  assert.equal(generated.status, 0, generated.stderr)
  assert.equal(lastStatus(generated.stdout).verdict, "verified")
  assert.equal(readFileSync(join(source, "scans"), "utf8"), "collected\n")
  writeFileSync(join(source, "forbid-scan"), "no second collection")
  assert.equal(existsSync(join(source, "scripts/release/notices-handoff.mjs")), false,
    "workflow policy must operate on an older source without a local helper")
  for (const stage of ["verify", "package"]) {
    const accepted = invoke(stage)
    assert.equal(accepted.status, 0, accepted.stderr)
    assert.equal(lastStatus(accepted.stdout).result.identity.attempt, 1,
      "a resumed consumer uses the producer attempt, not its own newer attempt")
  }
  const transported = join(temporary, "transported-policy.mjs")
  const linked = join(temporary, "linked-policy.mjs")
  copyFileSync(tool, transported)
  symlinkSync(transported, linked)
  for (const entry of [transported, linked]) {
    const result = spawnSync(process.execPath, [entry, "verify", source, output, revision, "42", "1"], { encoding: "utf8" })
    assert.equal(result.status, 0, result.stderr)
    assert.equal(lastStatus(result.stdout).verdict, "verified", "a transported or symlinked policy must execute its entrypoint")
  }
  assert.equal(readFileSync(join(source, "packaged-notices.txt"), "utf8"),
    readFileSync(join(output, "THIRD-PARTY-NOTICES.txt"), "utf8"))
  const old = spawnSync(process.execPath, [join(source, "npm/cli/tools/build.mjs"),
    "--notices", join(output, "THIRD-PARTY-NOTICES.txt")], { encoding: "utf8" })
  assert.notEqual(old.status, 0)
  assert.match(old.stderr, /cargo-about must not run in a consumer/)

  const handoffEnv = { ...process.env, GITHUB_RUN_ID: "42", BURIN_RELEASE_NOTICES_HANDOFF_DIR: output,
    BURIN_RELEASE_NOTICES_SOURCE: revision, BURIN_RELEASE_NOTICES_PRODUCER_ATTEMPT: "1" }
  const physicalFile = join(source, "packaged-notices.txt")
  const files = (selected = [physicalFile], env = handoffEnv) => spawnSync(process.execPath,
    [tool, "files", source, ...selected], { encoding: "utf8", env })
  const checked = files()
  assert.equal(checked.status, 0, checked.stderr)
  assert.equal(lastStatus(checked.stdout).result.mode, "producer_handoff")
  assert.equal(lastStatus(checked.stdout).result.files.length, 1)
  refused(files([]), /at least one physical file/)
  refused(files([join(source, "missing-notices.txt")]), /missing or empty/)
  const missingAttempt = { ...handoffEnv }
  delete missingAttempt.BURIN_RELEASE_NOTICES_PRODUCER_ATTEMPT
  refused(files([physicalFile], missingAttempt), /expected source/)
  const missingDirectory = { ...handoffEnv }
  delete missingDirectory.BURIN_RELEASE_NOTICES_HANDOFF_DIR
  refused(files([physicalFile], missingDirectory), /handoff directory is missing/)
  const physical = readFileSync(physicalFile, "utf8")
  writeFileSync(physicalFile, sealNotices(physical.slice(0, physical.lastIndexOf("\nContent digest:")).replace("Permission", "Counterfeit")))
  refused(files(), /canonical notices render/)
  writeFileSync(physicalFile, physical)

  refused(invoke("package", "b".repeat(40)), /expected source/)
  refused(invoke("package", revision, "43"), /workflow run/)
  refused(invoke("package", revision, "42", "2"), /producer attempt/)
  refused(invoke("package", revision, "42", "0"), /usage/)
  refused(invoke("toString"), /usage/)
  refused(invoke("__proto__"), /usage/)
  const receiptPath = join(output, "notices-handoff.json")
  const receipt = readFileSync(receiptPath, "utf8")
  rmSync(receiptPath)
  refused(invoke("package"), /ENOENT/)
  writeFileSync(receiptPath, "{}")
  refused(invoke("package"), /expected source/)
  writeFileSync(receiptPath, receipt)
  const noticesPath = join(output, "THIRD-PARTY-NOTICES.txt")
  const notices = readFileSync(noticesPath, "utf8")
  writeFileSync(noticesPath, notices.replace("Permission", "Counterfeit"))
  refused(invoke("package"), /producer's recorded bytes/)
  const body = notices.slice(0, notices.lastIndexOf("\nContent digest:"))
  writeFileSync(noticesPath, sealNotices(body.replace("Permission", "Counterfeit")))
  refused(invoke("package"), /producer's recorded bytes/)
  writeFileSync(noticesPath, notices)
  writeFileSync(join(source, "inputs.txt"), "changed license inputs")
  refused(invoke("package"), /checkout's license inputs/)
  assert.equal(readFileSync(join(source, "packages"), "utf8"), "packaged\n",
    "refused handoffs must never reach the package builder")
  assert.equal(readFileSync(join(source, "scans"), "utf8"), "collected\n",
    "consumers must not collect licenses even when a handoff is invalid")
  writeFileSync(join(source, "inputs.txt"), "pinned license inputs")
  rmSync(join(source, "forbid-scan"))
  const local = files([physicalFile], { PATH: process.env.PATH })
  assert.equal(local.status, 0, local.stderr)
  assert.equal(lastStatus(local.stdout).result.mode, "canonical_render")
  assert.equal(readFileSync(join(source, "scans"), "utf8"), "collected\ncollected\n")
  console.log(`PASS producer collected once, consumer verify/package/files used its bytes without collection, local canonical verification retained, ${refusals} bad handoffs or files refused`)
} finally {
  rmSync(temporary, { recursive: true, force: true })
}
