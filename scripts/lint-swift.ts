#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Runs SwiftLint at the one version this repository declares.
//
// WHY THIS WRAPPER EXISTS
// `lint:swift` used to run whatever `swiftlint` happened to be on PATH while
// CI ran a digest-pinned container, so the two owners drifted: Homebrew moved
// to 0.65.1 (which enables `legacy_swiftui_aspect_ratio`) while CI stayed on
// 0.63.2, and every agent lane that ran `pnpm run lint` before opening a PR saw
// three errors CI would never report (#7392). A red a lane did not cause is
// worse than no lint at all, because the next lane learns to ignore it.
//
// Source of truth: repo-root `.swiftlint-version`. The CI container pin reads
// the same file through `scripts/check-swiftlint-pin.harn`.
//
// Usage: `lint-swift.ts [path...]`. With no paths it lints the whole
// repository (`pnpm run lint:swift`); with paths it lints just those, which is
// how the lint-staged pre-commit runner reaches it. The version gate is the
// same either way, so the hook cannot be a third owner of the version.
//
// `lint-swift.ts --check-version` runs only that gate and lints nothing, which
// is how `scripts/dev-setup.sh` asks the question early without becoming a
// second owner of the answer. It exits 0 when the installed SwiftLint is the
// declared one, 2 when SwiftLint cannot be run at all, and 1 on a mismatch, so
// a caller can tell "absent" from "wrong version".

import { execFileSync, spawnSync } from "node:child_process"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const ROOT_DIR = path.resolve(SCRIPT_DIR, "..")
const VERSION_PATH = path.join(ROOT_DIR, ".swiftlint-version")

const declared = fs.readFileSync(VERSION_PATH, "utf8").trim()
if (declared.length === 0) {
  console.error(`lint-swift: .swiftlint-version is empty (${VERSION_PATH})`)
  process.exit(1)
}

const args = process.argv.slice(2)
const checkVersionOnly = args[0] === "--check-version"
const paths = checkVersionOnly ? args.slice(1) : args
if (checkVersionOnly && paths.length > 0) {
  console.error("lint-swift: --check-version takes no paths")
  process.exit(1)
}

let installed: string
try {
  installed = execFileSync("swiftlint", ["version"], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  }).trim()
} catch (error) {
  console.error(
    `lint-swift: cannot run \`swiftlint version\`: ${(error as Error).message}\n` +
      `  This repository lints Swift with SwiftLint ${declared}.\n` +
      `  Install it with: brew install swiftlint`,
  )
  process.exit(checkVersionOnly ? 2 : 1)
}

if (installed !== declared) {
  console.error(
    "lint-swift: the SwiftLint on PATH is not the version this repository declares.\n" +
      `    ${VERSION_PATH}: ${declared}\n` +
      `    \`swiftlint version\`: ${installed}\n` +
      "  A different version enables or retires rules, so its verdict does not predict CI.\n" +
      `  Fix: install SwiftLint ${declared} (\`brew upgrade swiftlint\`), or change ` +
      ".swiftlint-version\n" +
      "  and rerun `pnpm run check:swiftlint-pin` to repin the CI container to match.",
  )
  process.exit(1)
}

if (checkVersionOnly) {
  console.log(`SwiftLint ${installed} matches .swiftlint-version.`)
  process.exit(0)
}

const result = spawnSync(
  "swiftlint",
  [
    "lint",
    "--strict",
    "--quiet",
    "--cache-path",
    ".build/swiftlint-cache",
    ...paths,
  ],
  { cwd: ROOT_DIR, stdio: "inherit" },
)
if (result.error) {
  console.error(`lint-swift: ${result.error.message}`)
  process.exit(1)
}
process.exit(result.status ?? 1)
