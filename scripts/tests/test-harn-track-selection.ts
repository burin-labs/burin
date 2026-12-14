import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

import {
  type RunArtifact,
  type SourceCandidateRun,
  liveNativeCandidate,
  measureHarnPinLag,
  tagIsAncestor,
} from "../lib/harn-track-selection.ts"

const newest = "a".repeat(40)
const older = "b".repeat(40)
const untaggedTip = "c".repeat(40)
function candidateArtifacts(sha: string): RunArtifact[] {
  return [
    `candidate-manifest-${sha}`,
    "harn-release-files",
    "harn-aarch64-apple-darwin",
    "harn-x86_64-apple-darwin",
  ].map((name, index) => ({ id: 50 + index, name, expired: false, size_in_bytes: 100, digest: `sha256:${"c".repeat(64)}` }))
}
function candidateManifest(sha: string): NonNullable<SourceCandidateRun["manifest"]> {
  return { sourceCommit: sha, archiveDigests: {
    "aarch64-apple-darwin": "d".repeat(64), "x86_64-apple-darwin": "e".repeat(64),
  } }
}
const signed: SourceCandidateRun = { runId: 41, artifacts: candidateArtifacts(newest), manifest: candidateManifest(newest), verifiedArchiveDigests: candidateManifest(newest).archiveDigests }
assert.deepEqual(liveNativeCandidate(newest, [signed]), { candidateManifestArtifactId: 50, candidateRunId: 41 })

// A green commit without a complete live native candidate is pending, not a pin.
for (const artifacts of [
  [],
  candidateArtifacts(newest).filter((artifact) => artifact.name !== "harn-aarch64-apple-darwin"),
  candidateArtifacts(newest).filter((artifact) => !artifact.name.startsWith("candidate-manifest-")),
  candidateArtifacts(older),
  candidateArtifacts(newest).map((artifact) => ({ ...artifact, expired: artifact.name === "harn-x86_64-apple-darwin" })),
  candidateArtifacts(newest).map((artifact) => ({ ...artifact, size_in_bytes: artifact.name === "harn-release-files" ? 0 : 100 })),
  candidateArtifacts(newest).map((artifact) => ({ ...artifact, digest: undefined })),
  [...candidateArtifacts(newest), { ...candidateArtifacts(newest)[0], expired: true }],
]) {
  assert.equal(liveNativeCandidate(newest, [{ ...signed, artifacts }]), null)
}
for (const manifest of [null, candidateManifest(older), { sourceCommit: newest, archiveDigests: {} }]) {
  assert.equal(liveNativeCandidate(newest, [{ ...signed, manifest }]), null)
}
for (const verifiedArchiveDigests of [undefined, {}, { ...candidateManifest(newest).archiveDigests, "aarch64-apple-darwin": "f".repeat(64) }]) {
  assert.equal(liveNativeCandidate(newest, [{ ...signed, verifiedArchiveDigests }]), null)
}

assert.equal(tagIsAncestor({ status: "ahead", ahead_by: 4 }), true)
assert.equal(tagIsAncestor({ status: "identical", ahead_by: 0 }), true)
assert.equal(tagIsAncestor({ status: "diverged", ahead_by: 4 }), false)
assert.equal(tagIsAncestor({ status: "ahead", ahead_by: -1 }), false)
assert.deepEqual(measureHarnPinLag({
  mainTime: "2026-09-26T16:00:00Z",
  pinTime: "2026-09-25T15:00:00Z",
  relation: { status: "ahead", ahead_by: 12 },
}), { hours: 25, commits: 12 })
assert.throws(() => measureHarnPinLag({
  mainTime: "2026-09-26T16:00:00Z",
  pinTime: "2026-09-25T15:00:00Z",
  relation: { status: "diverged", ahead_by: 12 },
}))
assert.throws(() => measureHarnPinLag({
  mainTime: "",
  pinTime: "2026-09-25T15:00:00Z",
  relation: { status: "ahead", ahead_by: 12 },
}))

