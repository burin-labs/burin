#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// The bundle's two likely defects: an off-by-one at a pre-release boundary
// (a `-dev` pin sits before its release), and an unread breaking-PR list that
// renders like an empty one.

import assert from "node:assert/strict"
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { lint } from "markdownlint/sync"

import {
  migrationSection,
  pullRequestNumbers,
  renderHarnMigrationBundle,
  selectChangelogSections,
} from "../lib/harn-migration-bundle.ts"
import { parseHarnVersion, type HarnVersion } from "../lib/harn-version.ts"
import {
  GIT_TRANSIENT_MAX_ATTEMPTS,
  gitWithTransientRetry,
  isTransientGitTransportFailure,
  TransientReadExhausted,
} from "../lib/transient-read-retry.ts"

function v(text: string): HarnVersion {
  const version = parseHarnVersion(text)
  if (version === null) throw new Error(text)
  return version
}

const changelog = [
  "# Changelog",
  "",
  "## v0.10.143",
  "- c143",
  "## v0.10.142",
  "- c142",
  "## v0.10.141",
  "- c141",
  "",
].join("\n")
const versions = (from: string, to: string) =>
  selectChangelogSections(changelog, v(from), v(to)).map((section) => section.version)

assert.deepEqual(versions("v0.10.141", "v0.10.143"), ["v0.10.143", "v0.10.142"])
assert.deepEqual(versions("v0.10.142", "v0.10.143-dev"), [], "a -dev target precedes its release")
assert.deepEqual(versions("v0.10.142-dev", "v0.10.143"), ["v0.10.143", "v0.10.142"], "a -dev source precedes its release")
assert.equal(selectChangelogSections(changelog, v("v0.10.141"), v("v0.10.142"))[0].body, "- c142")

assert.equal(migrationSection("## Summary\nx\n## Migration\nRename `a` to `b`.\n## Risk\ny"), "Rename `a` to `b`.")
assert.equal(migrationSection("## Summary\nno migration"), null)
assert.deepEqual([...pullRequestNumbers(["[VM] Fix (#12)", "Release v1 (#13)", "No number"])], [12, 13])

const end = { version: v("v0.10.143"), revision: "a".repeat(40) }
const base = { from: end, to: { ...end, revision: "b".repeat(40) }, changelogSections: [], fragments: [] }
const unread = renderHarnMigrationBundle({ ...base, breaking: { unread: "401 Unauthorized" } })
const none = renderHarnMigrationBundle({ ...base, breaking: [] })
assert.match(unread, /UNREAD: .*401 Unauthorized/)
assert.doesNotMatch(unread, /No merged pull request/)
assert.match(none, /No merged pull request in this range is labelled `breaking`/)
assert.match(none, new RegExp(`From revision: ${"a".repeat(40)}\nTo revision: ${"b".repeat(40)}`))

