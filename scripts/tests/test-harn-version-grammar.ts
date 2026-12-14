#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// One grammar for a Harn version. `scripts/lib/harn-version.ts` owns it; the
// shell and Harn owners restate it byte for byte. Unrelated version grammars
// need a bounded domain or a live registered exception. A hand-rolled pattern
// made a commit pin's pre-release (`v0.10.141-dev`) a parse error in four gates
// that each needed a verdict.

import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { HARN_VERSION_ERE_BODY, parseHarnVersion } from "../lib/harn-version.ts"

const ROOT_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..")

const ACCEPTED = [
  "v0.10.141",
  "0.10.141",
  "v0.10.141-dev",
  "v0.10.135-rc.1",
  "v1.0.0-alpha-1.0",
  "v1.2.3+build.7",
  "v1.2.3-rc.1+build.7",
]

const REFUSED = [
  "",
  "latest",
  "v0.10",
  "v1.2.3.4",
  "v01.2.3",
  "v0.10.135-",
  "v0.10.135-rc..1",
  "v0.10.135-rc.01",
  "v1.2.3+",
  "v0.10.141 extra",
  "V0.10.141",
]

// Three-part version patterns that are not a Harn version, each with its reason.
const OTHER_VERSION_PATTERNS: Record<string, string> = {
  ".github/workflows/bump-homebrew.yml": "Burin's own release tag",
  ".github/workflows/bump-scoop.yml": "Burin's own release tag",
  ".github/workflows/publish-public-release.yml": "Burin's own release tag",
  ".github/workflows/release.yml": "Burin's own release version",
  "scripts/check-swiftlint-pin.harn": "the SwiftLint pin",
  "scripts/compiler-cache.ts": "the independently checksum-pinned Kache release",
  "scripts/fetch-harn.sh": "the Rust toolchain channel",
  "scripts/fleet/check-rust-default-toolchain.sh": "the Rust toolchain channel",
  "scripts/lib/diagnose-env.harn": "developer tool versions in a project",
  "scripts/lib/local-runtime-config.harn": "an IPv4 loopback address",
  "scripts/release/plan-green-tag.sh": "Burin's own release version",
  "scripts/release/native-artifact-checkpoint.mjs": "Burin's own release tag bound to its signed artifacts",
  "scripts/release/release-tag.mjs": "Burin's own release tag for install receipts",
  "scripts/release/third-party-notices.mjs": "versions reported by third-party bundles, not Harn releases",
  "scripts/tests/fixtures/harn-consumer-observer/consumer-observer-6b212bc507d2b6481613cc0915c1a9c19699f801.mjs":
    "Harn's own vendored observer source, kept byte-identical",
}

const THREE_PART = /(\\{1,2}d\+|\[0-9\]\+)\\{1,2}\.(\\{1,2}d\+|\[0-9\]\+)\\{1,2}\.(\\{1,2}d\+|\[0-9\]\+)/

type VersionPatternDomain = "package-manager-locator" | "unclassified"

function versionPatternDomain(pattern: string): VersionPatternDomain {
  return pattern.startsWith("^pnpm@") && pattern.endsWith("$") && !pattern.includes("|")
    ? "package-manager-locator" : "unclassified"
}

function hasUnownedVersionPattern(source: string): boolean {
  // Mask only a whole manager-prefixed literal, never its containing file.
  const literals = /"\^pnpm@(?:\\.|[^"\\])*"|\/\^pnpm@(?:\\.|[^/\\\r\n])*\/[a-z]*/g
  const unclassified = source.replace(literals, literal => {
    let pattern: string
    try {
      pattern = literal.startsWith('"') ? JSON.parse(literal) as string : literal.slice(1, literal.lastIndexOf("/"))
    } catch {
      return literal
    }
    return versionPatternDomain(pattern) === "package-manager-locator" ? "" : literal
  })
  return THREE_PART.test(unclassified)
}

