#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Fails when a verdict producer can emit a POSITIVE disposition
// (met / done / pass / complete / green / confirmed) on a path that did NOT
// prove the underlying condition — the verdict-integrity ("vacuity") class:
// a judge/gate/check reporting SUCCESS without the deciding check actually
// running and returning. This is the recurring class the fleet has whack-a-moled
// ~30 times in five weeks (goal-judge fail-open #5247, done-judge #5250,
// advisory-judge dead knobs #5251, 18/42 vacuous gates #5087/#5094, 0-match
// green #4768, dangling verdict receipts). Every prior fix moved the decision
// inside ONE producer; none added an author-time invariant that makes the class
// impossible. This gate is that invariant, modeled on the proven
// `check-tracked-flag-live-read` gate (#5190): enumerate producers, walk the
// source, red on a positive-without-proof site.
//
// TWO detectors, deliberately different in kind:
//
//   D1 — FAIL-OPEN AFFORDANCE (baseline-frozen ratchet).
//     The `fail_open` knob/marker literal (`fail_open_on_error: true` in a call
//     policy, or `fail_open: true` in a return dict). Its mere presence is the
//     affordance by which a producer can synthesize a disposition on a judge
//     error, and its SAFETY DIRECTION is not decidable at the call site — the
//     same `fail_open_on_error: true` maps to a SAFE `continue` in the
//     completion judge but mapped to an UNSAFE `met: true` in the goal judge
//     until #5247 fixed it. Because the direction is per-producer free choice,
//     the literal itself is the thing to freeze and drive to zero. The current
//     live occurrences are grandfathered in `verdict-fail-open-baseline.json`;
//     the gate fails on any NEW site and on any baselined file whose count
//     GROWS. PR2 (typed three-valued Verdict in Harn std) deletes the knob and
//     burns the baseline to zero, at which point this detector hard-fails on any.
//
//   D2 — POSITIVE-VERDICT-CARRYING-ITS-OWN-FAILURE (hard-fail, zero baseline).
//     A return/dict literal that asserts a positive disposition — any of the six
//     declared vocabulary words in BOOLEAN form
//     (`met|done|pass|complete|green|confirm: true`, natural spellings incl.
//     `passed`/`completed`/`confirmed`) or STRING form
//     (`verdict|disposition: "met|done|pass|complete|green|confirmed"`) — while
//     ALSO carrying a failure marker in the same brace group (`fail_open`,
//     `unavailable`, `cancelled`, `timeout`). This is the exact goal-judge
//     smoking gun — `{met: true, fail_open: true, error: "goal_judge_unavailable"}`
//     — a verdict declaring both "it passed" and "I could not check." The
//     boolean and string branches cover the SAME vocabulary on purpose: an
//     asymmetry would let `{done: true, unavailable: true}` evade while
//     `verdict: "done"` was caught. It is the invariant in one line: a positive
//     disposition may not co-exist with a BOOLEAN sibling flag declaring its own
//     unavailability. This detector is GREEN on the tree today (the
//     fail-closed goal judge returns `{met: false, judge_unavailable: true}`),
//     so it hard-fails forward with no grandfathering.
//
// SCOPE / LIMITATION: this is a STATIC, literal/co-location gate. It proves that
// no producer emits the two syntactic anti-patterns above; it does not prove
// runtime three-valuedness (that is PR2's typed `Verdict` normalizer, whose
// positive constructor is unconstructable without a resolvable proof receipt).
// This gate is the cheap author-time floor beneath that contract, and the ratchet
// that keeps the ground already won (#5247/#5251) from regressing.
//
// Three D2 gaps are DELIBERATE, not oversights, and are closed by PR2's typed
// Verdict rather than by widening this static gate (widening them would trade
// real false positives for marginal coverage):
//   (a) Failure-as-STRING. The failure marker is boolean-flag-only
//       (`unavailable: true`), so a failure expressed as a string VALUE —
//       `{met: true, error: "goal_judge_unavailable"}` — is not caught here. A
//       bare substring match would red on provenance strings like
//       `feedback_source: "unavailable"`, which are not failure claims (this is
//       why run-eval's dry-run preview contract is correctly green). The typed
//       Verdict makes the string case unconstructable at the source.
//   (b) One-level nesting. `{unavailable: true, result: {met: true}}` evades by
//       design — the failure marker is scoped to DIRECT siblings of the positive
//       disposition (see `topLevelOnly`) so an unrelated inner branch cannot
//       false-trip it.
//   (c) Non-vocabulary synonyms (`success`/`ok`/`valid`) are out of the six
//       declared words on purpose; adding them without evidence they name
//       verdicts would broaden false-positive surface.

