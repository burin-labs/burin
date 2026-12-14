// The runner evaluates a step's `env:` before its `if:`, so an env expression
// that throws fails a step its own condition skips. Rehearsal run 41033234267
// is the failure: on every leg, "Restore the verified original release binary"
// was guarded off (`inputs.recovery_run_id != ''` is false under the called
// rehearsal; the Windows leg, job 123988261218, ran the `== ''` checkout before
// it), yet failed on `fromJSON(needs.main-full-suite.outputs.recovery_artifacts)`
// of an empty output ("Error reading JToken"), and every build step after it
// skipped on the implicit `success()`.
//
// So under every trigger, each job and step condition and every step env
// expression must evaluate without error when each output its producer can
// skip reads ''. An output is skippable when its job or its producing step
// has an `if:`. Outputs an unconditional step may still leave unwritten are a
// blind spot.

import assert from "node:assert/strict"
import { readdirSync, readFileSync } from "node:fs"
import { join } from "node:path"
import { load } from "js-yaml"
import { evaluate, triggerInputs, workflowTriggers } from "../lib/workflow-expression.ts"

interface Step { id?: string; name?: string; uses?: string; if?: string; env?: Record<string, unknown> }
interface Job { if?: string; needs?: string | string[]; outputs?: Record<string, string>; steps?: Step[]; uses?: string }

const root = process.argv[2] ?? ".github/workflows"
const files = process.argv.length > 3 ? process.argv.slice(3)
  : readdirSync(root).filter(name => /\.ya?ml$/.test(name)).sort()

const contextPath = /\b(github|inputs|vars|needs|steps|matrix|runner|env|job|strategy|secrets)((?:\.[A-Za-z_][\w-]*)+)/g
// A value that parses, so only an output that can be empty reads as one.
const present = "{}"

function setPath(target: Record<string, unknown>, path: string[], value: unknown) {
  let node = target
  for (const key of path.slice(0, -1)) {
    if (typeof node[key] !== "object" || node[key] === null) node[key] = {}
    node = node[key] as Record<string, unknown>
  }
  const last = path[path.length - 1]
  if (!(last in node)) node[last] = value
}

function skippableSteps(job: Job): Set<string> {
  return new Set((job.steps ?? []).filter(step => step.id && step.if !== undefined).map(step => step.id as string))
}

function skippableOutputs(jobs: Record<string, Job>): Set<string> {
  const skippable = new Set<string>()
  for (const [name, job] of Object.entries(jobs)) {
    const steps = skippableSteps(job)
    for (const [output, expression] of Object.entries(job.outputs ?? {})) {
      const read = [...String(expression).matchAll(/\bsteps\.([\w-]+)\.outputs\./g)].map(match => match[1])
      if (job.if !== undefined || read.some(id => steps.has(id))) skippable.add(`needs.${name}.outputs.${output}`)
    }
  }
  return skippable
}

function blocks(value: string): string[] {
  return [...value.matchAll(/\$\{\{[\s\S]*?\}\}/g)].map(match => match[0])
}

const violations: string[] = []
let evaluated = 0

for (const file of files) {
  const workflow = load(readFileSync(join(root, file), "utf8")) as { jobs?: Record<string, Job> }
  const jobs = workflow.jobs ?? {}
  const triggers = workflowTriggers(workflow)
  const skippable = skippableOutputs(jobs)
  for (const [jobName, job] of Object.entries(jobs)) {
    const steps = skippableSteps(job)
    const expressions: { location: string; expression: string }[] = []
    if (job.if !== undefined) expressions.push({ location: `jobs.${jobName}.if`, expression: String(job.if) })
    for (const step of job.steps ?? []) {
      const label = `jobs.${jobName} step "${step.name ?? step.id ?? step.uses ?? "unnamed"}"`
      if (step.if !== undefined) expressions.push({ location: `${label} if`, expression: String(step.if) })
      for (const [key, value] of Object.entries(step.env ?? {})) {
        for (const block of blocks(String(value))) expressions.push({ location: `${label} env.${key}`, expression: block })
      }
    }
    for (const [event] of triggers) {
      const inputs = triggerInputs(triggers, event)
      for (const { location, expression } of expressions) {
        const context: Record<string, unknown> = {
          github: { event_name: event }, inputs, vars: {}, matrix: {}, runner: { os: "Linux" }, env: {}, job: {}, strategy: {}, secrets: {},
          needs: Object.fromEntries([job.needs ?? []].flat().map(name => [name, { result: "success", outputs: {} }])),
          steps: Object.fromEntries((job.steps ?? []).filter(step => step.id)
            .map(step => [step.id, { outcome: "success", conclusion: "success", outputs: {} }])),
        }
        for (const [path] of expression.matchAll(contextPath)) {
          const parts = path.split(".")
          if (parts[0] === "inputs") continue
          const empty = skippable.has(parts.slice(0, 4).join(".")) ||
            (parts[0] === "steps" && parts[2] === "outputs" && steps.has(parts[1]))
          setPath(context, parts, empty ? "" : present)
        }
        evaluated++
        try {
          evaluate(expression, context)
        } catch (error) {
          violations.push(`${file}: ${location} under ${event}: ${(error as Error).message}\n    ${expression.trim()}`)
        }
      }
    }
  }
}

assert(evaluated > 0, "no condition or step env was evaluated; the check measured nothing")
assert.deepEqual(violations, [],
  `an expression the runner evaluates even for a skipped step throws on a skippable empty output; default it, e.g. \`fromJSON(x || '{}')\`:\n${violations.join("\n")}`)
console.log(`${evaluated} unconditionally evaluated expressions hold when a skippable output is empty`)