for (const owner of [".github/actions/setup-pnpm/install.mjs", "scripts/lib/pinned-package-launcher.harn"]) {
  const source = fs.readFileSync(path.join(ROOT_DIR, owner), "utf8")
  assert(THREE_PART.test(source), `${owner}: the broad classifier must see the real pattern`)
  assert(!hasUnownedVersionPattern(source), `${owner}: a pnpm locator is not a Harn version`)
  const duplicate = owner.endsWith(".harn")
    ? String.raw`const HARN = "^[0-9]+\\.[0-9]+\\.[0-9]+$"`
    : String.raw`const HARN = /^v?(\d+\.\d+\.\d+)$/`
  assert(hasUnownedVersionPattern(source + "\n" + duplicate),
    `${owner}: the manager grammar must not hide a neighboring Harn duplicate`)
}
assert(hasUnownedVersionPattern(String.raw`const HARN = /^v?(\d+\.\d+\.\d+)$/`))
assert(hasUnownedVersionPattern(String.raw`const HARN = "^[0-9]+\\.[0-9]+\\.[0-9]+$"`))
assert(hasUnownedVersionPattern(String.raw`const MIXED = /^pnpm@(\d+\.\d+\.\d+)$|^v?(\d+\.\d+\.\d+)$/`),
  "a Harn alternative cannot borrow the manager prefix")

function shellAccepts(value: string): boolean {
  const result = spawnSync(
    "/bin/bash",
    ["-c", '. scripts/lib/harn-version.sh && harn_normalize_version "$1"', "bash", value],
    { cwd: ROOT_DIR, encoding: "utf8" },
  )
  if (result.status === 0) {
    assert.equal(result.stdout, `${value.replace(/^v/, "")}\n`, `shell normalization of ${value}`)
  }
  return result.status === 0
}

function projectedLiteral(file: string, pattern: RegExp): string {
  const match = pattern.exec(fs.readFileSync(path.join(ROOT_DIR, file), "utf8"))
  assert.ok(match, `${file} no longer declares HARN_VERSION_ERE_BODY`)
  return match[1]
}

// The owner decides every vector.
for (const value of ACCEPTED) {
  assert.notEqual(parseHarnVersion(value), null, `owner refused ${value}`)
}
for (const value of REFUSED) {
  assert.equal(parseHarnVersion(value), null, `owner accepted ${value}`)
}
assert.deepEqual(parseHarnVersion("v0.10.141-dev")?.parts, [0, 10, 141])
assert.equal(parseHarnVersion("0.10.141-dev", true), null)

// The shell owner restates the grammar byte for byte and decides the same way.
assert.equal(
  projectedLiteral("scripts/lib/harn-version.sh", /^HARN_VERSION_ERE_BODY='([^']*)'$/m),
  HARN_VERSION_ERE_BODY,
)
for (const value of ACCEPTED) {
  assert.ok(shellAccepts(value), `shell refused ${value}`)
}
for (const value of REFUSED) {
  assert.ok(!shellAccepts(value), `shell accepted ${value}`)
}

// The Harn owner restates it too, once its string escapes are read.
assert.equal(
  JSON.parse(
    `"${projectedLiteral(
      "scripts/lib/harn-version.harn",
      /pub const HARN_VERSION_ERE_BODY: string =\s*"((?:[^"\\]|\\.)*)"/,
    )}"`,
  ),
  HARN_VERSION_ERE_BODY,
)

// No other script spells its own version pattern, and every exception is live.
const tracked = execFileSync("git", ["ls-files", "-z", "--", "scripts", ".github"], {
  cwd: ROOT_DIR,
  encoding: "utf8",
})
  .split("\0")
  .filter((file) => file !== "" && fs.statSync(path.join(ROOT_DIR, file), { throwIfNoEntry: false })?.isFile())
const spelled = tracked
  .filter((file) => file !== "scripts/tests/test-harn-version-grammar.ts")
  .filter((file) => hasUnownedVersionPattern(fs.readFileSync(path.join(ROOT_DIR, file), "utf8")))
  .sort()
assert.deepEqual(
  spelled.filter((file) => !(file in OTHER_VERSION_PATTERNS)),
  [],
  "read a Harn version through scripts/lib/harn-version.{ts,sh,harn} instead of a new pattern",
)
assert.deepEqual(
  Object.keys(OTHER_VERSION_PATTERNS)
    .filter((file) => !spelled.includes(file))
    .sort(),
  [],
  "an exception no longer spells a version pattern; remove it",
)

console.log(`harn version grammar: ${ACCEPTED.length + REFUSED.length} vectors, ${spelled.length} exceptions`)