import { readdirSync, readFileSync, lstatSync, writeFileSync, existsSync } from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

import {
  gateInputDirs,
  gateReadFile,
  gateReadRoots,
  gateReadsName,
  requireEvidence,
} from "./lib/gate-evidence.ts"
import { stripComments } from "./check-tracked-flag-live-read.ts"

const GATE = "check-verdict-proof"
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
// Verdict producers live in the pipeline runtime; `scripts` carries the eval
// orchestration that also emits dispositions. Both are scanned so a fail-open
// added in either surface is caught (scripts is clean today, so its baseline is
// empty and any new site there is red).
const SCAN_DIRS = gateReadRoots(GATE)
const SKIP_DIRS = new Set([".build", ".harn", "node_modules", "dist", ".git", "pipeline-tests"])
const BASELINE_REL = gateReadFile(GATE, "baseline")

// D1: the fail-open affordance literal, in a NON-COMMENT position. Matches the
// `fail_open` prefix so it catches BOTH the return marker (`fail_open: true`)
// and the call-policy knob (`fail_open_on_error: true`) — `_` is a word char,
// so a trailing `\b` would miss the knob. The prose spelling `fail-open`
// (hyphen) in comments is not the affordance and is stripped anyway.
const FAIL_OPEN_LITERAL = /\bfail_open/g

// D2: a positive disposition asserted in a dict/return literal. The BOOLEAN
// branch and the STRING branch MUST cover the SAME declared six-word vocabulary
// (met/done/pass/complete/green/confirmed) — an asymmetry is a silent bypass: if
// the bool branch omitted `done`, an author could reintroduce the exact fail-open
// bug as `{done: true, unavailable: true}` and evade the gate while the string
// form `verdict: "done"` was caught. The bool branch therefore matches each
// word's natural boolean-key spelling (`passed`/`completed`/`confirmed` as well
// as `pass`/`complete`/`confirm`).
const POSITIVE_DISPOSITION =
  /\b(?:met|done|pass(?:ed)?|completed?|green|confirm(?:ed)?)\s*:\s*true\b|\b(?:verdict|disposition)\s*:\s*"(?:met|done|pass|complete|green|confirmed)"/
// D2: a BOOLEAN failure flag that must never be a direct sibling of a positive
// disposition. A producer that reports success may not simultaneously declare —
// as a `<flag>: true` on the same verdict — that the check failed-open, was
// unavailable, cancelled, or timed out. Deliberately the boolean-flag form, not
// a bare substring: a provenance STRING value like
// `feedback_source: "unavailable"` is not a claim that this verdict could not be
// computed, so it must not trip the gate (it is why the dry-run preview contract
// in run-eval is correctly green). This also keeps D2 catching what D1 cannot:
// `{met: true, judge_unavailable: true}` fabricates a positive with NO `fail_open`
// literal for D1 to see.
const FAILURE_MARKER = /\bfail_open\w*\s*:\s*true\b|\b\w*unavailable\s*:\s*true\b|\bcancell?ed\s*:\s*true\b|\btimed?_?out\s*:\s*true\b/

type Baseline = Record<string, number>

interface Violation {
  file: string
  detail: string
}

function toRepoPath(absolutePath: string, repositoryRoot = ROOT): string {
  return path.relative(repositoryRoot, absolutePath).split(path.sep).join("/")
}

/** A .harn file is test code — not a live producer — if it sits in a test tree
 *  or is a `test_*` file. Fail-open shapes in tests are fixtures, not wiring. */
function isTestFile(repoRel: string): boolean {
  const segments = repoRel.split("/")
  if (segments.some((s) => s === "tests" || s === "pipeline-tests")) return true
  const base = segments[segments.length - 1]
  return base.startsWith("test_") || base.includes("_test_helpers")
}

