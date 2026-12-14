import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import { createHash } from "node:crypto"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join } from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"
import { test } from "node:test"
import { nativeRuntimeManifestRecord, nativeRuntimeReceiptPath, parseNativeRuntimeIdentity,
  probeNativeRuntime, sealNativeRuntimeIdentity, validateNativeRuntimeManifest,
  verifyNativeRuntimeIdentity } from "../release/native-runtime-identity.mjs"

const root = fileURLToPath(new URL("../..", import.meta.url))
const module = join(root, "scripts/release/native-runtime-identity.mjs")
const harnRevision = "b".repeat(40)
const sha = value => createHash("sha256").update(value).digest("hex")
const quote = value => `'${value.replaceAll("'", "'\\''")}'`

function fixture() {
  const scratch = mkdtempSync(join(tmpdir(), "burin-native-identity-"))
  const app = join(scratch, "Burin Code.app")
  const binary = join(app, "Contents/Helpers/burin-cli")
  const receipt = join(app, nativeRuntimeReceiptPath)
  mkdirSync(dirname(binary), { recursive: true })
  mkdirSync(dirname(receipt), { recursive: true })
  symlinkSync("../../Helpers/burin-cli", join(dirname(receipt), "harn"))
  writeFileSync(binary, `#!${process.execPath}
const fs = require("node:fs");
if (process.env.BURIN_LINKED_HARN) process.exit(93);
if (process.argv[2] === "--version") { console.log("harn 0.10.185"); process.exit(0); }
if (process.argv.slice(2).join(" ") !== "headless --print-json version") process.exit(94);
console.log(fs.readFileSync(__filename + ".metadata.json", "utf8"));
`, { mode: 0o755 })
  const metadata = { version: "0.2.14", gitSha: "a".repeat(40), dirty: false,
    buildProfile: "release", buildOptLevel: "3", optimized: true,
    linkedHarn: { version: "0.10.185", revision: harnRevision,
      source: { kind: "release_pin", path: "", revision: harnRevision } } }
  const writeMetadata = () => writeFileSync(binary + ".metadata.json", JSON.stringify(metadata))
  writeMetadata()
  const expected = { burinVersion: metadata.version, gitSha: metadata.gitSha,
    harn: { version: "v0.10.185", sourceRevision: harnRevision },
    projection: { harnRevision, swiftProtocolSha256: sha("projection") } }
  return { scratch, app, binary, receipt, metadata, writeMetadata, expected,
    cleanup: () => rmSync(scratch, { recursive: true, force: true }) }
}

test("actual physical probe clears the alias marker and seals exact final bytes", () => {
  const f = fixture()
  const previous = process.env.BURIN_LINKED_HARN
  try {
    process.env.BURIN_LINKED_HARN = f.binary
    const identity = sealNativeRuntimeIdentity(f.app, f.expected)
    assert.equal(identity.binary.sha256, sha(readFileSync(f.binary)))
    assert.equal(identity.binary.sizeBytes, readFileSync(f.binary).length)
    assert.deepEqual(verifyNativeRuntimeIdentity(f.app, identity), identity)
    f.metadata.buildProfile = "dist"
    f.writeMetadata()
    assert.equal(sealNativeRuntimeIdentity(f.app, f.expected).burin.buildProfile, "dist")
    f.metadata.buildProfile = "release"
    f.writeMetadata()
    sealNativeRuntimeIdentity(f.app, f.expected)
    const record = nativeRuntimeManifestRecord(f.app)
    assert.deepEqual(record.identity, identity)
    const manifest = { version: f.metadata.version, gitCommit: f.metadata.gitSha,
      harnVersion: "v0.10.185", harnBinary: record }
    assert.deepEqual(validateNativeRuntimeManifest(manifest, f.metadata.gitSha), identity)
    assert.throws(() => validateNativeRuntimeManifest(manifest, "c".repeat(40)), /source, version/)
    writeFileSync(f.binary, readFileSync(f.binary, "utf8") + "\n// later helper signature bytes\n")
    assert.throws(() => verifyNativeRuntimeIdentity(f.app, identity), /changed after/)
  } finally {
    if (previous === undefined) delete process.env.BURIN_LINKED_HARN
    else process.env.BURIN_LINKED_HARN = previous
    f.cleanup()
  }
})

