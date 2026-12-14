#!/usr/bin/env node

// Behavioral coverage for the HARN_ environment-namespace guard.
//
// The outage happened because Burin parked its own knobs inside Harn's
// reserved `HARN_` namespace. The guard added to stop that regrowing was itself
// blind to the two forms that caused the outage — shell parameter expansion
// (`${HARN_X:-}`) and command-prefix assignment (`HARN_X=1 cmd`) — so it
// reported green while fourteen unregistered names were live.
//
// These cases pin both directions. Each builds a throwaway git repo and runs
// the real checker against it via its `--root` seam, so the assertions are
// about the shipped exit code CI keys on, not a re-implementation of the rules.
// Ownership is probed against the pinned runtime, exactly as in production.

import { execFileSync, spawnSync } from "node:child_process"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import process from "node:process"

const here = path.dirname(new URL(import.meta.url).pathname)
const repoRoot = path.resolve(here, "..", "..")
const CHECKER = path.resolve(repoRoot, "scripts", "check-harn-env-namespace.ts")
const HARN_BINARY = path.resolve(repoRoot, "Sources/BurinCore/Resources/bin/harn")

/**
 * A name Harn cannot own. If the runtime ever started accepting it these cases
 * would silently stop testing anything, so `verifyProbeSeparates` asserts the
 * separation before any case runs.
 */
const UNREGISTERED = "HARN_GUARD_FIXTURE_NOT_A_REAL_KNOB"
/** Owned by the pinned runtime — the negative control. */
const REGISTERED = "HARN_HOST_PROVIDERS_CONFIG"

let failures = 0

function check(label: string, condition: boolean, detail = ""): void {
  if (condition) {
    process.stdout.write(`ok - ${label}\n`)
    return
  }
  failures += 1
  process.stderr.write(`not ok - ${label}${detail ? `\n    ${detail}` : ""}\n`)
}