function listLiveHarnFiles(repositoryRoot = ROOT): string[] {
  const files: string[] = []
  const absoluteDirs = gateInputDirs(repositoryRoot, GATE)
  function visit(root: string, dir: string): void {
    for (const name of readdirSync(dir).sort()) {
      const abs = path.join(dir, name)
      const stat = lstatSync(abs)
      if (stat.isSymbolicLink()) continue
      if (stat.isDirectory()) {
        if (!SKIP_DIRS.has(name)) visit(root, abs)
        continue
      }
      if (!stat.isFile() || !gateReadsName(GATE, root, name)) continue
      const rel = toRepoPath(abs, repositoryRoot)
      if (isTestFile(rel)) continue
      files.push(abs)
    }
  }
  for (const [index, dir] of absoluteDirs.entries()) visit(SCAN_DIRS[index], dir)
  requireEvidence(files.length, GATE, `live .harn producers under ${SCAN_DIRS.join(", ")}`)
  return files.sort()
}

/** Count D1 fail-open affordance literals in one file's live (comment-stripped)
 *  source. */
function countFailOpen(code: string): number {
  const matches = code.match(FAIL_OPEN_LITERAL)
  return matches ? matches.length : 0
}

/** The innermost balanced `{...}` group that directly encloses `index`, as a
 *  [start, end) span. Null when `index` is not inside any brace group. Walking
 *  from the position OUT to its immediate enclosing dict is what makes D2
 *  precise: it tests the return/dict literal the disposition actually lives in,
 *  not some large enclosing function body where an unrelated `timeout` in
 *  another branch would co-occur. */
function innermostGroup(code: string, index: number): [number, number] | null {
  let depth = 0
  let start = -1
  for (let i = index; i >= 0; i--) {
    if (code[i] === "}") depth++
    else if (code[i] === "{") {
      if (depth === 0) {
        start = i
        break
      }
      depth--
    }
  }
  if (start < 0) return null
  let d = 0
  for (let j = start; j < code.length; j++) {
    if (code[j] === "{") d++
    else if (code[j] === "}") {
      d--
      if (d === 0) return [start, j + 1]
    }
  }
  return null
}

/** A dict literal with its nested child `{...}` groups blanked out, so only the
 *  TOP-LEVEL keys of that literal remain. This scopes the failure-marker test to
 *  DIRECT SIBLINGS of the positive disposition — `{met: true, fail_open: true}`
 *  is a hit, but `{met: true, meta: {timeout: 5}}` (timeout nested in a child)
 *  is not. */
function topLevelOnly(group: string): string {
  let out = ""
  let depth = 0
  for (let i = 0; i < group.length; i++) {
    const c = group[i]
    if (c === "{") {
      depth++
      // Keep the outermost braces (depth 1) but blank the interior of children.
      if (depth <= 1) out += c
      continue
    }
    if (c === "}") {
      if (depth <= 1) out += c
      depth--
      continue
    }
    if (depth <= 1) out += c
  }
  return out
}

/** D2 violations: the innermost dict literal around each positive disposition,
 *  when that literal ALSO declares a failure marker as a direct sibling. Pure
 *  over its input so the test can assert on fixtures. */
function findPositiveWithFailure(code: string): string[] {
  const hits: string[] = []
  const seen = new Set<number>()
  const re = new RegExp(POSITIVE_DISPOSITION.source, "g")
  let m: RegExpExecArray | null
  while ((m = re.exec(code)) !== null) {
    const span = innermostGroup(code, m.index)
    if (!span) continue
    if (seen.has(span[0])) continue
    seen.add(span[0])
    const group = code.slice(span[0], span[1])
    if (FAILURE_MARKER.test(topLevelOnly(group))) {
      hits.push(group.replace(/\s+/g, " ").trim().slice(0, 160))
    }
  }
  return hits
}

/** Scan the tree, returning per-file D1 counts and the flat list of D2 hits.
 *  Pure over the file list so tests can drive it with fixture paths. */
function scan(files: string[]): { d1Counts: Baseline; d2Hits: Violation[] } {
  const d1Counts: Baseline = {}
  const d2Hits: Violation[] = []
  for (const file of files) {
    const code = stripComments(readFileSync(file, "utf8"))
    const rel = toRepoPath(file)
    const n = countFailOpen(code)
    if (n > 0) d1Counts[rel] = n
    for (const hit of findPositiveWithFailure(code)) d2Hits.push({ file: rel, detail: hit })
  }
  return { d1Counts, d2Hits }
}

