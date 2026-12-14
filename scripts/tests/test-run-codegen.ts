import assert from "node:assert/strict"
import test from "node:test"

import { jobs } from "../lint-harn.ts"
import { codegenPlan, registryFindings } from "../run-codegen.ts"

type Registry = typeof jobs

test("the live registry disposes every projection and plans every codegen script", () => {
  // The positive control for the two negative ones below. If this ever passes
  // vacuously, the plan is empty, so the count is asserted too.
  assert.deepEqual(registryFindings(), [])
  assert.ok(codegenPlan().length > 15, "the plan runs the repository's writers, not a subset")
  const writers = new Map(codegenPlan().map((step) => [step.label, step.write]))
  assert.equal(writers.get("shortcut-reference"), "codegen:shortcuts")
  assert.equal(writers.get("slash-command-reference"), "codegen:slash-commands")
  assert.equal(writers.get("config-reference"), "codegen:config-reference")
  // A repin regenerates through this plan, so a derived artifact must follow
  // its source: the egress allowlist is projected from the model catalog.
  const order = codegenPlan().map((step) => step.label)
  assert.ok(order.indexOf("model-catalog") >= 0)
  assert.ok(order.indexOf("model-catalog") < order.indexOf("provider-egress-allowlist"))
  // A policy row's declared writer joins too: the agent-gate registry is the
  // pinned runtime's output.
  assert.equal(writers.get("agent-gates"), "pnpm run docs:agent-gates")
})

test("removing any reference projection leaves its writer named as unplanned", () => {
  for (const [label, script] of [
    ["shortcut-reference", "codegen:shortcuts"],
    ["slash-command-reference", "codegen:slash-commands"],
    ["config-reference", "codegen:config-reference"],
  ]) {
    const findings = registryFindings(jobs.filter((job) => job.label !== label))
    assert.ok(findings.some((finding) => finding.includes(`${script} writes a generated artifact`)), `${script}: ${findings.join("; ")}`)
  }
})

test("a manifest writer runs after every other writer", () => {
  // A manifest enumerates the tree, so regenerating it first records the tree
  // as it was. Order is the whole contract of this step; it is not incidental
  // to the registry's spelling.
  const registry = [
    { label: "manifest", command: "check", projection: true as const, write: "codegen:manifest", writeLast: true as const },
    { label: "artifact", command: "check", projection: true as const, write: "codegen:artifact" },
  ] as unknown as Registry
  assert.deepEqual(codegenPlan(registry).map((step) => step.label), ["artifact", "manifest"])
})

test("a projection with no disposition is named, and so is one with both", () => {
  const undisposed = [
    { label: "orphan", command: "check", projection: true as const },
  ] as unknown as Registry
  assert.match(
    registryFindings(undisposed, {})[0] ?? "",
    /projection orphan must declare exactly one of write or writtenBy \(declared 0\)/,
  )
  const both = [
    {
      label: "double", command: "check", projection: true as const,
      write: "codegen:double", writtenBy: "someone else",
    },
  ] as unknown as Registry
  assert.match(
    registryFindings(both, { "codegen:double": "node x" })[0] ?? "",
    /projection double must declare exactly one of write or writtenBy \(declared 2\)/,
  )
})

test("a codegen script the aggregate would not run is named", () => {
  // The direction that matters most. A writer added to package.json alone is
  // an artifact `pnpm run codegen` silently leaves stale, which reads exactly
  // like a clean regeneration.
  const registry = [
    { label: "known", command: "check", projection: true as const, write: "codegen:known" },
  ] as unknown as Registry
  const findings = registryFindings(registry, { "codegen:known": "node a", "codegen:new": "node b" })
  assert.equal(findings.length, 1)
  assert.match(findings[0], /package\.json: codegen:new writes a generated artifact/)
  // A `:check` companion is not a writer and must not be demanded.
  assert.deepEqual(
    registryFindings(registry, { "codegen:known": "node a", "codegen:known:check": "node a --check" }),
    [],
  )
})

test("a projection naming a package script that does not exist is named", () => {
  const registry = [
    { label: "typo", command: "check", projection: true as const, write: "codegen:tpyo" },
  ] as unknown as Registry
  assert.deepEqual(registryFindings(registry, {}), [
    "lint-harn.ts: projection typo names missing package script codegen:tpyo",
  ])
})
