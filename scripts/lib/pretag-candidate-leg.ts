// Decides whether a Harn candidate cleared this repository's candidate legs.
//
// The pre-tag consumer gate dispatches `harn-repin-rehearsal.yml` at an
// unpublished Harn commit and refuses the tag if the run goes red. The
// rehearsal proves the repin surface: the drift gates, the pin rewrite, the
// codegen. It does not build the TUI or start a session, and those are the
// surfaces a Harn runtime change actually breaks:
//
//   harn-linked         v0.10.129 changed an abandonment rule and a harn-linked
//                       test went red on main after the tag existed (#7971,
//                       #7972).
//   first-run-gauntlet  v0.10.140 was certified and tagged with a first turn
//                       that never performed its tool call (#8986). The linked
//                       suite is the Rust TUI and never assembles a Swift host
//                       session, so it was green on that runtime.
//
// So the rehearsal grows one leg per surface, each only when a candidate
// revision was supplied. That `if:` is the hazard this module exists for. A
// skipped GitHub job is coloured like a success, so a leg that never ran would
// let a candidate through while reporting green — the exact shape of the
// failure the gate is meant to prevent, one level up.
//
// The rule is therefore stated in both directions, for every leg:
//   no candidate  -> the leg is not owed, and its absence is correct
//   a candidate   -> the leg MUST have left a receipt, that receipt must name
//                    the candidate revision and this leg's suite, and the job
//                    must have succeeded
//   harn-linked   -> the receipt MUST also carry the producer's actual outcome
//                    and both pipeline exit codes; deleting them is not a pass
//
// A receipt naming a different revision is the subtle one. Without that check
// the leg could build this repository's already-published pin, pass, and report
// a candidate as proven while never having compiled it.

export interface CandidateLegReceipt {
  revision: string
  suite: string
  testsRun: number
  /** Required by the harn-linked gate; the gauntlet has its own measured contract. */
  observation?: LinkedSuiteObservation
}

export interface LinkedSuiteObservation {
  outcome: "passed" | "failed" | "cancelled" | "skipped" | "unmeasured"
  producerExitCode: number | null
  logExitCode: number | null
}

function exitCode(value: unknown): value is number {
  return Number.isInteger(value) && Number(value) >= 0 && Number(value) <= 255
}

function linkedObservation(value: unknown): LinkedSuiteObservation {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    throw new Error("candidate suite observation must be an object")
  }
  const row = value as Record<string, unknown>
  const outcomes = ["passed", "failed", "cancelled", "skipped", "unmeasured"]
  if (typeof row.outcome !== "string" || !outcomes.includes(row.outcome) ||
    !(row.producerExitCode === null || exitCode(row.producerExitCode)) ||
    !(row.logExitCode === null || exitCode(row.logExitCode))) {
    throw new Error("candidate suite observation has missing or invalid outcome/exit codes")
  }
  if ((row.outcome === "passed" || row.outcome === "failed") &&
    (!exitCode(row.producerExitCode) || !exitCode(row.logExitCode))) {
    throw new Error("a reached candidate suite must carry both actual pipeline exit codes")
  }
  if (row.outcome === "passed" && (row.producerExitCode !== 0 || row.logExitCode !== 0)) {
    throw new Error("a nonzero candidate producer or log writer cannot report passed")
  }
  return row as unknown as LinkedSuiteObservation
}

/** The always-run receipt records failure without turning it into qualification. */
export function linkedSuiteReceipt(input: {
  revision: string
  stepResult: string
  producerText: string
  logText: string
  optionalLiveProbesUnmeasured: unknown
}): CandidateLegReceipt & { optionalLiveProbesUnmeasured: readonly string[] } {
  const revision = input.revision.toLowerCase()
  if (!/^[0-9a-f]{40}$/.test(revision)) {
    throw new Error("candidate receipt requires the exact source revision")
  }
  if (!["success", "failure", "cancelled", "skipped"].includes(input.stepResult)) {
    throw new Error("candidate suite has no known terminal step outcome")
  }
  const probes = input.optionalLiveProbesUnmeasured
  if (!Array.isArray(probes) || probes.some((probe) => typeof probe !== "string" || probe === "")) {
    throw new Error("optional live probe census must be an explicit string array")
  }
  let producerExitCode: number | null = null
  let logExitCode: number | null = null
  if (input.producerText.trim() !== "") {
    const producer: unknown = JSON.parse(input.producerText)
    if (producer === null || typeof producer !== "object" || Array.isArray(producer)) {
      throw new Error("candidate producer result must be an object")
    }
    const row = producer as Record<string, unknown>
    if (typeof row.revision !== "string" || row.revision.toLowerCase() !== revision ||
      !exitCode(row.producerExitCode) || !exitCode(row.logExitCode)) {
      throw new Error("candidate producer result has mismatched identity or partial exit status")
    }
    producerExitCode = row.producerExitCode
    logExitCode = row.logExitCode
  }
  const reached = producerExitCode !== null
  const outcome = input.stepResult === "cancelled" ? "cancelled"
    : input.stepResult === "skipped" ? "skipped"
      : !reached ? "unmeasured"
        : input.stepResult === "success" && producerExitCode === 0 && logExitCode === 0 ? "passed" : "failed"
  let testsRun = 0
  if (reached && outcome !== "skipped" && outcome !== "cancelled") {
    for (const result of input.logText.matchAll(/^test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed;/gm)) {
      testsRun += Number(result[1]) + Number(result[2])
    }
  }
  return {
    revision, suite: "harn-linked", testsRun,
    optionalLiveProbesUnmeasured: probes,
    observation: linkedObservation({ outcome, producerExitCode, logExitCode }),
  }
}

