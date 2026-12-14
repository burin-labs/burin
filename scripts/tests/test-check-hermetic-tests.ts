#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Falsifiers for `scripts/check-hermetic-tests.ts`.
//
// A census that cannot fail is the thing it exists to prevent, so every case
// here is a way the check must refuse, plus the one shape it must accept.

import assert from "node:assert/strict"
import path from "node:path"
import { fileURLToPath } from "node:url"

import { judgeHermeticTests } from "../check-hermetic-tests.ts"
import {
  classifyToolSurface,
  derivedState,
  liveStateTools,
  loadDebuggerToolSurface,
  parseDebuggerToolSurface,
} from "../lib/debugger-tool-surface.ts"
import { ACKNOWLEDGED_LIVE_TOOLS } from "../lib/debugger-budget-live-tools.ts"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")

// --- the state a served signature implies ------------------------------------
assert.equal(derivedState(false, []), "hermetic")
assert.equal(derivedState(true, []), "live-host")
// A root parameter is what lets a unit test pin the read, so it outranks the
// open-world annotation rather than being outranked by it.
assert.equal(derivedState(true, ["eval_root"]), "rooted")
console.log("ok - a root parameter is what makes a tool pinnable")

// --- THE falsifier -----------------------------------------------------------
// check_fleet reads this machine. Drop it from the acknowledgement and the
// check must refuse, or nothing stands between a live read and a unit test.
{
  const surface = loadDebuggerToolSurface(repoRoot)
  const live = liveStateTools(surface)
  assert.ok(live.includes("check_fleet"), "check_fleet must classify as live-host")

  const without = ACKNOWLEDGED_LIVE_TOOLS.filter((tool) => tool !== "check_fleet")
  const refused = judgeHermeticTests(live, without, [], surface.tools.length)
  assert.equal(refused.errors.length, 1)
  assert.match(refused.errors[0] ?? "", /check_fleet answers from live state/)

  const accepted = judgeHermeticTests(live, ACKNOWLEDGED_LIVE_TOOLS, [], surface.tools.length)
  assert.deepEqual(accepted.errors, [], "the repository as it stands must pass")
  assert.ok(accepted.liveCount > 0, "a zero live count would make the pass vacuous")
}
console.log("ok - an unacknowledged live read is refused, and today's tree passes")

// --- the pinned-root form is accepted ----------------------------------------
// find_runs reads a corpus, but the sweep pins its root, so it needs no marker
// and must not be dragged into one.
{
  const surface = loadDebuggerToolSurface(repoRoot)
  const findRuns = surface.tools.find((tool) => tool.name === "find_runs")
  assert.ok(findRuns)
  assert.equal(findRuns.state, "rooted")
  assert.ok(!liveStateTools(surface).includes("find_runs"))
  assert.ok(!ACKNOWLEDGED_LIVE_TOOLS.includes("find_runs"))
}
console.log("ok - a pinned-root probe needs no live marker")

// Model-use disclosure does not make an explicitly addressed event corpus a
// live-host read. Removing that input must still classify the open-world tool
// as live, so the classifier cannot silently exempt every model-capable tool.
{
  for (const root of ["events_dir", "run_dir"]) {
    const parsed = parseDebuggerToolSurface(
      `@annotations(readOnly: true, idempotent: true, openWorld: true)\npub fn probe(harness: Harness, params: { ${root}?: string } = {}) -> dict { return {} }\n`,
    )
    assert.equal(classifyToolSurface(parsed, []).tools[0]?.state, "rooted")
    assert.equal(
      classifyToolSurface(parsed.map((tool) => ({ ...tool, rootParams: [] })), []).tools[0]?.state,
      "live-host",
    )
  }
}
console.log("ok - explicit event and run directories remain pinnable with model disclosure")

// --- a stale acknowledgement is refused --------------------------------------
{
  const stale = judgeHermeticTests(["check_fleet"], ["check_fleet", "retired_tool"], [], 42)
  assert.equal(stale.errors.length, 1)
  assert.match(stale.errors[0] ?? "", /retired_tool is acknowledged as live/)
}
console.log("ok - an acknowledgement that outlived its tool is refused")

// --- the registry cannot rot quietly -----------------------------------------
{
  const parsed = parseDebuggerToolSurface(
    "@annotations(readOnly: true, idempotent: true, openWorld: true)\npub fn only_tool(\n  harness: Harness,\n) -> dict { return {} }\n",
  )
  assert.deepEqual(
    parsed.map((tool) => tool.name),
    ["only_tool"],
  )

  const unknown = classifyToolSurface(parsed, [
    { tool: "gone", state: "live-host", reason: "x" },
  ])
  assert.equal(unknown.problems.length, 1)
  assert.equal(unknown.problems[0]?.kind, "unknown-override")

  const dead = classifyToolSurface(parsed, [
    { tool: "only_tool", state: "live-host", reason: "already what the signature says" },
  ])
  assert.equal(dead.problems[0]?.kind, "dead-override")

  // A surface that parsed nothing must not report a clean bill of health.
  const empty = classifyToolSurface([], [])
  assert.equal(empty.problems[0]?.kind, "no-tools")
}
console.log("ok - an unknown, dead, or empty registry is refused")

{
  const source = `type Location = { eval_source?: string }
type Params = Location
// @annotations(openWorld: true) pub fn comment_only(params: { root: string }) {}
@annotations(openWorld: true)
pub fn aliased(params: Params = {}) -> dict { return {} }
`
  const parsed = parseDebuggerToolSurface(source)
  assert.deepEqual(parsed.map(tool => [tool.name, tool.rootParams]), [["aliased", ["eval_source"]]])
  const withoutRoot = parseDebuggerToolSurface(source.replace("eval_source?: string", "verbose?: bool"))
  assert.equal(classifyToolSurface(withoutRoot, []).tools[0]?.state, "live-host")
  assert.throws(() => parseDebuggerToolSurface("pub fn broken("), /parse failed/)
}
console.log("ok - named parameter aliases resolve; removed roots and malformed source refuse")

console.log("all check-hermetic-tests cases passed")
