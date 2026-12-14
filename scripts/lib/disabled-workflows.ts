// Every disabled workflow carries a registered reason and an end date. On
// 2026-10-30 an Actions spending sweep disabled dozens of workflows at once;
// production deploys stopped for five days and the Harn bump waited until
// 2026-11-05 because nothing listed what was off or why. The registry,
// scripts/config/disabled-workflows.json, is the one place a reason lives, and
// release-chain-watch.yml reports every disabled workflow without one.

/** The end date of a publisher held until the public launch is cleared. */
export const PUBLIC_LAUNCH_GATE = "public launch gate"

export const REGISTRY_PATH = "scripts/config/disabled-workflows.json"

export interface DisabledReason {
  reason: string
  /** A YYYY-MM-DD day, or PUBLIC_LAUNCH_GATE. */
  end_date: string
}

export type DisabledRegistry = ReadonlyMap<string, DisabledReason>

export interface WorkflowState {
  path: string
  name: string
  state: string
}

export interface DisabledWorkflowFacts {
  /** Today in UTC, YYYY-MM-DD. */
  today: string
  workflows: readonly WorkflowState[]
  registry: DisabledRegistry
  /** Whether the workflow file exists in the checked-out tree. */
  inTree: (path: string) => boolean
}

export type DisabledWorkflowVerdict =
  | { state: "registered"; pending: 0; disabled: number; removed: number; summary: string }
  | { state: "unregistered"; pending: number; unregistered: string[]; expired: string[]; summary: string; body: string }
  | { state: "unknown"; summary: string; body: string }

const DAY = /^\d{4}-\d{2}-\d{2}$/

function validDay(value: string): boolean {
  return DAY.test(value) && new Date(`${value}T00:00:00Z`).toISOString().startsWith(value)
}

/** Parses the registry, refusing any shape the check could misread as a reason. */
export function parseRegistry(text: string): DisabledRegistry {
  const document = JSON.parse(text) as { schemaVersion?: unknown; workflows?: unknown }
  if (document.schemaVersion !== 1) throw new Error(`${REGISTRY_PATH}: schemaVersion must be 1`)
  const rows = document.workflows
  if (rows === null || typeof rows !== "object" || Array.isArray(rows)) throw new Error(`${REGISTRY_PATH}: workflows must be an object keyed by workflow path`)
  const registry = new Map<string, DisabledReason>()
  for (const [path, row] of Object.entries(rows)) {
    if (!/^\.github\/workflows\/[\w.-]+\.ya?ml$/.test(path)) throw new Error(`${REGISTRY_PATH}: ${path} is not a workflow path`)
    const { reason, end_date: endDate, ...rest } = (row ?? {}) as Record<string, unknown>
    if (Object.keys(rest).length > 0) throw new Error(`${REGISTRY_PATH}: ${path} has unknown fields ${Object.keys(rest).join(", ")}`)
    if (typeof reason !== "string" || reason.trim().length < 10) throw new Error(`${REGISTRY_PATH}: ${path} needs a reason a person can act on`)
    if (typeof endDate !== "string" || (endDate !== PUBLIC_LAUNCH_GATE && !validDay(endDate))) {
      throw new Error(`${REGISTRY_PATH}: ${path} end_date must be YYYY-MM-DD or "${PUBLIC_LAUNCH_GATE}"`)
    }
    registry.set(path, { reason: reason.trim(), end_date: endDate })
  }
  return registry
}

export function unknownVerdict(reason: string): DisabledWorkflowVerdict {
  return {
    state: "unknown",
    summary: `disabled workflows could not be read: ${reason}`,
    body: `This is not a clean reading. The watch could not list this repository's workflows, so it cannot say which are off.\n\n${reason}`,
  }
}

/**
 * A disabled workflow still in the tree needs a registered reason whose end
 * date has not passed. A disabled entry whose file is gone cannot run from
 * main; it is counted, not reported.
 */
export function assessDisabledWorkflows(facts: DisabledWorkflowFacts): DisabledWorkflowVerdict {
  if (facts.workflows.length === 0) return unknownVerdict("GitHub listed no workflows at all, which this repository never has.")
  const disabled = facts.workflows.filter(workflow => workflow.state !== "active")
  const live = disabled.filter(workflow => facts.inTree(workflow.path))
  const removed = disabled.length - live.length
  const unregistered: string[] = []
  const expired: string[] = []
  for (const workflow of live) {
    const row = facts.registry.get(workflow.path)
    if (!row) unregistered.push(`${workflow.path} (${workflow.name}, ${workflow.state})`)
    else if (row.end_date !== PUBLIC_LAUNCH_GATE && row.end_date < facts.today) expired.push(`${workflow.path} (${workflow.name}): end date ${row.end_date} passed; ${row.reason}`)
  }
  const pending = unregistered.length + expired.length
  const counts = `${disabled.length} disabled, ${live.length} in the tree, ${removed} already removed from the tree`
  if (pending === 0) {
    return { state: "registered", pending: 0, disabled: disabled.length, removed, summary: `every disabled workflow has a registered reason (${counts})` }
  }
  const lines = [
    `${pending} disabled workflow(s) have no current reason in \`${REGISTRY_PATH}\` (${counts}).`,
    "",
  ]
  if (unregistered.length > 0) lines.push(`No registered reason (${unregistered.length}):`, ...unregistered.map(item => `- ${item}`), "")
  if (expired.length > 0) lines.push(`End date passed (${expired.length}):`, ...expired.map(item => `- ${item}`), "")
  lines.push("Turn each back on with `gh workflow enable <file>`, delete it, or register why it stays off and until when.")
  return {
    state: "unregistered",
    pending,
    unregistered,
    expired,
    summary: `${pending} disabled workflow(s) have no current reason: ${unregistered.length} unregistered, ${expired.length} past their end date (${counts})`,
    body: lines.join("\n"),
  }
}