/** One candidate leg: the suite its receipt must name and where the workflow hands it over. */
export interface CandidateLeg {
  /** The reusable workflow job that executes this candidate-only proof. */
  job: string
  /** The receipt's `suite`, and the leg's name in every message. */
  suite: string
  /** What `testsRun` counts for this leg, for the zero-count refusal. */
  unit: string
  /** The surface a red here means is broken, for the refusal a reader acts on. */
  surface: string
  /** Environment variable carrying `needs.<job>.result`. */
  resultEnv: string
  /** Environment variable carrying the job's `receipt` output. */
  receiptEnv: string
}

/** Every leg a candidate owes. The workflow must hand each one over. */
export const CANDIDATE_LEGS: readonly CandidateLeg[] = [
  {
    job: "candidate-harn-linked",
    suite: "harn-linked",
    unit: "tests",
    surface: "the surface a Harn runtime change breaks first",
    resultEnv: "PRETAG_LEG_RESULT",
    receiptEnv: "PRETAG_LEG_RECEIPT",
  },
  {
    job: "candidate-first-run-gauntlet",
    suite: "first-run-gauntlet",
    unit: "stages",
    surface: "the Swift host session assembly and first turn a person reaches first",
    resultEnv: "PRETAG_GAUNTLET_LEG_RESULT",
    receiptEnv: "PRETAG_GAUNTLET_LEG_RECEIPT",
  },
]

export interface CandidateLegInput {
  leg: CandidateLeg
  /** The dispatch's `source_revision`. Empty on every published-pin rehearsal. */
  sourceRevision: string
  /** The GitHub `needs.<job>.result` for the leg: success, failure, skipped, cancelled. */
  legResult: string
  /** Parsed receipt, or undefined when the leg wrote none. */
  receipt?: CandidateLegReceipt
}

export interface CandidateLegVerdict {
  errors: string[]
  /** True when a candidate was named, so a reader can tell "owed" from "clean". */
  owed: boolean
  /** Exact source suite ran and its producer failed, rather than setup or logging. */
  reachedFailure: boolean
}

export function parseCandidateLegReceipt(raw: string): CandidateLegReceipt | undefined {
  const text = raw.trim()
  if (text === "") return undefined
  let parsed: unknown
  try {
    parsed = JSON.parse(text)
  } catch {
    throw new Error(`candidate leg receipt is not JSON: ${text.slice(0, 120)}`)
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("candidate leg receipt must be a JSON object")
  }
  const record = parsed as Record<string, unknown>
  const revision = typeof record.revision === "string" ? record.revision : ""
  const suite = typeof record.suite === "string" ? record.suite : ""
  const testsRun = typeof record.testsRun === "number" ? record.testsRun : Number.NaN
  if (revision === "" || suite === "" || !Number.isSafeInteger(testsRun) || testsRun < 0) {
    throw new Error(
      "candidate leg receipt must carry revision, suite and testsRun; " +
        `got ${JSON.stringify(record)}`,
    )
  }
  const observation = record.observation === undefined ? undefined : linkedObservation(record.observation)
  return observation === undefined ? { revision, suite, testsRun } : { revision, suite, testsRun, observation }
}

