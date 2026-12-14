// A disabled workflow without a registered reason is reported by name, a
// registered one is not, and an unreadable workflow list never reads as clean.

import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"
import { load } from "js-yaml"
import { reading } from "../ci/disabled-workflows.ts"
import {
  assessDisabledWorkflows,
  type DisabledWorkflowFacts,
  parseRegistry,
  PUBLIC_LAUNCH_GATE,
  REGISTRY_PATH,
} from "../lib/disabled-workflows.ts"

const registry = parseRegistry(JSON.stringify({
  schemaVersion: 1,
  workflows: {
    ".github/workflows/registered.yml": { reason: "Held for a named reason.", end_date: "2026-11-30" },
    ".github/workflows/publisher.yml": { reason: "Public publisher held for launch.", end_date: PUBLIC_LAUNCH_GATE },
  },
}))
const facts = (over: Partial<DisabledWorkflowFacts>): DisabledWorkflowFacts => ({
  today: "2026-11-05",
  workflows: [{ path: ".github/workflows/active.yml", name: "Active", state: "active" }],
  registry,
  inTree: () => true,
  ...over,
})

test("a disabled workflow with no registered reason is reported by name", () => {
  const verdict = assessDisabledWorkflows(facts({
    workflows: [
      { path: ".github/workflows/active.yml", name: "Active", state: "active" },
      { path: ".github/workflows/unregistered.yml", name: "Forgotten", state: "disabled_manually" },
    ],
  }))
  assert.equal(verdict.state, "unregistered")
  assert.ok(verdict.state === "unregistered")
  assert.equal(verdict.pending, 1)
  assert.deepEqual(verdict.unregistered, [".github/workflows/unregistered.yml (Forgotten, disabled_manually)"])
  assert.ok(verdict.body.includes("Forgotten"))
})

test("a disabled workflow with a registered reason is not reported", () => {
  const verdict = assessDisabledWorkflows(facts({
    workflows: [
      { path: ".github/workflows/registered.yml", name: "Held", state: "disabled_manually" },
      { path: ".github/workflows/publisher.yml", name: "Publisher", state: "disabled_manually" },
    ],
  }))
  assert.equal(verdict.state, "registered")
  assert.equal(verdict.state === "registered" && verdict.pending, 0)
})

test("every disabled state counts, not only a manual disable", () => {
  for (const state of ["disabled_inactivity", "disabled_fork"]) {
    const verdict = assessDisabledWorkflows(facts({ workflows: [{ path: ".github/workflows/idle.yml", name: "Idle", state }] }))
    assert.equal(verdict.state, "unregistered", state)
  }
})

test("a registration past its end date is reported; the launch gate never expires", () => {
  const disabled = [
    { path: ".github/workflows/registered.yml", name: "Held", state: "disabled_manually" },
    { path: ".github/workflows/publisher.yml", name: "Publisher", state: "disabled_manually" },
  ]
  const verdict = assessDisabledWorkflows(facts({ today: "2026-12-01", workflows: disabled }))
  assert.ok(verdict.state === "unregistered")
  assert.equal(verdict.pending, 1)
  assert.equal(verdict.expired.length, 1)
  assert.ok(verdict.expired[0]?.startsWith(".github/workflows/registered.yml"))
})

test("a disabled entry whose file left the tree is counted, not reported", () => {
  const verdict = assessDisabledWorkflows(facts({
    workflows: [{ path: ".github/workflows/deleted-probe.yml", name: "Old probe", state: "disabled_manually" }],
    inTree: () => false,
  }))
  assert.ok(verdict.state === "registered")
  assert.equal(verdict.removed, 1)
})

test("an empty workflow list is unknown, never zero pending", () => {
  assert.equal(assessDisabledWorkflows(facts({ workflows: [] })).state, "unknown")
})

