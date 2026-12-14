#!/usr/bin/env -S node --experimental-strip-types --no-warnings

import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

import {
  inspectHarnCargoLock,
  readHarnCargoLockEntries,
} from "../lib/harn-cargo-lock.ts"

let failures = 0
function check(name: string, fn: () => void): void {
  try {
    fn()
    console.log(`  ok  ${name}`)
  } catch (err) {
    failures += 1
    console.error(`FAIL  ${name}`)
    console.error(err instanceof Error ? err.message : String(err))
  }
}

const revisionA = "0123456789abcdef0123456789abcdef01234567"
const revisionB = "89abcdef0123456789abcdef0123456789abcdef"

function lockSource(
  crate: string,
  source: string,
  version = "0.10.50",
): string {
  return [
    "[[package]]",
    `name = "${crate}"`,
    `version = "${version}"`,
    `source = "${source}"`,
    "",
  ].join("\n")
}

function taggedSource(tag: string, revision: string): string {
  return `git+https://github.com/burin-labs/harn?tag=${tag}#${revision}`
}

check("shares repository identity controls with source-linked admission", () => {
  const fixture = JSON.parse(readFileSync(
    new URL("./fixtures/harn-cargo-source-identities.json", import.meta.url),
    "utf8",
  ))
  assert.equal(fixture.cases.length, 15, "the shared identity census must execute")
  for (const row of fixture.cases) {
    const entries = readHarnCargoLockEntries(lockSource("harn-vm", row.source))
    assert.equal(entries.length, row.accepted ? 1 : 0, row.source)
    if (row.accepted) {
      assert.equal(entries[0].resolvedRevision, fixture.revision, row.source)
    }
  }
})

check("reads Harn resolver entries and ignores unrelated git packages", () => {
  const lock =
    lockSource("harn-vm", taggedSource("v0.10.50", revisionA)) +
    lockSource("tree-sitter-harn", taggedSource("v0.10.50", revisionA)) +
    lockSource("unrelated", `git+https://example.com/repo?tag=v1#${revisionB}`)
  assert.deepEqual(
    readHarnCargoLockEntries(lock).map((entry) => ({
      crate: entry.crate,
      requestedPin: entry.requestedPin,
      resolvedRevision: entry.resolvedRevision,
    })),
    [
      {
        crate: "harn-vm",
        requestedPin: { kind: "tag", value: "v0.10.50" },
        resolvedRevision: revisionA,
      },
      {
        crate: "tree-sitter-harn",
        requestedPin: { kind: "tag", value: "v0.10.50" },
        resolvedRevision: revisionA,
      },
    ],
  )
})

check("accepts one realized tag and reports its concrete revision", () => {
  const lock =
    lockSource("harn-vm", taggedSource("v0.10.50", revisionA)) +
    lockSource("harn-hostlib", taggedSource("v0.10.50", revisionA))
  const result = inspectHarnCargoLock(lock, { kind: "tag", value: "v0.10.50" })
  assert.equal(result.entries.length, 2)
  assert.deepEqual(result.resolvedRevisions, [revisionA])
  assert.deepEqual(result.mismatches, [])
})

check(
  "rejects a stale lock tag even when the manifest target is correct",
  () => {
    const lock = lockSource("harn-vm", taggedSource("v0.10.47", revisionA))
    const result = inspectHarnCargoLock(lock, {
      kind: "tag",
      value: "v0.10.50",
    })
    assert.deepEqual(
      result.mismatches.map((mismatch) => mismatch.reason),
      ["requested_pin_drift"],
    )
  },
)

check("rejects packages resolved from two Harn revisions", () => {
  const lock =
    lockSource("harn-vm", taggedSource("v0.10.50", revisionA)) +
    lockSource("harn-hostlib", taggedSource("v0.10.50", revisionB))
  const result = inspectHarnCargoLock(lock, { kind: "tag", value: "v0.10.50" })
  assert.deepEqual(result.resolvedRevisions, [revisionA, revisionB])
  assert.equal(
    result.mismatches.filter(
      (mismatch) => mismatch.reason === "resolved_revision_drift",
    ).length,
    2,
  )
})

check("an exact revision pin must resolve to that same revision", () => {
  const source = `git+https://github.com/burin-labs/harn?rev=${revisionA}#${revisionB}`
  const result = inspectHarnCargoLock(lockSource("harn-vm", source), {
    kind: "rev",
    value: revisionA,
  })
  assert.deepEqual(
    result.mismatches.map((mismatch) => mismatch.reason),
    ["resolved_revision_drift"],
  )
})

check("a Harn source without tag or rev is explicit unproven evidence", () => {
  const source = `git+https://github.com/burin-labs/harn#${revisionA}`
  const result = inspectHarnCargoLock(lockSource("harn-vm", source), {
    kind: "tag",
    value: "v0.10.50",
  })
  assert.deepEqual(
    result.mismatches.map((mismatch) => mismatch.reason),
    ["requested_pin_missing"],
  )
})

check("the provider catalog on a second revision beside the runtime is drift", () => {
  // The catalog crate reads the artifact the pinned `harn` binary writes, so a
  // reader on its own revision is the mixed graph that refused that artifact
  // (#8902), not a declared leaf.
  const expected = { kind: "tag" as const, value: "v0.10.50" }
  const leaf = `git+https://github.com/burin-labs/harn?rev=${revisionB}#${revisionB}`
  const runtime = lockSource("harn-vm", taggedSource(expected.value, revisionA))
  const result = inspectHarnCargoLock(
    runtime + lockSource("harn-provider-catalog", leaf) + lockSource("harn-clock", leaf),
    expected,
  )
  assert.deepEqual(result.resolvedRevisions, [revisionA, revisionB])
  assert.deepEqual(
    result.mismatches.filter((m) => m.crate === "harn-provider-catalog").map((m) => m.reason).sort(),
    ["requested_pin_drift", "resolved_revision_drift"],
  )
  const onTag = lockSource("harn-provider-catalog", taggedSource(expected.value, revisionA))
  assert.deepEqual(inspectHarnCargoLock(runtime + onTag, expected).mismatches, [])
})

if (failures > 0) {
  console.error(`\ntest-harn-cargo-lock: ${failures} test(s) failed`)
  process.exit(1)
}
console.log("\ntest-harn-cargo-lock: all tests passed")
