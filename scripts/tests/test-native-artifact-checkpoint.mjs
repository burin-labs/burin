import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import { copyFile, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { nativeArtifactFiles } from "../release/native-artifact-checkpoint.mjs"
import { TARGETS } from "../../npm/cli/scripts/platform.mjs"
import { load } from "js-yaml"

const workflow = load(await readFile(new URL("../../.github/workflows/release.yml", import.meta.url), "utf8"))
const groups = [workflow.jobs["darwin-cli-binaries"], workflow.jobs["burin-cli-binaries"]]
const rows = groups.flatMap(job => job.strategy.matrix.include)
assert.deepEqual(rows.map(row => row.key).sort(), Object.keys(TARGETS).sort(), "every install target must build exactly once")
for (const row of rows) assert.equal(row.target, TARGETS[row.key].triple)
assert.deepEqual(groups[0].steps, groups[1].steps, "the two groups must use the same compile recipe")
const native = workflow.jobs["sign-native-artifacts"]
const assembly = workflow.jobs.release
const noticeConsumers = {
  "third-party-notices": "Generate and verify THIRD-PARTY-NOTICES.txt",
  "sign-native-artifacts": "Build, sign, notarize, and create DMG",
  release: "Build @burin/cli release tarball",
  "linux-appimage": "Build @burin/cli package tree",
}
const noticeJobs = Object.entries(workflow.jobs)
  .filter(([name, job]) => name === "third-party-notices" || job.steps?.some(step => step.uses?.startsWith("actions/download-artifact@") && step.with?.name === "third-party-notices"))
  .map(([name]) => name).sort()
assert.deepEqual(noticeJobs, Object.keys(noticeConsumers).sort(), "every job receiving canonical notices must verify its tools")
function verifyNoticeTools(jobs) {
  for (const [name, consumer] of Object.entries(noticeConsumers)) {
    const steps = jobs[name].steps
    const packaging = steps.findIndex(step => step.name === consumer)
    assert.ok(packaging >= 0, `${name}: notice-verifying packaging step must exist`)
    const installer = steps.findIndex(step => step.uses === "./.github/actions/cached-tool" && step.with?.name === "cargo-about")
    if (name === "third-party-notices" || name === "sign-native-artifacts") {
      assert.ok(installer >= 0 && installer < packaging, `${name}: pinned cargo-about must be installed before notice verification`)
      assert.equal(steps[installer].with.version, "0.9.2")
      assert.match(steps[installer].with.sha256, /^[a-f0-9]{64}$/)
    } else {
      assert.equal(installer, -1, `${name}: packages consume the producer rather than another scanner`)
      assert.equal(steps[packaging].id, "package-cli", `${name}: package step must retain its structural identity`)
      assert.match(steps[packaging].run, /notices-handoff\.mjs" package/)
    }
    const verifier = steps.findIndex(step => step.id === "verify-native-tools")
    assert.ok(verifier >= 0 && verifier < packaging, `${name}: workflow-carried notice policy must be verified before use`)
    assert.match(steps[verifier].run, /NOTICES_TOOL_SHA256/)
  }
}
verifyNoticeTools(workflow.jobs)
for (const name of ["third-party-notices", "sign-native-artifacts"]) {
  const missing = structuredClone(workflow.jobs)
  const steps = missing[name].steps
  const installer = steps.findIndex(step => step.with?.name === "cargo-about")
  const [tool] = steps.splice(installer, 1)
  assert.throws(() => verifyNoticeTools(missing), /pinned cargo-about must be installed/)
  steps.push(tool)
  assert.throws(() => verifyNoticeTools(missing), /pinned cargo-about must be installed/)
}
for (const name of ["release", "linux-appimage"]) {
  const rescanning = structuredClone(workflow.jobs)
  rescanning[name].steps.unshift(workflow.jobs["third-party-notices"].steps.find(step => step.with?.name === "cargo-about"))
  assert.throws(() => verifyNoticeTools(rescanning), /consume the producer/)
  const unidentified = structuredClone(workflow.jobs)
  delete unidentified[name].steps.find(step => step.name === noticeConsumers[name]).id
  assert.throws(() => verifyNoticeTools(unidentified), /structural identity/)
}
function verifyArchiveHandoff(jobs) {
  for (const [job, filename] of [["release", "package-cli-standalone.sh"], ["linux-appimage", "build-linux-appimage.sh"]]) {
    const step = jobs[job].steps.find(step => step.run?.includes(`bash "$RUNNER_TEMP/native-checkpoint-tool/${filename}"`))
    assert.ok(step, `${job}: archive assembler must run`)
    if (job === "release") assert.equal(step.id, "standalone-cli")
    assert.ok(step.run.includes(`bash "$RUNNER_TEMP/native-checkpoint-tool/${filename}"`), `${job}: use the verified workflow-carried archive assembler`)
    assert.equal(step.env?.BURIN_RELEASE_SOURCE_ROOT, "${{ github.workspace }}")
    assert.equal(step.env?.BURIN_RELEASE_NOTICES_HANDOFF_DIR, "${{ github.workspace }}/dist")
    assert.equal(step.env?.BURIN_RELEASE_NOTICES_PRODUCER_ATTEMPT, "${{ needs.third-party-notices.outputs.attempt }}")
    assert.match(step.run, /BURIN_RELEASE_NOTICES_SOURCE="\$\(git rev-parse HEAD\)"/)
    assert.match(step.run, /export BURIN_RELEASE_NOTICES_SOURCE/)
  }
}
verifyArchiveHandoff(workflow.jobs)
for (const [job, filename] of [["release", "package-cli-standalone.sh"], ["linux-appimage", "build-linux-appimage.sh"]]) {
  const missing = structuredClone(workflow.jobs)
  const step = missing[job].steps.find(step => step.run?.includes(`bash "$RUNNER_TEMP/native-checkpoint-tool/${filename}"`))
  delete step.env.BURIN_RELEASE_NOTICES_HANDOFF_DIR
  assert.throws(() => verifyArchiveHandoff(missing))
  step.env.BURIN_RELEASE_NOTICES_HANDOFF_DIR = "${{ github.workspace }}/dist"
  step.run = step.run.replaceAll(`bash "$RUNNER_TEMP/native-checkpoint-tool/${filename}"`, `scripts/release/${filename}`)
  assert.throws(() => verifyArchiveHandoff(missing), /archive assembler must run/)
}
const producer = workflow.jobs["third-party-notices"]
assert.match(producer.outputs.attempt, /steps\.notices\.outputs\.attempt/)
assert.match(producer.steps.find(step => step.id === "notices").run, /notices-handoff\.mjs" generate/)
assert.match(producer.steps.find(step => step.name === "Upload notices").with.path, /notices-handoff\.json/)
for (const name of ["sign-native-artifacts", "release", "linux-appimage"]) {
  const step = workflow.jobs[name].steps.find(step => step.env?.NOTICE_ATTEMPT)
  assert.match(step.env.NOTICE_ATTEMPT, /needs\.third-party-notices\.outputs\.attempt/)
}
assert.equal(native.if, "(inputs.rehearsal_sha || '') != ''", "only the rehearsal signs native artifacts")
assert.equal(assembly.if, "(inputs.rehearsal_sha || '') != ''", "a tag promotes the assembled bytes")
const feedStep = native.steps.findIndex(step => step.name === "Sign the in-app update feed")
const checkpointStep = native.steps.findIndex(step => step.name === "Save the verified native checkpoint")
assert.ok(feedStep >= 0 && feedStep < checkpointStep, "the macOS signer produces the feed before checkpointing")
assert.equal(assembly.steps.some(step => step.name === "Sign the in-app update feed"), false, "Linux assembly never runs the macOS feed signer")
const canStart = (job, results) => job.needs.every(dependency => results[dependency] === "success")
const inputGate = workflow.jobs["signing-inputs"]
assert.equal(inputGate.if, "(inputs.rehearsal_sha || '') != ''", "tag promotion never needs signing material again")
assert.equal(inputGate["runs-on"], native["runs-on"], "private signing proof stays on the owned signing route")
assert.deepEqual(inputGate.needs, ["main-full-suite", "signing-runner"])
assert.equal(inputGate.steps.find(step => step.uses?.startsWith("actions/checkout@")).with.ref,
  "${{ needs.main-full-suite.outputs.source_sha }}")
const compileInputs = {"main-full-suite":"success", "harn-release-identity":"success", "runner-availability":"success", "signing-runner":"success"}
for (const name of ["darwin-cli-binaries", "burin-cli-binaries", "third-party-notices"]) {
  assert.equal(canStart(workflow.jobs[name], {...compileInputs, "signing-inputs":"success"}), true)
  for (const result of ["failure", "cancelled", "skipped", undefined]) {
    assert.equal(canStart(workflow.jobs[name], {...compileInputs, "signing-inputs":result}), false,
      `${name} must not compile before the key proof succeeds`)
  }
}
const darwinReady = {"main-full-suite":"success","signing-runner":"success","darwin-cli-binaries":"success","third-party-notices":"success"}
assert.equal(canStart(native, darwinReady), true, "native signing must start while other platform builds remain unreported")
assert.equal(canStart(assembly, {...darwinReady,"sign-native-artifacts":"success"}), false)
for (const result of ["failure", "cancelled", "skipped", undefined]) {
  assert.equal(canStart(assembly, {...darwinReady,"sign-native-artifacts":result,"burin-cli-binaries":"success"}), false)
  assert.equal(canStart(assembly, {...darwinReady,"sign-native-artifacts":"success","burin-cli-binaries":result}), false)
}
assert.equal(canStart(assembly, {...darwinReady,"sign-native-artifacts":"success","burin-cli-binaries":"success"}), true)

const executable = fileURLToPath(new URL("../release/native-artifact-checkpoint.mjs", import.meta.url))
const source = "a".repeat(40)
function releaseManifest(gitCommit) {
  const revision = "b".repeat(40)
  const identity = { schemaVersion: 1, kind: "burin-native-multicall",
    invocation: { path: "harn", mode: "argv0" },
    binary: { path: "../../Helpers/burin-cli", sha256: "c".repeat(64), sizeBytes: 123 },
    burin: { version: "0.2.9", gitSha: gitCommit, dirty: false, buildProfile: "release", buildOptLevel: "3", optimized: true },
    linkedHarn: { version: "0.10.185", revision, source: { kind: "release_pin", path: "", revision } },
    projection: { harnRevision: revision, swiftProtocolSha256: "d".repeat(64) } }
  return { version: "0.2.9", gitCommit, harnVersion: "v0.10.185",
    harnBinary: { path: "bin/harn", sha256: identity.binary.sha256, sizeBytes: identity.binary.sizeBytes, identity } }
}
const fixture = await mkdtemp(join(tmpdir(), "burin-native-checkpoint-"))
const invoke = (operation, selectedSource = source, tag = "v0.2.9", run = "42", attempt = "1") =>
  spawnSync(process.execPath, [executable, operation, fixture, selectedSource, tag, run, attempt], {
    encoding: "utf8", env: { ...process.env, GITHUB_RUN_ATTEMPT: "2" },
  })
const refuses = (result, diagnostic) => {
  assert.equal(result.status, 1, result.stdout)
  assert.match(result.stderr, diagnostic)
}

try {
  refuses(invoke("verify"), /incomplete or extra/)
  for (const path of nativeArtifactFiles) await writeFile(join(fixture, path), `verified native fixture ${path}`)
  await writeFile(join(fixture, "release.json"), JSON.stringify(releaseManifest(source)))
  const invalid = releaseManifest(source)
  invalid.harnBinary.identity.projection.harnRevision = "e".repeat(40)
  await writeFile(join(fixture, "release.json"), JSON.stringify(invalid))
  refuses(invoke("create"), /unbound protocol projection/)
  await writeFile(join(fixture, "release.json"), JSON.stringify(releaseManifest("e".repeat(40))))
  refuses(invoke("create"), /source, version/)
  await writeFile(join(fixture, "release.json"), JSON.stringify(releaseManifest(source)))
  const created = invoke("create")
  assert.equal(created.status, 0, created.stderr)
  assert.match(created.stdout, /artifacts=6/)
  const manifest = JSON.parse(await readFile(join(fixture, "checkpoint.json"), "utf8"))
  assert.equal(manifest.source, source)
  assert.equal(manifest.producer.attempt, 1)
  assert.equal(invoke("verify").status, 0, "assembly attempt 2 must reuse producing attempt 1")
  refuses(invoke("verify", source, "v0.2.9", "42", "2"), /identity or shape mismatch/)
  refuses(invoke("verify", "b".repeat(40)), /identity or shape mismatch/)
  refuses(invoke("verify", source, "v0.2.10"), /identity or shape mismatch/)
  refuses(invoke("verify", source, "v0.2.9", "43"), /identity or shape mismatch/)
  for (const path of nativeArtifactFiles) {
    const original = await readFile(join(fixture, path))
    await writeFile(join(fixture, path), Buffer.concat([original, Buffer.from("tampered")]))
    refuses(invoke("verify"), /bytes changed/)
    await writeFile(join(fixture, path), original)
  }
  assert.equal(invoke("verify").status, 0)
  await writeFile(join(fixture, "extra"), "not admitted")
  refuses(invoke("verify"), /incomplete or extra/)
  await rm(join(fixture, "extra"))
  const feed = await readFile(join(fixture, "appcast.xml"))
  await rm(join(fixture, "appcast.xml"))
  refuses(invoke("verify"), /incomplete or extra/)
  refuses(invoke("create"), /appcast\.xml/)
  await writeFile(join(fixture, "appcast.xml"), feed)
  assert.equal(invoke("verify").status, 0, "restoring the sealed feed restores the checkpoint")
  const artifact = nativeArtifactFiles[0]
  await rm(join(fixture, artifact))
  await symlink(join(fixture, nativeArtifactFiles[1]), join(fixture, artifact))
  refuses(invoke("verify"), /not a regular nonempty artifact/)
  await rm(join(fixture, artifact))
  await writeFile(join(fixture, artifact), `verified native fixture ${artifact}`)
  for (const files of [[], [manifest.files[0], ...manifest.files.slice(0, -1)],
    manifest.files.map((entry, index) => index === 0 ? { ...entry, path: "../other" } : entry)]) {
    await writeFile(join(fixture, "checkpoint.json"), JSON.stringify({ ...manifest, files }))
    refuses(invoke("verify"), /identity or shape mismatch/)
  }
} finally {
  await rm(fixture, { recursive: true, force: true })
}

// Execute the workflow's staging command with a reused signer directory. A
// missing current feed must fail rather than inherit one from an earlier job.
const stageRoot = await mkdtemp(join(tmpdir(), "burin-native-stage-"))
try {
  const admission = workflow.jobs["main-full-suite"].steps.find(step => step.name === "Require the updater signing input before building")
  assert.equal(workflow.on.workflow_call.secrets.SPARKLE_ED_PRIVATE_KEY.required, true)
  assert.deepEqual(admission.env, {UPDATE_SIGNING_KEY_PRESENT: "${{ secrets.SPARKLE_ED_PRIVATE_KEY != '' }}"})
  const admissionScript = join(stageRoot, "signing-input-admission.sh")
  await writeFile(admissionScript, admission.run)
  for (const [present, status] of [["true", 0], ["false", 1], ["", 1]]) {
    const admitted = spawnSync("/bin/bash", [admissionScript], {
      cwd: stageRoot, encoding: "utf8", env: {UPDATE_SIGNING_KEY_PRESENT: present},
    })
    assert.equal(admitted.status, status, `signing input admission with present=${present}`)
  }
  const git = (...args) => {
    const result = spawnSync("git", ["-C", stageRoot, ...args], {encoding: "utf8"})
    assert.equal(result.status, 0, result.stderr)
  }
  git("init", "-q")
  git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "--no-gpg-sign", "-qm", "fixture")
  await mkdir(join(stageRoot, "dist/native-checkpoint"), {recursive: true})
  await mkdir(join(stageRoot, "dist/burin-cli-bins/burin-cli-bin-darwin-arm64"), {recursive: true})
  await mkdir(join(stageRoot, "dist/burin-cli-bins/burin-cli-bin-darwin-x64"), {recursive: true})
  await mkdir(join(stageRoot, "runner/native-checkpoint-tool"), {recursive: true})
  await symlink(join(stageRoot, "runner"), join(stageRoot, "runner-alias"))
  await copyFile(executable, join(stageRoot, "runner/native-checkpoint-tool/native-artifact-checkpoint.mjs"))
  await copyFile(new URL("../release/native-runtime-identity.mjs", import.meta.url),
    join(stageRoot, "runner/native-checkpoint-tool/native-runtime-identity.mjs"))
  const updater = join(stageRoot, "runner/native-checkpoint-tool/update-feed-check.mjs")
  const updaterSource = new URL("../release/update-feed-check.mjs", import.meta.url)
  await copyFile(updaterSource, updater)
  const validatorScript = join(stageRoot, "verify-updater.sh")
  await writeFile(validatorScript, inputGate.steps.find(step => step.name === "Verify the workflow's updater validator").run)
  const validatorDigest = createHash("sha256").update(await readFile(updater)).digest("hex")
  const verifyValidator = () => spawnSync("/bin/bash", [validatorScript], {cwd: stageRoot, encoding: "utf8",
    env: {...process.env, RUNNER_TEMP: join(stageRoot, "runner"), UPDATER_TOOL_SHA256: validatorDigest}})
  assert.equal(verifyValidator().status, 0, "the workflow-carried validator reaches its digest proof")
  await writeFile(updater, "changed validator")
  assert.equal(verifyValidator().status, 1, "substituted updater policy is refused before a private key is supplied")
  await copyFile(updaterSource, updater)
  for (const path of ["Burin Code.dmg", "Burin.Code-dSYMs.zip", "release.json", "burin-cli-bins/burin-cli-bin-darwin-arm64/burin", "burin-cli-bins/burin-cli-bin-darwin-x64/burin", "native-checkpoint/appcast.xml"]) {
    await writeFile(join(stageRoot, "dist", path), `fixture ${path}`)
  }
  const sourceHead = spawnSync("git", ["-C", stageRoot, "rev-parse", "HEAD"], { encoding: "utf8" })
  assert.equal(sourceHead.status, 0, sourceHead.stderr)
  await writeFile(join(stageRoot, "dist/release.json"), JSON.stringify(releaseManifest(sourceHead.stdout.trim())))
  await mkdir(join(stageRoot, "scripts/release"), {recursive: true})
  await writeFile(join(stageRoot, "scripts/release/update-feed.sh"), `#!/usr/bin/env node
const fs = require("node:fs")
const args = process.argv.slice(2)
const archive = args[args.indexOf("--dmg") + 1]
if (archive !== "dist/Burin.Code.dmg" || fs.readFileSync(archive, "utf8") !== fs.readFileSync("dist/Burin Code.dmg", "utf8")) {
  console.error("feed signer received a stale or misnamed archive")
  process.exit(1)
}
fs.writeFileSync(args[args.indexOf("--out") + 1], "signed current feed")
`, {mode: 0o755})
  const feedScript = join(stageRoot, "feed.sh")
  const feedCommand = native.steps[feedStep].run
  const runFeed = (key = "fixture") => spawnSync("/bin/bash", [feedScript], {cwd: stageRoot, encoding: "utf8", env: {...process.env, RUNNER_TEMP: join(stageRoot, "runner"), UPDATE_SIGNING_KEY: key, PUBLIC_RELEASE_REPOSITORY: "example/releases", TAG: "v0.2.9"}})
  await writeFile(join(stageRoot, "dist/Burin.Code.dmg"), "stale prior archive")
  await writeFile(feedScript, feedCommand)
  const signedFeed = runFeed()
  assert.equal(signedFeed.status, 0, signedFeed.stderr)
  assert.equal(await readFile(join(stageRoot, "dist/appcast.xml"), "utf8"), "signed current feed")
  const missingKey = runFeed("")
  assert.equal(missingKey.status, 1, "missing updater key must fail the signing step")
  assert.match(missingKey.stdout, /SPARKLE_ED_PRIVATE_KEY is required/)
  await writeFile(join(stageRoot, "dist/Burin.Code.dmg"), "stale prior archive")
  await writeFile(feedScript, feedCommand.replace('cp "dist/Burin Code.dmg" dist/Burin.Code.dmg', ""))
  assert.equal(runFeed().status, 1, "without refreshing the published filename a stale archive reaches the signer")
  await rm(join(stageRoot, "dist/appcast.xml"), {force: true})
  const script = join(stageRoot, "stage.sh")
  const stageCommand = native.steps[checkpointStep].run
  const runStage = () => spawnSync("/bin/bash", [script], {cwd: stageRoot, encoding: "utf8", env: {...process.env, RUNNER_TEMP: join(stageRoot, "runner-alias"), GITHUB_OUTPUT: join(stageRoot, "output"), GITHUB_RUN_ID: "42", GITHUB_RUN_ATTEMPT: "1", TAG: "v0.2.9"}})
  await writeFile(script, stageCommand.replace("rm -f dist/native-checkpoint/appcast.xml", "")
    .replace("ln -f dist/appcast.xml dist/native-checkpoint/", "if [ -f dist/appcast.xml ]; then ln -f dist/appcast.xml dist/native-checkpoint/; fi"))
  const old = runStage()
  assert.equal(old.status, 0, old.stderr)
  const oldManifest = JSON.parse(await readFile(join(stageRoot, "dist/native-checkpoint/checkpoint.json"), "utf8"))
  assert.ok(oldManifest.files.some(file => file.path === "appcast.xml"), "without clearing the checkpoint the stale feed is captured")
  await writeFile(script, stageCommand)
  const staged = runStage()
  assert.equal(staged.status, 1, "missing current feed refuses the checkpoint even when an old feed exists")
  await writeFile(join(stageRoot, "dist/appcast.xml"), "signed current feed")
  const restored = runStage()
  assert.equal(restored.status, 0, restored.stderr)
  const stagedManifest = JSON.parse(await readFile(join(stageRoot, "dist/native-checkpoint/checkpoint.json"), "utf8"))
  assert.ok(stagedManifest.files.some(file => file.path === "appcast.xml"), "the current feed must follow the checkpoint")
  assert.equal(await readFile(join(stageRoot, "dist/native-checkpoint/appcast.xml"), "utf8"), "signed current feed")
  console.log("Native checkpoint: source, producing attempt, symlinked launch, stale feed and exact-byte controls passed")
} finally {
  await rm(stageRoot, {recursive: true, force: true})
}