test("source expectations reject same-version foreign Harn, wrong source and absent facts", () => {
  const f = fixture()
  try {
    const original = structuredClone(f.metadata)
    for (const mutate of [
      value => { value.linkedHarn.revision = "c".repeat(40); value.linkedHarn.source.revision = "c".repeat(40) },
      value => { value.gitSha = "c".repeat(40) },
      value => { value.dirty = true },
      value => { value.buildOptLevel = "0" },
      value => { value.buildOptLevel = "banana" },
      value => { value.buildProfile = "eval" },
      value => { value.linkedHarn.source.kind = "source_linked" },
      value => { delete value.linkedHarn.revision },
      value => { delete value.optimized },
    ]) {
      const metadata = structuredClone(original)
      mutate(metadata)
      writeFileSync(f.binary + ".metadata.json", JSON.stringify(metadata))
      assert.throws(() => sealNativeRuntimeIdentity(f.app, f.expected), /refused/)
    }
    f.writeMetadata()
    const identity = sealNativeRuntimeIdentity(f.app, f.expected)
    const malformed = structuredClone(identity)
    delete malformed.projection
    assert.throws(() => parseNativeRuntimeIdentity(malformed), /unknown component/)
    const mutatedProbe = path => {
      const metadata = probeNativeRuntime(path)
      writeFileSync(path, readFileSync(path, "utf8") + "\n// mutation\n")
      return metadata
    }
    assert.throws(() => verifyNativeRuntimeIdentity(f.app, identity, mutatedProbe), /changed during/)
    rmSync(join(dirname(f.receipt), "harn"))
    symlinkSync(f.binary, join(dirname(f.receipt), "harn"))
    assert.throws(() => sealNativeRuntimeIdentity(f.app, f.expected), /invocation/)
  } finally { f.cleanup() }
})

test("production smoke refuses metadata that the previous version/hash checks accept", () => {
  const f = fixture()
  try {
    sealNativeRuntimeIdentity(f.app, f.expected)
    const manifest = join(f.scratch, "release.json")
    writeFileSync(manifest, JSON.stringify({ version: f.metadata.version, gitCommit: f.metadata.gitSha,
      harnVersion: "v0.10.185", harnBinary: nativeRuntimeManifestRecord(f.app) }))
    f.metadata.linkedHarn.revision = "c".repeat(40)
    f.metadata.linkedHarn.source.revision = "c".repeat(40)
    f.writeMetadata()
    const baseline = execFileSync("git", ["show", "HEAD:scripts/release-smoke.sh"], { cwd: root, encoding: "utf8" })
    const oldBlock = baseline.slice(baseline.indexOf("BURIN_CLI_INFO="), baseline.indexOf('if [ -e "${BUNDLED_HARN_GUARD_NEURAL}" ]'))
    assert.ok(oldBlock.includes("EXPECTED_PRODUCT_VERSION"))
    const plutil = join(f.scratch, "plutil")
    writeFileSync(plutil, `#!${process.execPath}\nlet s="";process.stdin.on("data",c=>s+=c);process.stdin.on("end",()=>console.log(JSON.parse(s).version));\n`, { mode: 0o755 })
    const oldScript = join(f.scratch, "old-smoke.sh")
    writeFileSync(oldScript, `set -euo pipefail\nBUNDLED_BURIN_CLI=${quote(f.binary)}\nBUNDLED_HARN=${quote(join(dirname(f.receipt), "harn"))}\nEXPECTED_PRODUCT_VERSION=0.2.14\nEXPECTED_HARN_VERSION=v0.10.185\nEXPECTED_HARN_VERSION_SOURCE=fixture\nEXPECTED_HARN_SHA=${quote(sha(readFileSync(f.binary)))}\nMANIFEST_PATH=${quote(manifest)}\n${oldBlock.replaceAll("/usr/bin/plutil", quote(plutil))}`)
    const old = spawnSync("bash", [oldScript], { encoding: "utf8" })
    assert.equal(old.status, 0, old.stderr)
    const smoke = readFileSync(join(root, "scripts/release-smoke.sh"), "utf8")
    const invocation = smoke.split("\n").find(line => line.includes("native-runtime-identity.mjs\" verify"))
    assert.ok(invocation, "canonical smoke must invoke the identity owner")
    const script = join(f.scratch, "new-smoke.sh")
    writeFileSync(script, `set -euo pipefail\nSCRIPT_DIR=${quote(join(root, "scripts"))}\nAPP_PATH=${quote(f.app)}\nMANIFEST_PATH=${quote(manifest)}\n${invocation}\n`)
    const current = spawnSync("bash", [script], { encoding: "utf8" })
    assert.equal(current.status, 1, current.stdout)
    assert.match(current.stderr, /unbound protocol projection/)
  } finally { f.cleanup() }
})