function loadBaseline(): Baseline {
  const abs = path.resolve(ROOT, BASELINE_REL)
  if (!existsSync(abs)) {
    throw new Error(`${GATE}: baseline missing at ${BASELINE_REL} — run with --write to seed it`)
  }
  const parsed: unknown = JSON.parse(readFileSync(abs, "utf8"))
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new Error(`${GATE}: ${BASELINE_REL} is not a {file: count} object`)
  }
  const baseline: Baseline = {}
  for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
    if (typeof v !== "number" || !Number.isInteger(v) || v < 1) {
      throw new Error(`${GATE}: ${BASELINE_REL} entry ${k} must be a positive integer`)
    }
    baseline[k] = v
  }
  return baseline
}

/** D1 diff: NEW files with any fail-open, and baselined files whose count GREW.
 *  A count that shrank is fine (progress) but leaves the baseline STALE — the
 *  caller reports it so PR2 can ratchet it down with --write. Pure. */
function diffD1(
  counts: Baseline,
  baseline: Baseline,
): { newSites: Violation[]; grown: Violation[]; stale: string[] } {
  const newSites: Violation[] = []
  const grown: Violation[] = []
  for (const [file, count] of Object.entries(counts)) {
    const allowed = baseline[file] ?? 0
    if (allowed === 0) {
      newSites.push({ file, detail: `${count} fail-open literal(s), not in baseline` })
    } else if (count > allowed) {
      grown.push({ file, detail: `${count} fail-open literal(s), baseline allows ${allowed}` })
    }
  }
  const stale: string[] = []
  for (const [file, allowed] of Object.entries(baseline)) {
    const now = counts[file] ?? 0
    if (now < allowed) stale.push(`${file}: baseline ${allowed}, now ${now}`)
  }
  return { newSites, grown, stale }
}

function writeBaseline(counts: Baseline): void {
  const sorted: Baseline = {}
  for (const file of Object.keys(counts).sort()) sorted[file] = counts[file]
  writeFileSync(path.resolve(ROOT, BASELINE_REL), JSON.stringify(sorted, null, 2) + "\n")
  console.log(`${GATE}: wrote baseline (${Object.keys(sorted).length} files) to ${BASELINE_REL}`)
}

function main(): void {
  const write = process.argv.includes("--write")
  const files = listLiveHarnFiles()
  const { d1Counts, d2Hits } = scan(files)

  if (write) {
    writeBaseline(d1Counts)
    return
  }

  const baseline = loadBaseline()
  const { newSites, grown, stale } = diffD1(d1Counts, baseline)
  let failed = false

  if (d2Hits.length > 0) {
    failed = true
    console.error(
      `${GATE}: POSITIVE VERDICT CARRYING ITS OWN FAILURE (D2) — a producer asserts a\n` +
        "  positive disposition (met/done/pass/complete/green/confirmed) in the SAME dict\n" +
        "  that declares the check failed-open / was unavailable / cancelled / timed out.\n" +
        "  A verdict may not report success and non-verification at once. Return a typed\n" +
        "  NOT-met / indeterminate disposition on that path instead:\n",
    )
    for (const v of d2Hits) console.error(`    ${v.file}: ${v.detail}`)
  }

  if (newSites.length > 0 || grown.length > 0) {
    failed = true
    console.error(
      `\n${GATE}: NEW FAIL-OPEN AFFORDANCE (D1) — a \`fail_open\` knob/marker appeared in a\n` +
        "  verdict producer beyond the grandfathered baseline. The fail-open direction is\n" +
        "  not decidable at the call site; do not add the knob. Fail CLOSED (return a typed\n" +
        `  NOT-met/indeterminate disposition on judge error), or if this is intentional and\n` +
        `  reviewed, update ${BASELINE_REL} via \`--write\`:\n`,
    )
    for (const v of [...newSites, ...grown]) console.error(`    ${v.file}: ${v.detail}`)
  }

  if (failed) {
    process.exit(1)
  }

  if (stale.length > 0) {
    console.log(`${GATE}: OK (baseline can ratchet down — run --write to tighten):`)
    for (const s of stale) console.log(`    ${s}`)
    return
  }

  console.log(
    `${GATE}: OK — no positive-verdict-with-failure (D2=0), fail-open affordances within ` +
      `baseline (${Object.keys(baseline).length} grandfathered file(s)).`,
  )
}

// Run as a CLI; importing the module (for tests) must not execute the gate.
if (import.meta.url === `file://${process.argv[1]}`) {
  main()
}

export {
  countFailOpen,
  innermostGroup,
  topLevelOnly,
  findPositiveWithFailure,
  scan,
  diffD1,
  listLiveHarnFiles,
  loadBaseline,
  toRepoPath,
}
