#!/usr/bin/env -S node --experimental-strip-types --no-warnings

// Fails when measurement infrastructure and the product loop stop being two
// separate worlds.
//
// THE CLASS THIS KILLS. Burin ships one coding agent. The rubric judge, the
// checklist grader, BurinBench, the A/B overlays and the meter stick exist so we
// can find out how good that agent is; none of them runs in a customer's
// session. When a piece of that apparatus reaches into the loop it is measuring,
// two things break at once. The measurement stops being about the shipped
// product, because the graded session executed code no user has. And the product
// grows a continuation mechanism whose owner is a grader, which nobody can reason
// about from the loop's own source.
//
// That is not hypothetical. `scripts/lib/run-eval/checklist-repair.harn` used to
// append the rubric grader's unmet criteria to the actor's task and re-enter the
// agent loop after a green verifier. Every trial that took that path measured a
// two-shot agent with a semantic hint, and reported it as pass@1.
//
// THE MAP. `scripts/config/loop-boundary.json` names the two worlds by directory
// and names the exactly three seams that may cross:
//
//   1. flag-variant injection, read-only into the loop;
//   2. the typed `pipeline_input` task/verify contract, set once before turn one;
//   3. the canonical event, transcript and receipt streams, read-only out.
//
// WHAT THIS GATE PROVES, AND WHAT IT DOES NOT. It proves six structural
// statements about the committed tree: the loop does not import the apparatus;
// the apparatus does not call the loop's session-steering entry points; the
// apparatus starts actor sessions only at declared sites; the apparatus does not
// resolve a product flag through the in-loop flag client (which would give one
// flag two defaults); every flag declared eval-layer is genuinely read outside
// the loop; and the crossings we removed have not come back by name.
//
// It does NOT prove that a declared launch site is benign, that a seam carries
// what it says it carries, or that a mid-session steering effect cannot be built
// out of primitives none of these rules name. Those are review questions. This
// gate makes the cheap regressions impossible and the expensive ones visible as
// a registry edit.
//
// EVERY RULE COUNTS WHAT IT READ. A rule that discovers nothing reports zero
// violations, and a green earned that way is indistinguishable from a green
// earned on a clean tree. Each rule below returns its own census and every
// census is asserted non-zero, so a renamed directory fails the gate instead of
// silently switching it off.

import { execFileSync } from "node:child_process"
import { readFileSync, lstatSync } from "node:fs"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

import { isTestFile } from "./check-tracked-flag-live-read.ts"
import { loadEvalFlagCatalog } from "./lib/eval-flag-catalog.ts"
import { gateReadFile, requireEvidence } from "./lib/gate-evidence.ts"
import { stripComments } from "./lib/strip-comments.ts"

const GATE = "check-loop-boundary"
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const SKIP_DIRS = new Set([".build", "node_modules", "dist", ".git", "target"])
const BOUNDARY_REL = gateReadFile(GATE, "boundary")

export type SeamDecl = {
  id: string
  direction: string
  mechanism: string
  owner: string
  contract: string
}

export type LaunchSiteDecl = {
  file: string
  function: string
  count: number
  role: string
  justification: string
}

export type Boundary = {
  schemaVersion: number
  productLoop: { summary: string; harnRoots: string[]; nonHarnRoots: string[] }
  productLoopTests: {
    summary: string
    harnRoots: string[]
    declaredOutsideImporters: { file: string; reason: string }[]
  }
  outsideTheLoop: { summary: string; harnRoots: string[]; nonHarnRoots: string[] }
  allowedSeams: SeamDecl[]
  sessionSteeringSymbols: { summary: string; symbols: string[] }
  inLoopFlagReaders: { summary: string; symbols: string[] }
  actorLaunchSites: {
    summary: string
    launcher: string
    searchRoots: string[]
    sites: LaunchSiteDecl[]
  }
  bannedSymbols: { summary: string; symbols: { name: string; reason: string }[] }
}