test("an unreadable workflow list is unknown, never clean", async () => {
  const realFetch = globalThis.fetch
  globalThis.fetch = (async () => new Response("{}", { status: 502 })) as typeof fetch
  try {
    const verdict = await reading("example-org/example-repo", "2026-11-05", 0)
    assert.equal(verdict.state, "unknown")
  } finally {
    globalThis.fetch = realFetch
  }
})

test("a partial workflow list is unknown, never clean", async () => {
  const realFetch = globalThis.fetch
  const page = { total_count: 150, workflows: [{ path: ".github/workflows/active.yml", name: "Active", state: "active" }] }
  globalThis.fetch = (async (url: string | URL) =>
    new Response(JSON.stringify(String(url).endsWith("&page=1") ? page : { total_count: 150, workflows: [] }))) as typeof fetch
  try {
    const verdict = await reading("example-org/example-repo", "2026-11-05", 0)
    assert.equal(verdict.state, "unknown")
  } finally {
    globalThis.fetch = realFetch
  }
})

test("the registry refuses a row without a usable reason or end date", () => {
  const row = (value: unknown) => JSON.stringify({ schemaVersion: 1, workflows: { ".github/workflows/x.yml": value } })
  assert.throws(() => parseRegistry(row({ end_date: "2026-11-30" })))
  assert.throws(() => parseRegistry(row({ reason: "A real reason here.", end_date: "soon" })))
  assert.throws(() => parseRegistry(row({ reason: "A real reason here.", end_date: "2026-02-30" })))
  assert.throws(() => parseRegistry(row({ reason: "A real reason here.", end_date: "2026-11-30", owner: "x" })))
  assert.throws(() => parseRegistry(JSON.stringify({ schemaVersion: 1, workflows: { "ci.yml": { reason: "A real reason here.", end_date: "2026-11-30" } } })))
})

test("the checked-in registry parses and names only workflows in the tree", () => {
  const checked = parseRegistry(readFileSync(REGISTRY_PATH, "utf8"))
  assert.ok(checked.size > 0)
  for (const path of checked.keys()) assert.ok(existsSync(path), `${path} is registered but not in the tree`)
})

/** Runs the workflow's real report step against a stand-in `gh`; returns its exit code and every gh call. */
function report(state: string, openIssue: boolean): { status: number | null; calls: string[] } {
  const workflow = load(readFileSync(".github/workflows/release-chain-watch.yml", "utf8")) as {
    jobs: { "green-age": { steps: { name?: string; env?: Record<string, string>; run?: string }[] } }
  }
  const step = workflow.jobs["green-age"].steps.find(item => item.name === "Report disabled workflows without a reason")!
  const dir = mkdtempSync(join(tmpdir(), "disabled-workflows-report-"))
  try {
    const log = join(dir, "calls")
    writeFileSync(log, "")
    writeFileSync(join(dir, "gh"), `#!/bin/bash\necho "$1 $2" >> "${log}"\nif [ "$2" = list ] && [ "${openIssue ? "1" : ""}" = 1 ]; then echo 7; fi\n`)
    chmodSync(join(dir, "gh"), 0o755)
    const run = spawnSync("bash", ["-e", "-o", "pipefail", "-c", step.run!], {
      encoding: "utf8",
      env: { PATH: `${dir}:${process.env.PATH}`, RUNNER_TEMP: dir, STATE: state, SUMMARY: "reading", TITLE: step.env!.TITLE },
    })
    return { status: run.status, calls: readFileSync(log, "utf8").trim().split("\n").filter(line => line && !line.startsWith("issue list")) }
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

test("an unregistered reading goes red and opens one issue", () => {
  const { status, calls } = report("unregistered", false)
  assert.equal(status, 1)
  assert.deepEqual(calls, ["issue create"])
})

test("a step that reported nothing goes red, never clean", () => {
  const { status, calls } = report("", true)
  assert.equal(status, 1)
  assert.deepEqual(calls, ["issue edit"])
})

test("a registered reading closes the open issue and stays green", () => {
  const { status, calls } = report("registered", true)
  assert.equal(status, 0)
  assert.deepEqual(calls, ["issue close"])
})
