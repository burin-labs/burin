import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"

const temp = fs.mkdtempSync(path.join(os.tmpdir(), "harn-main-ancestry-"))
try {
  const revision = "a".repeat(40)
  const mainContexts = [
    { GITHUB_EVENT_NAME: "merge_group", GITHUB_REF: "refs/heads/gh-readonly-queue/main/candidate" },
    { GITHUB_EVENT_NAME: "push", GITHUB_REF: "refs/heads/main" },
    { GITHUB_EVENT_NAME: "workflow_dispatch", GITHUB_REF: "refs/heads/main" },
    { GITHUB_EVENT_NAME: "workflow_dispatch", GITHUB_REF: `refs/heads/ci-checkpoint/${revision}` },
    { GITHUB_EVENT_NAME: "workflow_dispatch", GITHUB_REF: `refs/heads/ci-bisect/red/${revision}` },
    { GITHUB_EVENT_NAME: "push", GITHUB_REF: `refs/heads/ci-checkpoint/${revision}` },
    { GITHUB_EVENT_NAME: "push", GITHUB_REF: `refs/heads/ci-bisect/red/${revision}` },
  ]
  const branch = `automation/canary-harn-8834-${revision.slice(0, 12)}`
  const pairPr = {
    number: 42, state: "open", base: { ref: "main" },
    head: { sha: "b".repeat(40), ref: branch, repo: { full_name: "example-org/example-repo" } },
    user: { login: "harn-release-bot[bot]" },
    body: `Automated Harn bump.\n\nTarget Harn source revision: \`${revision}\`.`,
    auto_merge: null,
  }
  const sourcePr = {
    number: 8834, state: "open", base: { ref: "main" },
    head: { sha: revision, repo: { full_name: "burin-labs/harn" } },
  }
  const gh = path.join(temp, "gh")
  fs.writeFileSync(gh, `#!/usr/bin/env node
if (process.argv[2] !== "api") process.exit(2)
const endpoint = process.argv[3]
if (endpoint.includes("/compare/${revision}...main")) process.stdout.write(process.env.TEST_COMPARE_JSON)
else if (endpoint === "repos/example-org/example-repo/pulls/42") process.stdout.write(process.env.TEST_BURIN_PR)
else if (endpoint === "repos/burin-labs/harn/pulls/8834") process.stdout.write(process.env.TEST_HARN_PR)
else process.exit(3)
`, { mode: 0o700 })
  fs.writeFileSync(path.join(temp, ".harn-revision"), `${revision}\n`)
  const eventPath = path.join(temp, "event.json")
  fs.writeFileSync(eventPath, JSON.stringify({ pull_request: pairPr }))
  const script = path.resolve("scripts/check-harn-main-ancestry.ts")
  function run(response: string, overrides: Record<string, string> = {}) {
    return spawnSync(process.execPath, ["--experimental-strip-types", "--no-warnings", script], {
      cwd: temp,
      encoding: "utf8",
      env: {
        ...process.env,
        PATH: `${temp}${path.delimiter}${process.env.PATH ?? ""}`,
        GH_TOKEN: "fixture",
        GITHUB_EVENT_NAME: "",
        GITHUB_REF: "",
        GITHUB_REPOSITORY: "",
        GITHUB_EVENT_PATH: "",
        TEST_COMPARE_JSON: response,
        TEST_BURIN_PR: JSON.stringify(pairPr),
        TEST_HARN_PR: JSON.stringify(sourcePr),
        ...overrides,
      },
    })
  }
  assert.equal(run('{"status":"ahead","ahead_by":4}').status, 0)
  assert.notEqual(run('{"status":"diverged","ahead_by":4}').status, 0)
  assert.notEqual(run('{"status":"ahead","ahead_by":-1}').status, 0)
  const paired = {
    GITHUB_EVENT_NAME: "pull_request", GITHUB_REPOSITORY: "example-org/example-repo",
    GITHUB_EVENT_PATH: eventPath,
  }
  assert.match(run('{"status":"diverged","ahead_by":4}', paired).stdout, /provisional on paired PR/)
  const repairPr = {
    ...pairPr,
    head: { ...pairPr.head, ref: "octocat/native-tool-consent" },
    user: { login: "octocat" },
    author_association: "OWNER",
    body: `Permission safety repair.\n\nHarn-Premerge-Pair: ${JSON.stringify({ pullRequest: 8834, revision })}`,
  }
  fs.writeFileSync(eventPath, JSON.stringify({ pull_request: repairPr }))
  const repair = run('{"status":"diverged","ahead_by":4}', {
    ...paired, TEST_BURIN_PR: JSON.stringify(repairPr),
  })
  assert.equal(repair.status, 0, `the same-repository permission repair must reach provisional CI: ${repair.stderr}`)
  assert.match(repair.stdout, /provisional on paired PR/)
  for (const association of ["MEMBER", "COLLABORATOR"]) {
    assert.equal(run('{"status":"diverged","ahead_by":4}', {
      ...paired, TEST_BURIN_PR: JSON.stringify({ ...repairPr, author_association: association }),
    }).status, 0)
  }
  for (const invalid of [
    { ...repairPr, author_association: "NONE" },
    { ...repairPr, author_association: undefined },
    { ...repairPr, user: undefined },
    { ...repairPr, user: { login: "" } },
    { ...repairPr, auto_merge: {} },
    { ...repairPr, state: "closed" },
    { ...repairPr, base: { ref: "other" } },
    { ...repairPr, head: { ...repairPr.head, repo: { full_name: "someone/burin-code" } } },
    { ...repairPr, head: { ...repairPr.head, sha: "c".repeat(40) } },
    { ...repairPr, head: { ...repairPr.head, ref: "octocat/other" } },
    { ...repairPr, body: "pair omitted" },
    { ...repairPr, body: "Harn-Premerge-Pair: {" },
    { ...repairPr, body: "Harn-Premerge-Pair: null" },
    { ...repairPr, body: "Harn-Premerge-Pair: []" },
    { ...repairPr, body: `${repairPr.body}\n${repairPr.body}` },
    ...[
      { pullRequest: 0, revision },
      { pullRequest: "8834", revision },
      { pullRequest: 8834, revision: "c".repeat(40) },
      { pullRequest: 8834, revision: revision.toUpperCase() },
      { pullRequest: 8834, revision, extra: true },
    ].map((value) => ({ ...repairPr, body: `Harn-Premerge-Pair: ${JSON.stringify(value)}` })),
  ]) {
    const refused = run('{"status":"diverged","ahead_by":4}', {
      ...paired, TEST_BURIN_PR: JSON.stringify(invalid),
    })
    assert.notEqual(refused.status, 0, `invalid repair pair was admitted: ${JSON.stringify(invalid)}`)
    assert.doesNotMatch(refused.stdout, /provisional on paired PR/)
  }
  for (const invalid of [
    { ...sourcePr, number: 9999 },
    { ...sourcePr, state: "closed" },
    { ...sourcePr, base: { ref: "other" } },
    { ...sourcePr, head: { ...sourcePr.head, sha: "c".repeat(40) } },
    { ...sourcePr, head: { ...sourcePr.head, repo: { full_name: "someone/harn" } } },
  ]) {
    assert.notEqual(run('{"status":"diverged","ahead_by":4}', {
      ...paired, TEST_BURIN_PR: JSON.stringify(repairPr), TEST_HARN_PR: JSON.stringify(invalid),
    }).status, 0)
  }
  for (const control of mainContexts) {
    const result = run('{"status":"ahead","ahead_by":4}', {
      ...paired, ...control, TEST_BURIN_PR: JSON.stringify(repairPr),
    })
    assert.notEqual(result.status, 0, `${JSON.stringify(control)} admitted a source pin as main proof`)
    assert.match(result.stderr, /Burin main requires a released Harn tag pin/)
  }
  for (const ref of ["refs/heads/feature", "refs/heads/ci-checkpointed/example", "refs/heads/ci-bisected/example"]) {
    const result = run('{"status":"ahead","ahead_by":4}', {
      GITHUB_EVENT_NAME: "workflow_dispatch", GITHUB_REF: ref,
    })
    assert.equal(result.status, 0, result.stderr)
    assert.match(result.stdout, /is on main/)
  }
  fs.writeFileSync(eventPath, JSON.stringify({ pull_request: pairPr }))
  assert.notEqual(run('{"status":"diverged","ahead_by":4}', {
    ...paired, TEST_HARN_PR: JSON.stringify({ ...sourcePr, head: { ...sourcePr.head, sha: "c".repeat(40) } }),
  }).status, 0)
  assert.notEqual(run('{"status":"diverged","ahead_by":4}', {
    ...paired, TEST_BURIN_PR: JSON.stringify({ ...pairPr, auto_merge: {} }),
  }).status, 0)
  assert.notEqual(run('{"status":"diverged","ahead_by":4}', {
    ...paired, TEST_BURIN_PR: JSON.stringify({ ...pairPr, head: { ...pairPr.head, sha: "c".repeat(40) } }),
  }).status, 0)
  assert.notEqual(run('{"status":"diverged","ahead_by":4}', {
    ...paired, TEST_BURIN_PR: JSON.stringify({ ...pairPr, user: { login: "unknown" } }),
  }).status, 0)
  assert.notEqual(run('{"status":"diverged","ahead_by":4}', {
    ...paired, TEST_BURIN_PR: JSON.stringify({ ...pairPr, body: "source revision omitted" }),
  }).status, 0)
  assert.notEqual(run('{"status":"diverged","ahead_by":4}', {
    ...paired, GITHUB_EVENT_NAME: "merge_group",
  }).status, 0)
  fs.writeFileSync(path.join(temp, ".harn-revision"), "\n")
  assert.notEqual(run('{"status":"ahead","ahead_by":4}').status, 0, "an empty revision file must fail")
  fs.writeFileSync(path.join(temp, ".harn-revision"), "not-a-commit\n")
  assert.notEqual(run('{"status":"ahead","ahead_by":4}').status, 0, "a malformed revision must fail")
  // Main carries no .harn-revision: its released tag remains authoritative.
  // The gh stub exits 3 on any unexpected read, so this also proves no API call.
  fs.rmSync(path.join(temp, ".harn-revision"))
  const tagOnly = run("")
  assert.equal(tagOnly.status, 0, tagOnly.stderr)
  assert.match(tagOnly.stdout, /tag-only pin/)
  for (const control of mainContexts) {
    const releasedMain = run("", control)
    assert.equal(releasedMain.status, 0, releasedMain.stderr)
    assert.match(releasedMain.stdout, /tag-only pin/)
  }
} finally {
  fs.rmSync(temp, { recursive: true, force: true })
}
console.log("Harn pin checks: exact ancestry, tag-only main, bot canary and attributed repair controls pass; source pins cannot merge")