// Two releases in one range each carry `### Fixed`. Nested under their version
// they are cousins, not siblings, so the bundle passes MD024 (siblings only).
const twoReleases = renderHarnMigrationBundle({
  ...base,
  breaking: [],
  changelogSections: [
    { version: "v0.10.153", body: "### Fixed\n\n- a" },
    { version: "v0.10.151", body: "### Fixed\n\n- b" },
  ],
})
assert.match(twoReleases, /### v0\.10\.153\n\n#### Fixed\n\n- a/)
assert.match(twoReleases, /### v0\.10\.151\n\n#### Fixed\n\n- b/)
assert.doesNotMatch(twoReleases, /^### Fixed/m)

// Release 159 closed list-item fences directly before the next item. The
// bundle must satisfy repository Markdown lint while preserving code bytes.
const example = "  ```harn\n  const before = 1\n\n\n  const after = 2\n  ```"
const sourceBody = `- Example:\n\n${example}\n- Next item`
assert(lint({ strings: { source: sourceBody }, config: { default: false, MD031: true } }).source.length > 0)
const spaced = renderHarnMigrationBundle({
  ...base,
  breaking: [{ number: 1, title: "A breaking change", migration: null }],
  fragments: [{ path: "changelog.d/1.fixed.md", body: "A fragment.\n\n\n" }],
  changelogSections: [{ version: "v0.10.159", body: sourceBody }],
})
assert.deepEqual(lint({
  strings: { bundle: spaced },
  config: { MD013: false, MD024: { siblings_only: true }, MD034: false },
}).bundle, [], "the rendered release bundle passes the repository Markdown rules")
assert(spaced.includes(example), "blank lines inside code examples survive normalization")
assert(spaced.includes(`${example}\n\n- Next item`), "the next item is separated from the closing fence")

const relativeLink = "[monitor reference](../docs/src/stdlib/monitors.md)"
const importedLinks = renderHarnMigrationBundle({
  ...base,
  breaking: [],
  fragments: [{
    path: "changelog.d/1.changed.md",
    body: `${relativeLink}\n\n\`\`\`md\n${relativeLink}\n\`\`\``,
  }],
})
assert(importedLinks.includes(`[monitor reference](https://github.com/burin-labs/harn/blob/${base.to.revision}/docs/src/stdlib/monitors.md)`))
assert(importedLinks.includes(`\`\`\`md\n${relativeLink}\n\`\`\``))

// The bundle's fetch is the step that went red on a refused connect
// (run 36940918300). A transient transport failure is asked again a bounded
// number of times; the remote's own answer is never asked again.
{
  const connect = "fatal: unable to access 'https://github.com/burin-labs/harn.git/': " +
    "Failed to connect to github.com port 443 after 133287 ms: Couldn't connect to server"
  const missingRef = "fatal: couldn't find remote ref refs/tags/v9.9.9"
  assert.equal(isTransientGitTransportFailure(connect), true)
  assert.equal(isTransientGitTransportFailure("fatal: unable to access 'x': Could not resolve host: github.com"), true)
  assert.equal(isTransientGitTransportFailure("error: RPC failed; HTTP 403 curl 22 The requested URL returned error: 403"), false)
  assert.equal(isTransientGitTransportFailure(missingRef), false)
  assert.equal(
    isTransientGitTransportFailure(
      "fatal: unable to access https://github.com/burin-labs/harn.git/: " +
        "RPC failed; curl 22 The requested URL returned error: 403",
    ),
    false,
    "curl's generic RPC wrapper around a 4xx is still the remote answering",
  )
  assert.equal(isTransientGitTransportFailure("error: RPC failed; curl 56 Recv failure: Connection reset by peer"), true)
  assert.equal(isTransientGitTransportFailure("error: RPC failed; curl 56 Recv failure: Connection was reset"), true)
  assert.equal(isTransientGitTransportFailure("error: RPC failed; curl 18 transfer closed with outstanding read data remaining"), true)
  assert.equal(isTransientGitTransportFailure("error: RPC failed; curl 22 HTTP/2 503"), true)
  const permanentFailures = [
    "error: RPC failed; curl 22 HTTP 403",
    "error: RPC failed; curl 22 HTTP/2 401",
    "error: RPC failed; curl 60 SSL peer certificate cannot be authenticated with given CA certificates",
    "fatal: Authentication failed; Connection reset by peer",
    "error: RPC failed; curl 22 HTTP/1.1 403; early EOF",
    "error: RPC failed; curl 22",
  ]
  for (const failure of permanentFailures) {
    assert.equal(isTransientGitTransportFailure(failure), false, failure)
  }

  const bin = mkdtempSync(join(tmpdir(), "burin-git-retry-"))
  const calls = join(bin, "calls")
  // FAILURES transient failures, then success; or a definitive refusal.
  writeFileSync(join(bin, "git"), [
    "#!/bin/sh",
    `printf "x\\n" >> "${calls}"`,
    `n=$(wc -l < "${calls}")`,
    `if [ -n "$DEFINITIVE" ]; then echo "$DEFINITIVE" >&2; exit 128; fi`,
    `if [ "$n" -le "$FAILURES" ]; then echo "$TRANSIENT" >&2; exit 128; fi`,
    "echo fetched",
  ].join("\n"))
  chmodSync(join(bin, "git"), 0o755)
  const previousBackoff = process.env.BURIN_TRANSIENT_FIRST_BACKOFF_MS
  process.env.BURIN_TRANSIENT_FIRST_BACKOFF_MS = "10"
  const run = (extra: Record<string, string>): string => gitWithTransientRetry(["fetch", "origin"], {
    env: { ...process.env, PATH: `${bin}:${process.env.PATH ?? ""}`, TRANSIENT: connect, FAILURES: "0", ...extra },
  })
  const attempts = (): number => readFileSync(calls, "utf8").trim().split("\n").length
  try {
    writeFileSync(calls, "")
    assert.equal(run({ FAILURES: "1" }).trim(), "fetched", "one refused connect is recovered")
    assert.equal(attempts(), 2)

    writeFileSync(calls, "")
    assert.throws(() => run({ FAILURES: "99" }), TransientReadExhausted, "a persistent outage fails closed")
    assert.equal(attempts(), GIT_TRANSIENT_MAX_ATTEMPTS)

    writeFileSync(calls, "")
    assert.throws(
      () => run({ DEFINITIVE: missingRef }),
      (error: unknown) => !(error instanceof TransientReadExhausted),
      "a missing ref is the remote answering",
    )
    assert.equal(attempts(), 1)
    for (const failure of permanentFailures) {
      writeFileSync(calls, "")
      assert.throws(
        () => run({ DEFINITIVE: failure }),
        (error: unknown) => !(error instanceof TransientReadExhausted),
        failure,
      )
      assert.equal(attempts(), 1, "a definitive or unrecognized failure must not be retried")
    }
  } finally {
    if (previousBackoff === undefined) delete process.env.BURIN_TRANSIENT_FIRST_BACKOFF_MS
    else process.env.BURIN_TRANSIENT_FIRST_BACKOFF_MS = previousBackoff
    rmSync(bin, { recursive: true, force: true })
  }
}

console.log("harn migration bundle: boundary, migration, unread, nesting, and transport retry cases pass")