test("actual packaging segment measures after child signing and before the parent seal", () => {
  const f = fixture()
  try {
    const sourceRoot = join(f.scratch, "source")
    const write = (path, data) => {
      mkdirSync(dirname(join(sourceRoot, path)), { recursive: true })
      writeFileSync(join(sourceRoot, path), data)
    }
    write("VERSION", "0.2.14\n")
    write(".harn-version", "v0.10.185\n")
    write("crates/burin-tui/Cargo.lock", `[[package]]\nname = "harn-vm"\nversion = "0.10.185"\nsource = "git+https://github.com/burin-labs/harn?tag=v0.10.185#${harnRevision}"\n`)
    write("Sources/BurinCore/ACP/HarnProtocol.generated.swift", "projection")
    write("scripts/burin-cli-helper-layout.sh", "burin_cli_helper_name=burin-cli\n")
    for (const path of ["scripts/release/check-harn-tag-alignment.ts", "scripts/generate-protocol-bindings.ts"]) {
      const args = path.includes("tag-alignment") ? [] : ["--check"]
      write(path, `if (JSON.stringify(process.argv.slice(2)) !== ${JSON.stringify(JSON.stringify(args))}) process.exit(9);\nif (process.env.FIXTURE_REFUSE_OWNER === ${JSON.stringify(path)}) process.exit(8)\n`)
    }
    write("scripts/release/seal-native-runtime.ts", `import { sealNativeRuntimeFromSource } from ${JSON.stringify(pathToFileURL(join(root, "scripts/release/seal-native-runtime.ts")).href)};\nsealNativeRuntimeFromSource(process.argv[2], process.argv[3]);\n`)
    const git = (...args) => execFileSync("git", ["-C", sourceRoot, ...args], { encoding: "utf8" }).trim()
    git("init", "-q")
    git("add", ".")
    git("-c", "core.hooksPath=/dev/null", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
      "commit", "--no-gpg-sign", "-qm", "source fixture")
    f.metadata.gitSha = git("rev-parse", "HEAD")
    f.writeMetadata()
    const frameworks = join(f.app, "Contents/Frameworks")
    mkdirSync(frameworks)
    writeFileSync(join(frameworks, "fixture.dylib"), "fixture")
    const build = readFileSync(join(root, "scripts/build-release.sh"), "utf8")
    const segment = build.slice(build.indexOf("\n# Sign\n"), build.indexOf("\nnotarize_release_path()"))
    assert.ok(segment.length > 0)
    const script = join(f.scratch, "signing-order.sh")
    const phases = join(f.scratch, "signing-phases.txt")
    const signingScript = sign => `set -euo pipefail
source ${quote(join(root, "scripts/host-core/bundle.sh"))}
SIGN=${sign}
PROJECT_ROOT=${quote(sourceRoot)}
APP_PATH=${quote(f.app)}
HELPERS=${quote(dirname(f.binary))}
APP_BIN=${quote(dirname(f.receipt))}
FRAMEWORKS=${quote(frameworks)}
burin_cli_helper_name=burin-cli
FULL_IDENTITY=fixture
CHILD_ENTITLEMENTS=fixture
ENTITLEMENTS=fixture
APP_NAME=fixture
TEAM_ID=fixture
IDENTITY=fixture
security() { printf '%s\\n' '1) fixture "fixture"'; }
codesign() {
  local last="\${!#}"
  if [[ "$1" == --verify ]]; then
    [[ " $* " == *' --deep '* && " $* " == *' --strict '* ]] || return 97
    printf 'verify\\n' >> ${quote(phases)}
    return
  fi
  if [[ "$last" == "$HELPERS/burin-cli" ]]; then
    printf 'child\\n' >> ${quote(phases)}
    printf '\\n// simulated signature\\n' >> "$last"
  elif [[ "$last" == "$APP_PATH" ]]; then
    node ${quote(module)} record "$APP_PATH" >/dev/null
    printf 'parent\\n' >> ${quote(phases)}
  fi
}
sparkle_framework_sign() { :; }
${segment}
`
    for (const sign of [false, true]) {
      writeFileSync(phases, "")
      writeFileSync(script, signingScript(sign))
      const signed = spawnSync("bash", [script], { encoding: "utf8" })
      assert.equal(signed.status, 0, signed.stderr)
      assert.equal(readFileSync(phases, "utf8"), "child\nparent\nverify\n", `SIGN=${sign}`)
      const identity = JSON.parse(readFileSync(f.receipt, "utf8"))
      assert.equal(identity.binary.sha256, sha(readFileSync(f.binary)))
      assert.equal(identity.burin.gitSha, f.metadata.gitSha)
    }
    for (const owner of ["scripts/release/check-harn-tag-alignment.ts", "scripts/generate-protocol-bindings.ts"]) {
      const refused = spawnSync("bash", [script], { encoding: "utf8", env: { ...process.env, FIXTURE_REFUSE_OWNER: owner } })
      assert.equal(refused.status, 1, refused.stdout)
      assert.match(refused.stderr, /owner did not qualify/)
    }
    write("VERSION", "0.2.99\n")
    const dirty = spawnSync("bash", [script], { encoding: "utf8" })
    assert.equal(dirty.status, 1, dirty.stdout)
    assert.match(dirty.stderr, /source is dirty/)
  } finally { f.cleanup() }
})