export type Violation = { rule: string; where: string; detail: string }
export type RuleResult = { rule: string; census: number; corpus: string; violations: Violation[] }

export function loadBoundary(): Boundary {
  const parsed = JSON.parse(readFileSync(path.resolve(ROOT, BOUNDARY_REL), "utf8")) as Boundary
  requireEvidence(parsed.productLoop?.harnRoots?.length ?? 0, GATE, `product-loop harn roots`)
  requireEvidence(parsed.outsideTheLoop?.harnRoots?.length ?? 0, GATE, `outside-the-loop harn roots`)
  requireEvidence(parsed.allowedSeams?.length ?? 0, GATE, `declared seams`)
  return parsed
}

/**
 * Every `.harn` file under `roots`, repository-relative and sorted. Git's
 * candidate set (tracked plus new unignored files) keeps ignored scratch such
 * as `.harn-tmp/`, which concurrent CI steps create and delete, out of the walk.
 */
export function harnFilesUnder(roots: string[]): string[] {
  const output = execFileSync(
    "git",
    ["ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", ...roots],
    { cwd: ROOT, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 },
  )
  return output
    .split("\0")
    .filter((file) => file.endsWith(".harn") && !file.split("/").some((part) => SKIP_DIRS.has(part)))
    .filter((file) => lstatSync(path.resolve(ROOT, file), { throwIfNoEntry: false })?.isFile())
    .sort()
}

function source(repoRel: string): string {
  return stripComments(readFileSync(path.resolve(ROOT, repoRel), "utf8"), "slash")
}

/** Whether `repoRel` sits inside one of `roots` (directory containment, not prefix). */
export function underRoot(repoRel: string, roots: string[]): boolean {
  return roots.some((root) => repoRel === root || repoRel.startsWith(`${root}/`))
}

/**
 * The module path of every `from "<path>"` in a `.harn` source, resolved against
 * the importing file when it is relative.
 *
 * A `std/...` or bare specifier is a Harn builtin module and resolves to itself;
 * only a relative path can escape a tree, which is the only escape this rule is
 * looking for.
 */
export function importTargets(repoRel: string, code: string): string[] {
  const dir = path.posix.dirname(repoRel)
  const targets: string[] = []
  for (const m of code.matchAll(/\bfrom\s+"([^"]+)"/g)) {
    const spec = m[1]
    targets.push(spec.startsWith(".") ? path.posix.normalize(path.posix.join(dir, spec)) : spec)
  }
  return targets
}

/** Call sites of `symbol` in `code`, as 1-based line numbers, skipping its own definition. */
export function callSites(code: string, symbol: string): number[] {
  const lines: number[] = []
  const re = new RegExp(`\\b${symbol}\\s*\\(`, "g")
  for (const m of code.matchAll(re)) {
    const before = code.slice(Math.max(0, m.index! - 12), m.index!)
    if (/(?:pub\s+)?fn\s+$/.test(before)) continue
    lines.push(code.slice(0, m.index!).split("\n").length)
  }
  return lines
}

