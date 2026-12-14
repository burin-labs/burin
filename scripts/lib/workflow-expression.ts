// GitHub Actions expressions, evaluated with GitHub's own `@actions/expressions`
// against contexts shaped the way the runner shapes them.
//
// An input the starting trigger does not declare is absent from `inputs`, so
// it reads as null, and null compares equal to ''. Measured on the runner for
// every trigger release.yml and harn-repin-rehearsal.yml declare:
//
// - workflow_call: rehearsal run 41033234267 called release.yml, whose
//   workflow_call trigger does not declare `recovery_run_id`. The Windows leg
//   (job 123988261218) ran `inputs.recovery_run_id == '' && runner.os ==
//   'Windows'` and took `matrix.os` from `inputs.recovery_run_id != '' &&
//   'ubuntu-24.04' || matrix.os`. Called from ci.yml (run 41133545553),
//   harn-repin-rehearsal.yml skipped `inputs.observer != ''`.
// - workflow_dispatch: recovery run 41032929950 does not declare
//   `rehearsal_sha` and ran every `inputs.rehearsal_sha == ''` step.
// - push: tag run 40694999785 ran every `inputs.rehearsal_sha == ''` step.
// - schedule: run 40991933889 skipped `inputs.observer != ''`.

import { data, Evaluator, Lexer, Parser } from "@actions/expressions"

const contexts = ["github", "vars", "needs", "inputs", "steps", "matrix", "runner", "env", "job", "strategy", "secrets"]

export interface EvaluationOptions {
  /** The value `cancelled()` reports. */
  cancelled?: boolean
  /** The value `failure()` reports; either failure or cancellation prevents success. */
  failure?: boolean
}

type Ast = ReturnType<Parser["parse"]>
const parsed = new Map<string, Ast>()

// Functions the runner supplies rather than the expression library.
function runnerFunctions(cancelled: boolean, failure: boolean) {
  return new Map([
    ["hashfiles", { name: "hashFiles", minArgs: 1, maxArgs: 255, call: () => new data.StringData("0".repeat(64)) }],
    ["always", { name: "always", minArgs: 0, maxArgs: 0, call: () => new data.BooleanData(true) }],
    ["success", { name: "success", minArgs: 0, maxArgs: 0, call: () => new data.BooleanData(!cancelled && !failure) }],
    ["cancelled", { name: "cancelled", minArgs: 0, maxArgs: 0, call: () => new data.BooleanData(cancelled) }],
    ["failure", { name: "failure", minArgs: 0, maxArgs: 0, call: () => new data.BooleanData(failure) }],
  ])
}

/**
 * Snapshot one context and return an evaluator of expressions against it. An
 * expression is a condition (`inputs.x == ''`) or a whole `${{ ... }}` field.
 * A field with no `${{` and no operator is a literal and returns unchanged.
 * The `inputs` context defaults to empty, as GitHub supplies it.
 */
export function prepareEvaluation(context: object, options: EvaluationOptions = {}): (expression: string) => unknown {
  const prepared = JSON.parse(JSON.stringify({ inputs: {}, ...context }), data.reviver)
  const functions = runnerFunctions(options.cancelled ?? false, options.failure ?? false)
  return expression => {
    if (!expression.includes("${{") && !/[=!&|()]/.test(expression)) return expression
    const source = expression.trim().replace(/^\$\{\{/, "").replace(/\}\}$/, "")
    let ast = parsed.get(source)
    if (!ast) {
      ast = new Parser(new Lexer(source).lex().tokens, contexts, [...functions.values()]).parse()
      parsed.set(source, ast)
    }
    const result = new Evaluator(ast, prepared, functions).evaluate()
    return JSON.parse(JSON.stringify(result, data.replacer))
  }
}

export function evaluate(expression: string, context: object, options: EvaluationOptions = {}): unknown {
  return prepareEvaluation(context, options)(expression)
}

interface InputSpec { type?: string; default?: unknown }
export type Triggers = Map<string, Record<string, InputSpec>>

/** Every trigger of a parsed workflow, with the inputs it declares. */
export function workflowTriggers(workflow: object): Triggers {
  // YAML 1.1 loaders read a bare `on` key as boolean true.
  const fields = workflow as { on?: unknown; true?: unknown }
  const on = fields.on ?? fields.true
  const triggers: Triggers = new Map()
  if (typeof on === "string") triggers.set(on, {})
  else if (Array.isArray(on)) for (const event of on) triggers.set(String(event), {})
  else if (on && typeof on === "object") {
    for (const [event, config] of Object.entries(on)) {
      triggers.set(event, (config as { inputs?: Record<string, InputSpec> } | null)?.inputs ?? {})
    }
  }
  return triggers
}

/**
 * The `inputs` context a run started by `event` sees: each input that trigger
 * declares, with the supplied value, else its default, else its type's empty
 * value. Inputs only another trigger declares are absent (see the header).
 */
export function triggerInputs(triggers: Triggers, event: string, supplied: Record<string, unknown> = {}): Record<string, unknown> {
  const declared = triggers.get(event)
  if (!declared) throw new Error(`the workflow has no ${event} trigger`)
  return Object.fromEntries(Object.entries(declared).map(([name, spec]) => [name,
    supplied[name] ?? spec.default ?? (spec.type === "boolean" ? false : spec.type === "number" ? 0 : "")]))
}