test("packaging skips absent default notices only for a local build", () => {
  const f = fixture()
  try {
    const source = join(f.scratch, "source")
    mkdirSync(join(source, "scripts/release"), { recursive: true })
    const verified = join(f.scratch, "verified")
    writeFileSync(join(source, "scripts/release/third-party-notices.mjs"), `import { readFileSync, writeFileSync } from "node:fs";
if (process.argv[2] !== "verify") process.exit(99);
writeFileSync(${JSON.stringify(verified)}, "reached");
if (readFileSync(process.argv[3], "utf8") !== "canonical") process.exit(77);
`)
    const build = readFileSync(join(root, "scripts/build-release.sh"), "utf8")
    const segment = build.slice(build.indexOf("# Third-party license notices"), build.indexOf("# Copy PkgInfo"))
    assert.ok(segment.length > 0)
    const notices = join(f.scratch, "notices.txt")
    const staged = join(dirname(f.receipt), "THIRD-PARTY-NOTICES.txt")
    const script = join(f.scratch, "notices.sh")
    const run = ({ sign = false, dmg = false, explicit = false } = {}) => {
      rmSync(verified, { force: true })
      rmSync(staged, { force: true })
      writeFileSync(script, `set -euo pipefail
PROJECT_ROOT=${quote(source)}
RESOURCES=${quote(dirname(f.receipt))}
THIRD_PARTY_NOTICES=${quote(notices)}
SIGN=${sign}
CREATE_DMG=${dmg}
${explicit ? `export BURIN_THIRD_PARTY_NOTICES=${quote(notices)}` : "unset BURIN_THIRD_PARTY_NOTICES"}
${segment}
`)
      return spawnSync("bash", [script], { encoding: "utf8" })
    }
    const skipped = run()
    assert.equal(skipped.status, 0, skipped.stderr)
    assert.match(skipped.stdout, /[Ss]kipped.*local build/)
    assert.throws(() => readFileSync(verified), /ENOENT/)
    assert.throws(() => readFileSync(staged), /ENOENT/)
    for (const strict of [{ sign: true }, { dmg: true }, { explicit: true }]) {
      assert.notEqual(run(strict).status, 0)
      assert.equal(readFileSync(verified, "utf8"), "reached")
      assert.throws(() => readFileSync(staged), /ENOENT/)
    }
    writeFileSync(notices, "canonical")
    assert.equal(run().status, 0)
    assert.equal(readFileSync(verified, "utf8"), "reached")
    assert.equal(readFileSync(staged, "utf8"), "canonical")
    writeFileSync(notices, "stale")
    assert.equal(run().status, 77)
    assert.throws(() => readFileSync(staged), /ENOENT/)
  } finally { f.cleanup() }
})