export function judgeCandidateLeg(input: CandidateLegInput): CandidateLegVerdict {
  const { leg } = input
  const revision = input.sourceRevision.trim().toLowerCase()
  const errors: string[] = []
  if (revision === "") {
    // A published-pin rehearsal owes nothing here. Say so rather than passing
    // silently, so a reader can tell this apart from a leg that was owed.
    return { errors, owed: false, reachedFailure: false }
  }

  if (input.receipt === undefined) {
    errors.push(
      `A Harn candidate (${revision}) was rehearsed, but the ${leg.suite} leg left no ` +
        "receipt. A skipped job is coloured like a success, so treat this as DID NOT RUN. " +
        `The candidate is not proven against ${leg.surface}.`,
    )
  } else {
    if (leg.suite === "harn-linked" && input.receipt.observation === undefined) {
      errors.push("The harn-linked receipt left no producer observation; a test count cannot qualify the candidate without its actual outcome and exit codes.")
    }
    if (input.receipt.observation !== undefined && input.receipt.observation.outcome !== "passed") {
      errors.push(`The ${leg.suite} producer observation is '${input.receipt.observation.outcome}', ` +
        `exit=${input.receipt.observation.producerExitCode ?? "unmeasured"}, ` +
        `logExit=${input.receipt.observation.logExitCode ?? "unmeasured"}; this cannot qualify a candidate.`)
    }
    if (input.receipt.suite !== leg.suite) {
      errors.push(
        `The ${leg.suite} leg's receipt names the '${input.receipt.suite}' suite. ` +
          "One leg's receipt cannot stand in for another's.",
      )
    }
    if (input.receipt.revision.trim().toLowerCase() !== revision) {
      errors.push(
        `The ${leg.suite} leg ran against ${input.receipt.revision}, not the candidate ` +
          `${revision}. A leg that builds the published pin proves nothing about the candidate.`,
      )
    }
    if (input.receipt.testsRun <= 0) {
      errors.push(
        `The ${leg.suite} leg reported 0 ${leg.unit} run. Compiling the suite is not ` +
          "running it, and the rule this gate exists for is only observable at run time.",
      )
    }
  }

  if (input.legResult !== "success") {
    errors.push(
      `The ${leg.suite} leg ended '${input.legResult}'. Read that job before tagging ` +
        `${revision}; this is ${leg.surface}.`,
    )
  }

  const receipt = input.receipt
  const reachedFailure = input.legResult === "failure" && receipt !== undefined &&
    receipt.revision.trim().toLowerCase() === revision && /^[0-9a-f]{40}$/.test(revision) &&
    receipt.suite === leg.suite && receipt.testsRun > 0 &&
    receipt.observation?.outcome === "failed" &&
    receipt.observation.producerExitCode !== null && receipt.observation.producerExitCode > 0 &&
    receipt.observation.logExitCode === 0
  return { errors, owed: true, reachedFailure }
}

/** The facts the gauntlet leg's receipt is built from, all measured on the runner. */
export interface GauntletReceiptInput {
  /** The gauntlet's JSON report, as `run-first-run-gauntlet.sh` wrote it. */
  reportText: string
  /** `.harn-source-revision` from the bundle `fetch-harn` built, or "" when absent. */
  bundledRevision: string
  /** SHA-256 of the bundle's `harn` binary. */
  bundledDigest: string
  /** SHA-256 of the binary the gauntlet's `harn_binary` stage says it resolved. */
  measuredDigest: string
}

/** Where the gauntlet says it found its runtime, for the caller to hash. */
export function gauntletMeasuredBinary(reportText: string): string {
  const stage = gauntletStages(reportText).find((row) => row?.id === "harn_binary")
  const binary = stage?.facts?.harn_binary_path
  if (stage?.status !== "passed" || typeof binary !== "string" || binary === "") {
    throw new Error(
      "the gauntlet report has no passing harn_binary stage naming the runtime it ran, " +
        "so nothing ties its verdict to the candidate",
    )
  }
  return binary
}

/**
 * The gauntlet leg's receipt, or a refusal naming why the run proves nothing.
 *
 * The revision comes from the bundle, not from the dispatch input, and the
 * bundle is tied to the run by digest. Echoing the input would let a run that
 * resolved some other runtime — a stale `~/.cargo/bin/harn` on a self-hosted
 * runner, which the product search order reaches when the bundle is missing —
 * report the candidate as proven. That is the same failure the harn-linked
 * leg's revision check exists for, one layer further down.
 */
export function gauntletReceipt(input: GauntletReceiptInput): CandidateLegReceipt {
  const revision = input.bundledRevision.trim()
  if (revision === "") {
    throw new Error(
      "the bundled Harn runtime carries no source revision, so it was not built from a " +
        "candidate commit",
    )
  }
  if (input.measuredDigest !== input.bundledDigest) {
    throw new Error(
      `the gauntlet ran a Harn runtime (sha256 ${input.measuredDigest}) other than the ` +
        `candidate bundle (sha256 ${input.bundledDigest}), so its verdict is not about ` +
        "the candidate",
    )
  }
  const stagesPassed = gauntletStages(input.reportText).filter(
    (row) => row?.status === "passed",
  ).length
  return { revision, suite: "first-run-gauntlet", testsRun: stagesPassed }
}

interface GauntletStage {
  id?: unknown
  status?: unknown
  facts?: Record<string, unknown>
}

function gauntletStages(reportText: string): GauntletStage[] {
  // One JSON line on stdout; take the last non-empty line, as the gauntlet's
  // own gate does, so a stray warning ahead of it cannot break parsing.
  const line = reportText.split("\n").map((row) => row.trim()).filter(Boolean).at(-1) ?? ""
  let report: unknown
  try {
    report = JSON.parse(line)
  } catch {
    throw new Error("the gauntlet report is not JSON")
  }
  const stages = (report as { stages?: unknown } | null)?.stages
  if (!Array.isArray(stages)) throw new Error("the gauntlet report has no stages array")
  return stages as GauntletStage[]
}
