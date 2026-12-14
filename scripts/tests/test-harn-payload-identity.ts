import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { test } from "node:test"
import { linkedHarnSourceRevision, payloadIdentity } from "../release/harn-payload-identity.ts"
import { checkHarnReleaseAlignment } from "../lib/harn-release-alignment.ts"

const revision = "a".repeat(40)
const other = "b".repeat(40)
const version = "v0.10.160"
function lock(source: string) {
  return `[[package]]\nname = "harn-vm"\nversion = "0.10.160"\nsource = "${source}"\n`
}

test("foreign payload source follows the actual linked resolver, including tag-only releases", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "burin-payload-identity-"))
  try {
    const cargo = path.join(root, "crates/burin-tui")
    fs.mkdirSync(cargo, { recursive: true })
    fs.writeFileSync(path.join(root, ".harn-version"), version)
    const writeLock = (content: string) => fs.writeFileSync(path.join(cargo, "Cargo.lock"), content)
    const tagged = `git+https://github.com/burin-labs/harn?tag=${version}#${revision}`
    writeLock(lock(tagged))
    assert.deepEqual(payloadIdentity(root), {
      version,
      sourceRevision: revision,
    })
    assert.equal(linkedHarnSourceRevision(root), revision)
    assert.equal(linkedHarnSourceRevision(root, `  ${revision}\n`), revision)
    assert.throws(() => linkedHarnSourceRevision(root, other), /must match the resolved Harn source/)
    const build = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings",
      path.resolve("scripts/release/harn-payload-identity.ts"), "--source-revision", root],
    { encoding: "utf8", env: { ...process.env, HARN_BUILD_REVISION: revision } })
    assert.equal(build.status, 0, build.stderr)
    assert.equal(build.stdout.trim(), revision)
    const entry = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings",
      path.resolve("scripts/release/harn-payload-identity.ts"), root], { encoding: "utf8" })
    assert.equal(entry.status, 0, entry.stderr)
    assert.deepEqual(JSON.parse(entry.stdout), { version, sourceRevision: revision },
      "actual entry path must execute the same identity owner")
    writeLock("")
    assert.throws(() => payloadIdentity(root), /one complete matching/)
    writeLock(lock(tagged) + lock(tagged.replace(revision, other)))
    assert.throws(() => payloadIdentity(root), /one complete matching/)
    writeLock(lock(tagged.replace(version, "v0.10.159")))
    assert.throws(() => payloadIdentity(root), /one complete matching/)
    fs.writeFileSync(path.join(root, ".harn-revision"), revision)
    writeLock(lock(`git+https://github.com/burin-labs/harn?rev=${revision}#${revision}`))
    assert.deepEqual(payloadIdentity(root), {
      version,
      sourceRevision: revision,
    })
    // A commit pin is ahead of the last tag and has no tag of its own, so its
    // version comes from the lock and the tag check must not ask the network.
    const pinned = `git+https://github.com/burin-labs/harn?rev=${revision}#${revision}`
    writeLock(lock(pinned).replace('"0.10.160"', '"0.10.161"'))
    assert.deepEqual(payloadIdentity(root), { version: "v0.10.161", sourceRevision: revision })
    const aligned = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings",
      path.resolve("scripts/release/check-harn-tag-alignment.ts")], { cwd: root, encoding: "utf8" })
    assert.equal(aligned.status, 0, aligned.stderr)
    assert.match(aligned.stdout, /commit pin a+ declares Harn v0\.10\.161/)
    writeLock(lock(pinned).replace('"0.10.160"', '"0.10.161-dev"'))
    assert.throws(() => payloadIdentity(root), /stable Harn version/)
    assert.equal(linkedHarnSourceRevision(root), revision,
      "build attestation retains the actual source revision for a source-linked prerelease")
    writeLock(lock(pinned) + lock(pinned).replace('"0.10.160"', '"0.10.161"'))
    assert.throws(() => payloadIdentity(root), /one complete matching/)
    writeLock(lock(`git+https://github.com/burin-labs/harn?rev=${revision}#${other}`))
    assert.throws(() => payloadIdentity(root), /one complete matching/)
    fs.writeFileSync(path.join(root, ".harn-revision"), "")
    assert.throws(() => payloadIdentity(root), /source pin is malformed/)
    const uppercase = revision.toUpperCase()
    fs.writeFileSync(path.join(root, ".harn-revision"), uppercase)
    assert.throws(() => payloadIdentity(root), /source pin is malformed/)
    const alignment = checkHarnReleaseAlignment({
      version,
      revision: uppercase,
      remoteTagRefs: `${uppercase}\trefs/tags/${version}`,
    })
    assert.equal(alignment.ok, false)
    assert.match(alignment.detail, /full lowercase commit/)
    fs.writeFileSync(path.join(root, ".harn-version"), "latest")
    assert.throws(() => payloadIdentity(root), /stable Harn version/)
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
})