test("existing release-alignment CLI binds a tag-only lockfile's full resolved revision", () => {
  const f = fixture()
  try {
    const source = join(f.scratch, "tag-only")
    const bin = join(f.scratch, "bin")
    mkdirSync(source)
    mkdirSync(bin)
    mkdirSync(join(source, "crates/burin-tui"), { recursive: true })
    writeFileSync(join(source, ".harn-version"), "v0.10.185\n")
    const lock = revision => writeFileSync(join(source, "crates/burin-tui/Cargo.lock"), `[[package]]\nname = "harn-vm"\nversion = "0.10.185"\nsource = "git+https://github.com/burin-labs/harn?tag=v0.10.185#${revision}"\n`)
    lock(harnRevision)
    writeFileSync(join(bin, "git"), `#!${process.execPath}\nconsole.log(${JSON.stringify(`${harnRevision}\trefs/tags/v0.10.185`)});\n`, { mode: 0o755 })
    const invoke = args => spawnSync(process.execPath,
      ["--experimental-strip-types", "--no-warnings", join(root, "scripts/release/check-harn-tag-alignment.ts"), ...args],
      { cwd: source, encoding: "utf8", env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } })
    const correct = invoke([])
    assert.equal(correct.status, 0, correct.stderr)
    lock("c".repeat(40))
    const wrong = invoke([])
    assert.equal(wrong.status, 1, wrong.stdout)
    assert.match(wrong.stderr, /resolves to.*but.*is/)
    rmSync(join(source, "crates/burin-tui/Cargo.lock"))
    assert.equal(invoke([]).status, 1, "an absent resolver is not a measured match")
    writeFileSync(join(source, "crates/burin-tui/Cargo.lock"), "")
    assert.equal(invoke([]).status, 1, "an empty resolver is not a measured match")
    lock("invalid")
    assert.equal(invoke([]).status, 1)
    lock(harnRevision)
    writeFileSync(join(source, ".harn-revision"), "c".repeat(40))
    const sourcePin = invoke([])
    assert.equal(sourcePin.status, 1)
    assert.match(sourcePin.stderr, /one complete matching resolved Harn source/)
    writeFileSync(join(source, ".harn-revision"), "")
    assert.equal(invoke([]).status, 1, "a malformed explicit pin must refuse")
  } finally { f.cleanup() }
})

for (const entry of [
  { name: "native-runtime-identity.mjs", refusal: /Native runtime identity refused:.*ENOENT/,
    exportName: "verifyNativeRuntimeIdentity" },
  { name: "seal-native-runtime.ts", refusal: /Native runtime producer refused:.*Command failed/,
    exportName: "sealNativeRuntimeFromSource" },
]) test(`${entry.name}: direct and symlinked refusal with inert library imports`, () => {
  const scratch = mkdtempSync(join(tmpdir(), "burin-native-entrypoint-"))
  try {
    const args = entry.name.endsWith(".mjs")
      ? ["verify", join(scratch, "missing-app"), join(scratch, "missing-manifest")]
      : [join(scratch, "missing-source"), join(scratch, "missing-app")]
    const physical = join(root, "scripts/release", entry.name)
    const alias = join(scratch, entry.name)
    symlinkSync(physical, alias)
    for (const path of [physical, alias]) {
      const result = spawnSync(process.execPath,
        ["--experimental-strip-types", "--no-warnings", path, ...args], { encoding: "utf8" })
      assert.equal(result.status, 1, `${entry.name}: missing inputs must refuse through ${path}`)
      assert.match(result.stderr, entry.refusal, "the real refusal handler must run")
      assert.equal(result.stdout, "")
      const wrapper = join(scratch, "library-import.mjs")
      const source = `import * as library from ${JSON.stringify(pathToFileURL(path).href)};\nif (typeof library[${JSON.stringify(entry.exportName)}] !== "function") throw new Error("missing library export");\nconsole.log("library import reached");\n`
      writeFileSync(wrapper, source)
      const imported = spawnSync(process.execPath,
        ["--experimental-strip-types", "--no-warnings", wrapper], { encoding: "utf8" })
      assert.equal(imported.status, 0, imported.stderr)
      assert.equal(imported.stdout.trim(), "library import reached")
      assert.equal(imported.stderr, "")
      const stdin = spawnSync(process.execPath,
        ["--experimental-strip-types", "--no-warnings", "--input-type=module", "-"],
        { encoding: "utf8", input: source, cwd: scratch })
      assert.equal(stdin.status, 0, stdin.stderr)
      assert.equal(stdin.stdout.trim(), "library import reached")
      assert.equal(stdin.stderr, "")
    }
  } finally { rmSync(scratch, { recursive: true, force: true }) }
})