// GitHub compare responses include file diffs and can exceed Node's default
// subprocess buffer. The live selector must project the two fields it reads.
const temp = fs.mkdtempSync(path.join(os.tmpdir(), "harn-track-selection-"))
try {
  const nativeBytes = "native archive fixture"
  const nativeDigest = createHash("sha256").update(nativeBytes).digest("hex")
  const nativeZipPath = path.join(temp, "native.zip")
  const nativeZip = spawnSync("python3", ["-c", "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1], 'w'); [z.writestr('harn-'+t+'.tar.xz',sys.stdin.read() if i==0 else sys.argv[2]) for i,t in enumerate(['aarch64-apple-darwin','x86_64-apple-darwin'])]; z.close()", nativeZipPath, nativeBytes], { input: nativeBytes, encoding: "utf8" })
  assert.equal(nativeZip.status, 0, nativeZip.stderr)
  const nativeUploadDigest = createHash("sha256").update(fs.readFileSync(nativeZipPath)).digest("hex")
  const manifest = {
    schemaVersion: "burin-labs.candidate_manifest.v1", repository: "burin-labs/harn", sourceCommit: newest,
    artifacts: ["aarch64-apple-darwin", "x86_64-apple-darwin"].map((target) => ({
      kind: "archive", target, file: `harn-${target}.tar.xz`, sha256: nativeDigest,
      attestationPredicateType: "https://harnlang.com/attestations/release-archive/v1",
      signingStatus: "signed", notarizationStatus: "notarized",
    })),
  }
  const zipPath = path.join(temp, "manifest.zip")
  function writeManifest(value: unknown): string {
    const zipped = spawnSync("python3", ["-c", "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1], 'w'); z.writestr('candidate-manifest.json',sys.stdin.read()); z.close()", zipPath], { input: JSON.stringify(value), encoding: "utf8" })
    assert.equal(zipped.status, 0, zipped.stderr)
    return createHash("sha256").update(fs.readFileSync(zipPath)).digest("hex")
  }
  const uploadDigest = writeManifest(manifest)
  const digestPath = path.join(temp, "upload-digest")
  fs.writeFileSync(digestPath, uploadDigest)
  const gh = path.join(temp, "gh")
  fs.writeFileSync(gh, `#!/usr/bin/env node
const args = process.argv.slice(2)
const endpoint = args[1]
const sha = "${newest}"
const uploadDigest = require("fs").readFileSync("${digestPath}", "utf8")
let pagedValue = false
if (endpoint.includes("/actions/artifacts/0/zip")) { process.stdout.write(require("fs").readFileSync("${zipPath}")); process.exit(0) }
if (endpoint.includes("/actions/artifacts/2/zip") || endpoint.includes("/actions/artifacts/3/zip")) { process.stdout.write(require("fs").readFileSync("${nativeZipPath}")); process.exit(0) }
let value
if (endpoint.includes("/commits?sha=main")) value = [{sha:"${untaggedTip}",commit:{committer:{date:"2026-09-26T20:00:00Z"}}}]
else if (endpoint.includes("/git/matching-refs/tags/green-")) {
  const tags = [
    {ref:"refs/tags/green-20260926T100000Z-1",object:{type:"commit",sha:sha}},
    {ref:"refs/tags/green-20260926T110000Z-2",object:{type:"tag",sha:"${older}"}},
    {ref:"refs/tags/green-rehearsal",object:{type:"commit",sha:"${untaggedTip}"}},
  ]
  value = process.env.BURIN_TRACK_GREEN_FIXTURE === "none" ? [] : tags
  if (args.includes("--slurp")) { process.stdout.write(JSON.stringify([value])); process.exit(0) }
}
else if (endpoint.includes("/git/tags/${older}")) value = {object:{type:"commit",sha:"${older}"}}
else if (endpoint.includes("/actions/workflows/build-release-binaries.yml/runs?head_sha=${untaggedTip}")) process.exit(5)
else if (endpoint.includes("/actions/workflows/build-release-binaries.yml/runs?head_sha=${older}")) value = {total_count:0,workflow_runs:[]}
else if (endpoint.includes("/actions/workflows/build-release-binaries.yml/runs?")) {
  const run = {id:41,head_sha:sha,event:"schedule",head_branch:"main",status:"completed",conclusion:"success",path:".github/workflows/build-release-binaries.yml",head_repository:{full_name:"burin-labs/harn"}}
  const variant = process.env.BURIN_TRACK_PRODUCER_FIXTURE
  if (variant) {
    const first = {total_count:51,workflow_runs:Array.from({length:50},(_,i)=>({...run,id:100+i}))}
    const second = {total_count:51,workflow_runs:[run]}
    if (variant === "partial") second.workflow_runs = []
    if (variant === "duplicate") second.workflow_runs = [{...run,id:100}]
    if (variant === "changing_count") second.total_count = 52
    value = variant === "empty_pages" ? [] : [first,second]
    if (!args.includes("--paginate") || !args.includes("--slurp")) value = first
    else pagedValue = true
  } else value = {total_count:1,workflow_runs:[run]}
}
else if (endpoint.includes("/actions/runs/41/artifacts")) value = {total_count:4,artifacts:["candidate-manifest-"+sha,"harn-release-files","harn-aarch64-apple-darwin","harn-x86_64-apple-darwin"].map((name,id)=>({id,name,expired:process.env.BURIN_TRACK_ARTIFACT_FIXTURE === "expired",size_in_bytes:100,digest:"sha256:"+(id>=2?"${nativeUploadDigest}":uploadDigest)}))}
else if (new RegExp("/actions/runs/1[0-4][0-9]/artifacts").test(endpoint)) value = {total_count:0,artifacts:[]}
else if (endpoint.includes("/tags?")) value = [{name:"v0.10.143"}]
else if (endpoint.includes("/compare/")) {
  if (args[2] !== "--jq" || args[3] !== "{status,ahead_by}") process.exit(3)
  value = {status:"ahead",ahead_by:1}
} else if (endpoint.includes("/commits/")) value = {commit:{committer:{date:"2026-09-26T19:00:00Z"}}}
else process.exit(4)
process.stdout.write(JSON.stringify(args.includes("--slurp") && !pagedValue ? [value] : value))
`, { mode: 0o700 })
  const selected = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
    encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}` },
  })
  // The newest green tag has no candidate and main's untagged tip is never read
  // (the fixture exits if it is), so this picks the older green commit's candidate.
  assert.equal(selected.status, 0, selected.stderr)
  assert.equal(JSON.parse(selected.stdout).sha, newest)
  assert.equal(JSON.parse(selected.stdout).greenTag, "green-20260926T100000Z-1")
  assert.equal(JSON.parse(selected.stdout).candidateRunId, 41)
  const noGreen = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
    encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}`, BURIN_TRACK_GREEN_FIXTURE: "none" },
  })
  assert.equal(noGreen.status, 1)
  assert.match(noGreen.stderr, /no readable green tags/)
  const expiredCandidate = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
    encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}`, BURIN_TRACK_ARTIFACT_FIXTURE: "expired" },
  })
  assert.equal(expiredCandidate.status, 1)
  assert.match(expiredCandidate.stderr, /no green Harn commit with a live signed native candidate/)
  const pagedProducer = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
    encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}`, BURIN_TRACK_PRODUCER_FIXTURE: "second_page" },
  })
  assert.equal(pagedProducer.status, 0, pagedProducer.stderr)
  assert.equal(JSON.parse(pagedProducer.stdout).candidateRunId, 41, "valid producer beyond the first50 must be selected")
  for (const variant of ["partial", "duplicate", "changing_count", "empty_pages"]) {
    const incompleteProducer = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
      encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}`, BURIN_TRACK_PRODUCER_FIXTURE: variant },
    })
    assert.equal(incompleteProducer.status, 1)
    assert.match(incompleteProducer.stderr, /producer runs.*incomplete|producer runs.*unreadable/)
  }
  const originalNativeUpload = fs.readFileSync(nativeZipPath)
  fs.appendFileSync(nativeZipPath, "tampered")
  const corruptNative = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
    encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}` },
  })
  assert.equal(corruptNative.status, 1)
  assert.match(corruptNative.stderr, /archive upload digest differs/)
  fs.writeFileSync(nativeZipPath, originalNativeUpload)
  // Corrupt upload bytes with unchanged API digest must never dispatch a pin.
  fs.appendFileSync(zipPath, "tampered")
  const refused = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
    encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}` },
  })
  assert.equal(refused.status, 1)
  assert.match(refused.stderr, /manifest upload digest differs/)
  for (const [broken, reason] of [
    [null, /candidate identity differs|NoneType/],
    [{ ...manifest, sourceCommit: older }, /candidate identity differs/],
    [{ ...manifest, artifacts: manifest.artifacts.map((a) => ({ ...a, target: "aarch64-unknown-linux-gnu" })) }, /missing or ambiguous/],
    [{ ...manifest, artifacts: manifest.artifacts.map((a) => ({ ...a, signingStatus: "unsigned" })) }, /unsigned or unnotarized/],
    [{ ...manifest, artifacts: manifest.artifacts.map((a) => ({ ...a, notarizationStatus: "pending" })) }, /unsigned or unnotarized/],
    [{ ...manifest, artifacts: manifest.artifacts.map((a) => ({ ...a, sha256: "" })) }, /digest unreadable/],
    [{ ...manifest, artifacts: [...manifest.artifacts, manifest.artifacts[0]] }, /missing or ambiguous/],
    [{ ...manifest, artifacts: manifest.artifacts.map((a) => ({ ...a, sha256: "f".repeat(64) })) }, /archive bytes differ from manifest/],
  ] as const) {
    fs.writeFileSync(digestPath, writeManifest(broken))
    const result = spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", "scripts/track-harn.ts"], {
      encoding: "utf8", env: { ...process.env, PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}` },
    })
    assert.equal(result.status, 1)
    assert.match(result.stderr, reason)
  }
} finally {
  fs.rmSync(temp, { recursive: true, force: true })
}

console.log("harn track selection: green tag, live signed native candidate, and absence controls pass")