/** The name of the `fn` whose body encloses `offset`, or "" at file scope. */
export function enclosingFunction(code: string, offset: number): string {
  let name = ""
  for (const m of code.matchAll(/(?:pub\s+)?fn\s+([A-Za-z_]\w*)\s*\(/g)) {
    if (m.index !== undefined && m.index < offset) name = m[1]
    else break
  }
  return name
}

/** RULE 1 — the loop never imports the apparatus that measures it. */
export function ruleProductImportsOutside(boundary: Boundary): RuleResult {
  const files = harnFilesUnder(boundary.productLoop.harnRoots)
  const violations: Violation[] = []
  for (const file of files) {
    for (const target of importTargets(file, source(file))) {
      if (!underRoot(target, boundary.outsideTheLoop.harnRoots)) continue
      violations.push({
        rule: "product-imports-outside",
        where: file,
        detail:
          `imports "${target}", which lives outside the product loop. A module a customer's `
          + `session loads must not come from the measurement apparatus: whatever it contributes `
          + `is code no shipped session has, so the trial stops measuring the product. Move the `
          + `shared logic into the loop and let ${target} import it, which is the direction the `
          + `boundary allows.`,
      })
    }
  }
  return {
    rule: "product-imports-outside",
    census: files.length,
    corpus: `product-loop .harn files under ${boundary.productLoop.harnRoots.join(", ")}`,
    violations,
  }
}

/** RULE 2 — the apparatus never steers the session it is grading. */
export function ruleOutsideCallsSteering(boundary: Boundary): RuleResult {
  const files = harnFilesUnder(boundary.outsideTheLoop.harnRoots).filter((f) => !isTestFile(f))
  const violations: Violation[] = []
  for (const file of files) {
    const code = source(file)
    for (const symbol of boundary.sessionSteeringSymbols.symbols) {
      for (const line of callSites(code, symbol)) {
        violations.push({
          rule: "outside-calls-steering",
          where: `${file}:${line}`,
          detail:
            `calls the session-steering entry point \`${symbol}\`. Outside-the-loop code observes `
            + `and grades a session; changing its instructions or goal mid-flight makes the `
            + `grader a participant, and the number the trial reports is then about the grader `
            + `too. Record the finding as evidence instead.`,
        })
      }
    }
  }
  return {
    rule: "outside-calls-steering",
    census: files.length,
    corpus: `live outside-the-loop .harn files under ${boundary.outsideTheLoop.harnRoots.join(", ")}`,
    violations,
  }
}

/**
 * RULE 3 — actor sessions start only where the registry says they start.
 *
 * A count per enclosing function rather than a line number: a line number
 * rots on the next edit above it, and the question the reader has is which
 * routine launches a session, not which line does.
 *
 * Each declared site names its own file. The sites shared one file until the
 * eval runner was split along its module boundaries, and a single file was only
 * ever an artifact of that runner being one 11,000-line module, never part of
 * the question this rule asks.
 *
 * The whole corpus is searched, not just the declared files, so a launch that
 * appears in a file nobody declared is refused rather than unseen. That is the
 * direction that matters: a rule that only reads the files the registry names
 * cannot discover a launch site the registry does not know about, and its green
 * would mean nothing more than that the registry agrees with itself.
 */
export function ruleActorLaunchSites(boundary: Boundary): RuleResult {
  const decl = boundary.actorLaunchSites
  // Test files are excluded: this rule governs the apparatus's own code, and a
  // suite that asserts on where a launch sits necessarily writes the launcher's
  // name in a string literal, which is a mention rather than a call.
  const files = harnFilesUnder(decl.searchRoots).filter((file) => !isTestFile(file))
  requireEvidence(files.length, GATE, `actor-launch corpus under ${decl.searchRoots.join(", ")}`)
  const re = new RegExp(`\\b${decl.launcher}\\s*\\(`, "g")
  const found = new Map<string, number>()
  for (const file of files) {
    const code = source(file)
    for (const m of code.matchAll(re)) {
      const before = code.slice(Math.max(0, m.index! - 12), m.index!)
      if (/(?:pub\s+)?fn\s+$/.test(before)) continue
      const key = `${file}::${enclosingFunction(code, m.index!)}`
      found.set(key, (found.get(key) ?? 0) + 1)
    }
  }
  const declared = new Map(decl.sites.map((s) => [`${s.file}::${s.function}`, s.count]))
  const violations: Violation[] = []
  const where = (key: string): string => {
    const [file, fn] = key.split("::")
    return `${file} ${fn}()`
  }
  for (const [key, count] of found) {
    const want = declared.get(key)
    if (want === undefined) {
      violations.push({
        rule: "actor-launch-sites",
        where: where(key),
        detail:
          `starts ${count} actor session(s) through \`${decl.launcher}\`, and no such site is `
          + `declared in ${BOUNDARY_REL}. Starting a session from measurement code is how the `
          + `checklist-repair re-entry got in: it looked like an ordinary launch and was in fact `
          + `the grader running the actor again with its own feedback. Declare the site with its `
          + `file and role, or route the work through an existing one.`,
      })
      continue
    }
    if (want !== count) {
      violations.push({
        rule: "actor-launch-sites",
        where: where(key),
        detail:
          `starts ${count} actor session(s) but ${BOUNDARY_REL} declares ${want}. Reconcile the `
          + `count, naming what the new launch is for.`,
      })
    }
  }
  for (const [key, want] of declared) {
    if (found.has(key)) continue
    violations.push({
      rule: "actor-launch-sites",
      where: where(key),
      detail:
        `is declared as an actor launch site with ${want} launch(es) and has none. A declaration `
        + `for a site that no longer exists makes the census larger than what was measured; drop `
        + `the row, or correct its file if the function moved.`,
    })
  }
  return {
    rule: "actor-launch-sites",
    census: decl.sites.reduce((sum, site) => sum + site.count, 0),
    corpus: `declared \`${decl.launcher}\` launch sites across ${files.length} file(s)`,
    violations,
  }
}

/**
 * Keep measurement reads outside the product's frozen host snapshot.
 * Shipping defaults are shared data; resolved overlays belong to the evaluator.
 */
export function ruleOutsideUsesInLoopFlagReader(boundary: Boundary): RuleResult {
  const files = harnFilesUnder(boundary.outsideTheLoop.harnRoots).filter((f) => !isTestFile(f))
  const violations: Violation[] = []
  for (const file of files) {
    const code = source(file)
    for (const symbol of boundary.inLoopFlagReaders.symbols) {
      for (const line of callSites(code, symbol)) {
        violations.push({
          rule: "outside-uses-in-loop-flag-reader",
          where: `${file}:${line}`,
          detail:
            `reads the product's frozen host snapshot through \`${symbol}\`. `
            + `Read the evaluator's resolved overlay dict (\`resolve_overlay\`) instead.`,
        })
      }
    }
  }
  return {
    rule: "outside-uses-in-loop-flag-reader",
    census: files.length,
    corpus: `live outside-the-loop .harn files under ${boundary.outsideTheLoop.harnRoots.join(", ")}`,
    violations,
  }
}

/**
 * Every flag declared for the evaluator must have an evaluator reader.
 */
export function ruleEvalLayerFlagsReadOutside(boundary: Boundary): RuleResult {
  const flags = loadEvalFlagCatalog().eval_layer
  const files = harnFilesUnder(boundary.outsideTheLoop.harnRoots).filter((f) => !isTestFile(f))
  requireEvidence(files.length, GATE, `live outside-the-loop .harn files`)
  const blob = files.map((file) => source(file)).join("\n")
  const violations: Violation[] = []
  for (const flag of flags) {
    if (blob.includes(`"${flag}"`)) continue
    violations.push({
      rule: "eval-layer-flags-read-outside",
      where: flag,
      detail:
        `is declared in eval_layer_flags() but its literal appears in no live outside-the-loop `
        + `module. Give it a reader, or `
        + `drop it from the roster.`,
    })
  }
  return {
    rule: "eval-layer-flags-read-outside",
    census: flags.length,
    corpus: `flags declared in eval_layer_flags()`,
    violations,
  }
}

/** RULE 6 — a removed crossing stays removed. */
export function ruleBannedSymbols(boundary: Boundary): RuleResult {
  const roots = [...boundary.productLoop.harnRoots, ...boundary.outsideTheLoop.harnRoots]
  const files = harnFilesUnder(roots)
  const violations: Violation[] = []
  for (const file of files) {
    const code = source(file)
    for (const banned of boundary.bannedSymbols.symbols) {
      if (!new RegExp(`\\b${banned.name}\\b`).test(code)) continue
      const line = code.slice(0, code.search(new RegExp(`\\b${banned.name}\\b`))).split("\n").length
      violations.push({
        rule: "banned-symbols",
        where: `${file}:${line}`,
        detail: `names \`${banned.name}\`, a crossing that was removed. ${banned.reason}`,
      })
    }
  }
  return {
    rule: "banned-symbols",
    census: boundary.bannedSymbols.symbols.length,
    corpus: `removed crossings declared in ${BOUNDARY_REL}`,
    violations,
  }
}

/**
 * RULE 7 — the product's test tree may reach out, but only where it says it does.
 *
 * `pipeline-tests` is not in a customer's session, so importing an eval-side
 * module as a grading oracle is legitimate: several suites prove a tracked flag
 * is live-reachable by driving the eval's own overlay reader and entry gates.
 * The coupling runs the other way, though. Renaming an eval-side export breaks
 * the product's test tree, and nothing said so until CI did — this rule is here
 * because that is exactly how this change first went red.
 */
export function ruleProductTestsImportOutside(boundary: Boundary): RuleResult {
  const decl = boundary.productLoopTests
  const files = harnFilesUnder(decl.harnRoots)
  const declared = new Map(decl.declaredOutsideImporters.map((row) => [row.file, row.reason]))
  const found = new Set<string>()
  const violations: Violation[] = []
  for (const file of files) {
    const targets = importTargets(file, source(file)).filter((target) =>
      underRoot(target, boundary.outsideTheLoop.harnRoots),
    )
    if (targets.length === 0) continue
    found.add(file)
    if (declared.has(file)) continue
    violations.push({
      rule: "product-tests-import-outside",
      where: file,
      detail:
        `imports ${targets.join(", ")} from outside the loop without a row in ${BOUNDARY_REL}. `
        + `A product-side test may use the apparatus as a grading oracle, but the coupling is `
        + `real in both directions: an eval-side rename breaks this suite. Declare it with the `
        + `reason it needs the oracle.`,
    })
  }
  for (const [file] of declared) {
    if (found.has(file)) continue
    violations.push({
      rule: "product-tests-import-outside",
      where: file,
      detail:
        `is declared as a product-side test that imports outside the loop, and imports nothing `
        + `from there. A declaration for a coupling that is gone makes the census larger than `
        + `what was measured; drop the row.`,
    })
  }
  return {
    rule: "product-tests-import-outside",
    census: files.length,
    corpus: `product-loop test .harn files under ${decl.harnRoots.join(", ")}`,
    violations,
  }
}

export function evaluate(boundary: Boundary = loadBoundary()): RuleResult[] {
  return [
    ruleProductImportsOutside(boundary),
    ruleOutsideCallsSteering(boundary),
    ruleActorLaunchSites(boundary),
    ruleOutsideUsesInLoopFlagReader(boundary),
    ruleEvalLayerFlagsReadOutside(boundary),
    ruleBannedSymbols(boundary),
    ruleProductTestsImportOutside(boundary),
  ]
}

function main(): void {
  const results = evaluate()
  requireEvidence(results.length, GATE, "boundary rules")
  for (const result of results) {
    requireEvidence(result.census, GATE, result.corpus)
  }
  const violations = results.flatMap((result) => result.violations)
  const census = results.map((r) => `${r.rule} ${r.census}`).join(", ")
  if (violations.length === 0) {
    console.log(`${GATE}: OK — ${results.length} rules, all clean (checked ${census}).`)
    return
  }
  console.error(
    `${GATE}: ${violations.length} boundary violation(s) across ${results.length} rules `
      + `(checked ${census}).\n`,
  )
  for (const violation of violations) {
    console.error(`    [${violation.rule}] ${violation.where}: ${violation.detail}\n`)
  }
  process.exit(1)
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main()
}