/** Runs the real guard against a fixture tree containing tracked files. */
function runGuard(
  files: Record<string, string>,
  checker = CHECKER,
): { code: number; out: string } {
  const root = mkdtempSync(path.join(tmpdir(), "harn-env-guard-"))
  try {
    // A known-scanned control proves the checker reached a real surface. Without
    // it, a missing product path could fail only through the empty-surface guard
    // and make an undetected violation look like a successful falsifier.
    const controlledFiles = { "scripts/.harn-env-guard-control": "control\n", ...files }
    for (const [relativePath, body] of Object.entries(controlledFiles)) {
      const absolutePath = path.join(root, relativePath)
      mkdirSync(path.dirname(absolutePath), { recursive: true })
      writeFileSync(absolutePath, body)
    }
    // The guard reads `git ls-files`, so every fixture must be tracked.
    execFileSync("git", ["init", "-q"], { cwd: root })
    execFileSync("git", ["add", "-A"], { cwd: root })
    const result = spawnSync(
      process.execPath,
      [
        "--experimental-strip-types",
        "--no-warnings",
        checker,
        "--root",
        root,
        "--harn-binary",
        HARN_BINARY,
      ],
      { encoding: "utf8" },
    )
    return { code: result.status ?? -1, out: `${result.stdout}${result.stderr}` }
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
}

function runShellGuard(shellBody: string): { code: number; out: string } {
  return runGuard({ "scripts/fixture.sh": `#!/usr/bin/env bash\n${shellBody}\n` })
}

/**
 * The whole suite is meaningless if the runtime probe cannot tell an owned name
 * from an unowned one — every case would pass for the wrong reason.
 */
function verifyProbeSeparates(): void {
  const unregistered = spawnSync(HARN_BINARY, ["--version"], {
    env: { ...process.env, [UNREGISTERED]: "1" },
    encoding: "utf8",
  })
  const registered = spawnSync(HARN_BINARY, ["--version"], {
    env: { ...process.env, [REGISTERED]: "1" },
    encoding: "utf8",
  })
  if (unregistered.status === 0 || registered.status !== 0) {
    process.stderr.write(
      "not ok - runtime probe cannot separate owned from unowned names; " +
        `${UNREGISTERED} exited ${unregistered.status}, ${REGISTERED} exited ${registered.status}. ` +
        "Refusing to report a pass.\n",
    )
    process.exit(1)
  }
  process.stdout.write("ok - runtime probe separates an owned name from an unowned one\n")
}

verifyProbeSeparates()

const upstreamBootstrap = runGuard({
  ".github/actions/fetch-harn/vendor/scripts/bootstrap-harn.sh": `export ${UNREGISTERED}=1\n`,
  ".github/actions/fetch-harn/vendor/.github/actions/setup-harn/action.yml": `  ${UNREGISTERED}: value\n`,
})
check("does not classify projected Harn bootstrap sources as Burin-owned", upstreamBootstrap.code === 0)

const nearbyBurinSource = runGuard({
  ".github/actions/fetch-harn/vendor/other/bootstrap-harn.sh": `export ${UNREGISTERED}=1\n`,
})
check(
  "still flags a Burin-owned name in a neighboring file",
  nearbyBurinSource.code === 1 && nearbyBurinSource.out.includes(UNREGISTERED),
)

// --- Positive: the two forms that caused #5679 must be flagged ---------------

const expansion = runShellGuard(`echo "\${${UNREGISTERED}:-}"`)
check(
  "flags an unregistered name read by shell parameter expansion",
  expansion.code === 1 && expansion.out.includes(UNREGISTERED),
  `exit=${expansion.code} out=${expansion.out.trim()}`,
)

const prefix = runShellGuard(`${UNREGISTERED}=1 true`)
check(
  "flags an unregistered name used as a command prefix",
  prefix.code === 1 && prefix.out.includes(UNREGISTERED),
  `exit=${prefix.code} out=${prefix.out.trim()}`,
)

// --- Negative: over-matching would red `lint` for everyone -------------------

const ownedExpansion = runShellGuard(`echo "\${${REGISTERED}:-}"`)
check(
  "does not flag a Harn-owned name read by parameter expansion",
  ownedExpansion.code === 0,
  `exit=${ownedExpansion.code} out=${ownedExpansion.out.trim()}`,
)

const ownedPrefix = runShellGuard(`${REGISTERED}=x true`)
check(
  "does not flag a Harn-owned name used as a command prefix",
  ownedPrefix.code === 0,
  `exit=${ownedPrefix.code} out=${ownedPrefix.out.trim()}`,
)

const localVariable = runShellGuard(`${UNREGISTERED}=1\necho "\${${UNREGISTERED}}"`)
check(
  "does not flag a shell local the file assigns before reading",
  localVariable.code === 0,
  `exit=${localVariable.code} out=${localVariable.out.trim()}`,
)

const fallbackBeforeAssignment = runShellGuard(
  `if [[ -z "\${${UNREGISTERED}:-}" ]]; then\n  ${UNREGISTERED}=fallback\nfi`,
)
check(
  "flags a caller-supplied shell name read before its local fallback assignment",
  fallbackBeforeAssignment.code === 1 && fallbackBeforeAssignment.out.includes(UNREGISTERED),
  `exit=${fallbackBeforeAssignment.code} out=${fallbackBeforeAssignment.out.trim()}`,
)

// --- Product trees: match environment positions, not bare protocol tokens ---

const swiftEnvironment = runGuard({
  "Sources/BurinApp/Fixture.swift":
    `let value = ProcessInfo.processInfo.environment["${UNREGISTERED}"]\n`,
})
check(
  "flags an unregistered name read from the Swift process environment",
  swiftEnvironment.code === 1 && swiftEnvironment.out.includes(UNREGISTERED),
  `exit=${swiftEnvironment.code} out=${swiftEnvironment.out.trim()}`,
)

const rustEnvironment = runGuard({
  "crates/fixture/src/lib.rs": `fn value() { std::env::var("${UNREGISTERED}"); }\n`,
})
check(
  "flags an unregistered name read from the Rust process environment",
  rustEnvironment.code === 1 && rustEnvironment.out.includes(UNREGISTERED),
  `exit=${rustEnvironment.code} out=${rustEnvironment.out.trim()}`,
)

const npmEnvironment = runGuard({
  "npm/fixture/index.mjs": `const value = process.env.${UNREGISTERED}\n`,
})
check(
  "flags an unregistered name read from the npm process environment",
  npmEnvironment.code === 1 && npmEnvironment.out.includes(UNREGISTERED),
  `exit=${npmEnvironment.code} out=${npmEnvironment.out.trim()}`,
)

const portalEnvironmentRecord = runGuard({
  "burin-portal/src/fixture.ts":
    `spawn("true", [], { env: { ...process.env, ${UNREGISTERED}: "1" } })\n`,
})
check(
  "flags an unregistered name written into a product env record",
  portalEnvironmentRecord.code === 1 && portalEnvironmentRecord.out.includes(UNREGISTERED),
  `exit=${portalEnvironmentRecord.code} out=${portalEnvironmentRecord.out.trim()}`,
)

const protocolConstants = runGuard({
  "Sources/BurinCore/ACP/Fixture.swift": [
    `let HARN_AGENT_EVENT_KIND_FIXTURE = "agent.fixture"`,
    `let prefix = "HARN_LLM_"`,
    "",
  ].join("\n"),
})
check(
  "does not flag generated protocol constants or family-prefix literals",
  protocolConstants.code === 0,
  `exit=${protocolConstants.code} out=${protocolConstants.out.trim()}`,
)

// --- Vacuity: an empty surface must throw, not pass --------------------------

const emptyRoot = mkdtempSync(path.join(tmpdir(), "harn-env-guard-empty-"))
try {
  const empty = spawnSync(
    process.execPath,
    [
      "--experimental-strip-types",
      "--no-warnings",
      CHECKER,
      "--root",
      emptyRoot,
      "--harn-binary",
      HARN_BINARY,
    ],
    { encoding: "utf8" },
  )
  check(
    "refuses to pass when no scan path exists",
    empty.status !== 0,
    `exit=${empty.status} out=${`${empty.stdout}${empty.stderr}`.trim()}`,
  )
} finally {
  rmSync(emptyRoot, { recursive: true, force: true })
}

process.exit(failures === 0 ? 0 : 1)
