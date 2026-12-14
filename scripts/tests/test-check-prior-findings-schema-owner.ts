#!/usr/bin/env node
// The prior-findings schema-owner guard, exercised against fixture trees.
//
// The point of these cases is that the gate can FAIL. A one-owner guard is a
// search that finds nothing, and a search that finds nothing looks identical
// to a search that was pointed at the wrong place, ran against an empty tree,
// or matched a literal nobody writes any more. So every case here forces a
// known answer through the same path, including the two ways this gate could
// pass while protecting nothing.
import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join } from "node:path"
import process from "node:process"

const GATE = join(process.cwd(), "scripts/check-prior-findings-schema-owner.ts")
const OWNER = "Sources/BurinCore/Resources/pipelines/lib/runtime/review-prior-findings.harn"

function write(root: string, path: string, text: string): void {
  const full = join(root, path)
  mkdirSync(dirname(full), { recursive: true })
  writeFileSync(full, text)
}

/** A fixture repository, since the gate reads the git index, not the disk. */
function fixture(files: Record<string, string>): string {
  const root = mkdtempSync(join(tmpdir(), "schema-owner-"))
  execFileSync("git", ["-C", root, "init", "-q"])
  for (const [path, text] of Object.entries(files)) write(root, path, text)
  execFileSync("git", ["-C", root, "add", "-A"])
  return root
}

function run(root: string, gate: string = GATE): { status: number; out: string } {
  const result = spawnSync(
    process.execPath,
    ["--experimental-strip-types", "--no-warnings", gate, "--root", root],
    { encoding: "utf8" },
  )
  return { status: result.status ?? -1, out: `${result.stdout}${result.stderr}` }
}

const ownerDeclaration =
  'pub const REVIEW_PRIOR_FINDINGS_SCHEMA: string = "burin.review_prior_findings.v2"\n'

/** The Harn file that owns the review receipt's version. */
const RECEIPT_OWNER = "Sources/BurinCore/Resources/pipelines/lib/runtime/review-receipt.harn"

const receiptOwnerDeclaration =
  'pub const REVIEW_RECEIPT_SCHEMA: string = "burin.review_findings.v4"\n'

/** The Harn file that owns the staged deliverable's version. */
const STAGING_OWNER = "Sources/BurinCore/Resources/pipelines/lib/runtime/deliverable-loop.harn"

const stagingOwnerDeclaration =
  'pub const DELIVERABLE_STAGING_SCHEMA: string = "burin.staged_deliverable.v1"\n'

/**
 * A contract declared on two surfaces, agreeing, that the registry does not
 * classify.
 *
 * Every fixture carries it because rule 1 refuses to pass over an empty
 * census: a tree where nothing is shared would let the drift rule go green
 * while covering nothing, which is the failure this guard is about.
 *
 * It is deliberately an UNREGISTERED name. An owned or retired contract
 * cannot serve as the shared pair, because the ownership rule would refuse
 * its second declaration before the drift rule ever ran.
 */
const sharedHarn = 'pub const PAIR: string = "burin.unclassified_pair.v1"\n'
const sharedRust = 'const PAIR: &str = "burin.unclassified_pair.v1";\n'
const SHARED = "Sources/BurinCore/Resources/pipelines/lib/runtime/unclassified.harn"
const SHARED_RS = "crates/burin-tui/util/src/unclassified.rs"

/**
 * The declarations every host exception promises still exist.
 *
 * A fixture without them fails on the registry-rot rule rather than on the
 * rule under test, so each case starts from a tree the registry describes
 * truthfully and then breaks exactly one thing.
 */
const EXCEPTION_DECLARATIONS: Record<string, string> = {
  "crates/burin-tui/util/src/model_catalog_selector_routes.rs":
    'const ROUTES: &str = "burin.selector_routes.v1";\n',
  "crates/burin-tui/protocol/src/remote_session.rs":
    'const GOAL: &str = "burin.session_goal_observation.v1";\n',
  "crates/burin-tui/protocol/src/agent_event.rs":
    'const ATTEMPTS: &str = "burin.llm_provider_attempts.v1";\n',
  "scripts/lib/selector-routes-projection.mjs":
    'export const ROUTES = "burin.selector_routes.v1"\n',
  "scripts/lib/model-catalog-selector.harn":
    'const ROUTES = "burin.selector_routes.v1"\n',
  "Sources/BurinCore/Resources/pipelines/lib/agent/session_goal.harn":
    'const GOAL = "burin.session_goal_observation.v1"\n',
  "Sources/BurinCore/Resources/pipelines/lib/runtime/llm-caller.harn":
    'pub const ATTEMPTS = "burin.llm_provider_attempts.v1"\n',
}

const AUTHORITY_OWNER = "Sources/BurinCore/Resources/pipelines/lib/host/run-trust.harn"

/** A tree the registry describes truthfully, plus whatever the case adds. */
function tree(extra: Record<string, string>): Record<string, string> {
  return {
    [OWNER]: ownerDeclaration,
    [RECEIPT_OWNER]: receiptOwnerDeclaration,
    [STAGING_OWNER]: stagingOwnerDeclaration,
    [SHARED]: sharedHarn,
    [SHARED_RS]: sharedRust,
    [AUTHORITY_OWNER]: 'const AUTHORITY =\n  "burin.verifier_authority.v1"\n',
    ...EXCEPTION_DECLARATIONS,
    ...extra,
  }
}

// ACCEPT: each owner exists, each host exception has exactly its registered
// declarations, and every shared version agrees.
{
  const root = fixture(tree({
    "crates/burin-tui/headless/src/subcommands/engine/pipeline_input.rs":
      "#[serde(deny_unknown_fields)]\nstruct PriorFindingsInput { schema: String }\n",
  }))
  const { status, out } = run(root)
  assert.equal(status, 0, out)
  assert.match(out, /4 contract\(s\) with one owner/)
  assert.match(out, /1 retired/)
  assert.match(out, /3 host exceptions; 0 pending/)
  for (const base of ["selector_routes", "session_goal_observation", "llm_provider_attempts"]) {
    assert.match(out, new RegExp(`exception  burin\\.${base}  .+`))
  }
  rmSync(root, { recursive: true, force: true })
}

// The owner file must contain one declaration, not just be the only file.
for (const [file, declaration] of [
  [OWNER, ownerDeclaration],
  [RECEIPT_OWNER, receiptOwnerDeclaration],
  [STAGING_OWNER, stagingOwnerDeclaration],
  [AUTHORITY_OWNER, 'const AUTHORITY = "burin.verifier_authority.v1"\n'],
] as const) {
  const duplicate = declaration.replace(/\bconst\s+(\w+)/, "const $1_COPY")
  const root = fixture(tree({[file]: declaration + duplicate}))
  const {status, out} = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /must declare exactly once/)
  rmSync(root, {recursive: true, force: true})
}

// RULE 1 NEGATIVE CONTROL: a shared contract drifts between surfaces. This is
// the general skew, and merge-base artifact reuse makes it reachable on
// purpose.
{
  const root = fixture(tree({
    [SHARED_RS]: 'const PAIR: &str = "burin.unclassified_pair.v2";\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /declared at more than one version across surfaces/)
  rmSync(root, { recursive: true, force: true })
}

// THE EXTENSION LIST IS THE CENSUS BOUNDARY, and a short one is invisible.
// Classifying only .rs, .harn and .ts skipped a shipped .mjs producer, so a
// one-sided bump of the Rust copy of burin.selector_routes passed the guard
// while the JavaScript projection still emitted v1.
// This is the reviewer's own reproduction.
{
  const root = fixture(tree({
    "crates/burin-tui/util/src/model_catalog_selector_routes.rs":
      'const ROUTES: &str = "burin.selector_routes.v2";\n',
    "scripts/lib/selector-routes-projection.mjs":
      'export const SELECTOR_ROUTES_SCHEMA = "burin.selector_routes.v1"\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /burin\.selector_routes is declared at more than one version/)
  assert.match(out, /selector-routes-projection\.mjs:1 \(js\)/)
  rmSync(root, { recursive: true, force: true })
}

// The same boundary on the Swift surface, which declares four contracts today
// and was equally unmeasured.
{
  const root = fixture(tree({
    "Sources/BurinCore/Context/Snapshot.swift":
      'static let schemaIdentifier = "burin.unclassified_pair.v2"\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /burin\.unclassified_pair is declared at more than one version/)
  assert.match(out, /Snapshot\.swift:1 \(swift\)/)
  rmSync(root, { recursive: true, force: true })
}

// RULE 2 NEGATIVE CONTROL: the Rust copy of the OWNED contract comes back,
// agreeing. Rule 1 cannot catch this because the versions match. It is a
// second owner rather than a drift, and it is how the drift starts.
{
  const root = fixture(tree({
    "crates/burin-tui/headless/src/subcommands/engine/pipeline_input.rs":
      'const PRIOR_FINDINGS_SCHEMA: &str = "burin.review_prior_findings.v2";\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /must be declared nowhere else/)
  rmSync(root, { recursive: true, force: true })
}

// RULE 2 NEGATIVE CONTROL, THE SURFACE THE CRATES-ONLY FILTER MISSED: the
// second declaration is a TypeScript producer, agreeing with the owner. This
// is the shape the guard shipped blind to: the
// gatherer wrote its own copy of the literal, the owned rule only rejected
// rows under crates/, and the gate reported one owner over two declarations.
// Rule 1 stays silent here because the versions agree, which is exactly the
// state a later one-sided bump turns into a repository-wide review outage.
{
  const root = fixture(tree({
    "scripts/lib/burin-review.ts":
      'export const PRIOR_FINDINGS_SCHEMA = "burin.review_prior_findings.v2"\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /must be declared nowhere else/)
  assert.match(out, /scripts\/lib\/burin-review\.ts:1 \(js\)/)
  rmSync(root, { recursive: true, force: true })
}

// EVERY DECLARATION FORM, not just the one the first matcher happened to
// accept. The TypeScript pattern once required a bare `const NAME = "..."`,
// so a type annotation or a different binding keyword declared the owned
// string and walked past the ownership rule. Each form below is a real way to
// write the same second owner, and each must be refused.
for (const [form, file, text] of [
  ["typed const", "scripts/lib/burin-review.ts",
    'export const PRIOR_FINDINGS_SCHEMA: string = "burin.review_prior_findings.v2"\n'],
  ["multiline typed const", "scripts/lib/burin-review.ts",
    'export const PRIOR_FINDINGS_SCHEMA: string =\n  "burin.review_prior_findings.v2"\n'],
  ["multiline harn const", "Sources/BurinCore/Resources/pipelines/lib/runtime/other.harn",
    'pub const PRIOR_FINDINGS: string =\n  "burin.review_prior_findings.v2"\n'],
  ["let", "scripts/lib/burin-review.ts",
    'let priorFindingsSchema = "burin.review_prior_findings.v2"\n'],
  ["var", "scripts/lib/burin-review.ts",
    'var priorFindingsSchema = "burin.review_prior_findings.v2"\n'],
  ["lowercase const", "scripts/lib/burin-review.ts",
    'const priorFindingsSchema = "burin.review_prior_findings.v2"\n'],
  ["rust static", "crates/burin-tui/util/src/prior_findings.rs",
    'static PRIOR_FINDINGS_SCHEMA: &str = "burin.review_prior_findings.v2";\n'],
  ["rust const with lifetime", "crates/burin-tui/util/src/prior_findings.rs",
    "const PRIOR_FINDINGS_SCHEMA: &'static str = \"burin.review_prior_findings.v2\";\n"],
  ["harn typed const", "Sources/BurinCore/Resources/pipelines/lib/runtime/other.harn",
    'pub const PRIOR_FINDINGS: string = "burin.review_prior_findings.v2"\n'],
  ["mjs const", "scripts/lib/prior-findings-projection.mjs",
    'export const PRIOR_FINDINGS_SCHEMA = "burin.review_prior_findings.v2"\n'],
  ["mts typed const", "scripts/lib/prior-findings.mts",
    'export const PRIOR_FINDINGS_SCHEMA: string = "burin.review_prior_findings.v2"\n'],
  ["cjs var", "scripts/lib/prior-findings.cjs",
    'var PRIOR_FINDINGS_SCHEMA = "burin.review_prior_findings.v2"\n'],
  ["swift static let", "Sources/BurinCore/Review/PriorFindings.swift",
    'static let priorFindingsSchema = "burin.review_prior_findings.v2"\n'],
  ["swift typed static let", "Sources/BurinCore/Review/PriorFindings.swift",
    'static let priorFindingsSchema: String = "burin.review_prior_findings.v2"\n'],
] as const) {
  const root = fixture(tree({ [file]: text }))
  const { status, out } = run(root)
  assert.equal(status, 1, `${form} was not refused: ${out}`)
  assert.match(out, /must be declared nowhere else/, form)
  rmSync(root, { recursive: true, force: true })
}

// PER-CONTRACT NEGATIVE CONTROL for the receipt version promoted to a single owner.
// The headless host used to re-check it, which is the second owner that deletion removed. If that constant comes back, the guard must
// say so; otherwise the deletion is not shown to have closed the class.
{
  const root = fixture(tree({
    "crates/burin-tui/headless/src/subcommands/engine.rs":
      'const REVIEW_RECEIPT_SCHEMA: &str = "burin.review_findings.v4";\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /burin\.review_findings is owned by/)
  assert.match(out, /must be declared nowhere else/)
  rmSync(root, { recursive: true, force: true })
}

// PER-CONTRACT NEGATIVE CONTROL for the retired contract. Its whole claim is
// that no surface declares the string, because the renderer validates the
// document's shape instead. A declaration reappearing anywhere makes the
// registry describe a repository that does not exist, and an unenforced
// retirement is indistinguishable from a forgotten one.
{
  const root = fixture(tree({
    "crates/burin-tui/util/src/review_repo_context.rs":
      'pub const SCHEMA: &str = "burin.review_repo_context.v1";\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /registered as retired and must be declared nowhere/)
  assert.match(out, /Recorded reason: the renderer validates the document's shape/)
  rmSync(root, { recursive: true, force: true })
}

// Every newly owned contract rejects a restored Rust declaration, even when
// its version agrees. Deleting the host copy without this control is vacuous.
{
  const root = fixture(tree({
    "crates/burin-tui/headless/src/session_goal_input.rs":
      'const AUTHORITY: &str = "burin.verifier_authority.v1";\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /burin\.verifier_authority is owned by/)
  assert.match(out, /must be declared nowhere else/)
  rmSync(root, { recursive: true, force: true })
}

// Exceptions cannot rot in either direction or drift. Check each declaration,
// including the Harn consumers that were formerly invisible inline literals.
for (const [file, declaration] of Object.entries(EXCEPTION_DECLARATIONS)) {
  for (const [replacement, expected] of [
    ["", /exception declarations changed: missing/],
    [declaration.replace(".v1", ".v999"), /declared at more than one version/],
    [declaration + declaration.replace(/\bconst\s+(\w+)/, "const $1_COPY"),
      /exception declarations changed:.*duplicate/],
  ] as const) {
    const root = fixture(tree({[file]: replacement}))
    const {status, out} = run(root)
    assert.equal(status, 1, `${file}: ${out}`)
    assert.match(out, expected)
    rmSync(root, {recursive: true, force: true})
  }
  const root = fixture(tree({"crates/burin-tui/util/src/intruder.rs": declaration}))
  const {status, out} = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /exception declarations changed: missing \[\]; unexpected \[crates/)
  rmSync(root, {recursive: true, force: true})
}

// Keep the transitional pending rule tested even though no pending rows remain.
// Only change registry data in a private guard copy, leaving the real evaluator.
{
  const root = fixture(tree({"crates/burin-tui/util/src/model_catalog_selector_routes.rs": ""}))
  const source = readFileSync(GATE, "utf8")
  const pending = source.replace(
    'base: "burin.selector_routes",\n    status: "exception",',
    'base: "burin.selector_routes",\n    status: "pending",',
  )
  assert.notEqual(pending, source, "the pending control must change the registry")
  write(root, "guard.ts", pending)
  const {status, out} = run(root, join(root, "guard.ts"))
  assert.equal(status, 1, out)
  assert.match(out, /burin\.selector_routes is registered as pending/)
  rmSync(root, {recursive: true, force: true})
}

// THE OWNED CONTRACT GOING AWAY IS NOT A PASS. With no declaration anywhere,
// nothing under crates/ can be a second copy and a naive search reports
// success over a contract that no longer exists.
{
  const root = fixture(tree({ [OWNER]: 'pub const OTHER: string = "unrelated"\n' }))
  const { status, out } = run(root)
  assert.equal(status, 1, out)
  assert.match(out, /registered as owned by .* and no declaration is there/)
  rmSync(root, { recursive: true, force: true })
}

// MENTIONS ARE NOT DECLARATIONS. A test feeding a deliberately wrong version
// is doing its job, and the real tree has several. A guard over occurrences
// would red on good negative fixtures and get switched off.
{
  const root = fixture(tree({
    "scripts/tests/test-something.ts":
      'assert.throws(() => parse({schema: "burin.review_findings.v1"}), /schema/)\n',
  }))
  const { status, out } = run(root)
  assert.equal(status, 0, out)
  rmSync(root, { recursive: true, force: true })
}

// An UNTRACKED copy is out of scope by design: it cannot reach CI, and
// reading the working tree would red on a scratch file nobody ships.
{
  const root = fixture(tree({}))
  write(root, "crates/scratch.rs", 'const X: &str = "burin.review_prior_findings.v1";\n')
  const { status, out } = run(root)
  assert.equal(status, 0, out)
  rmSync(root, { recursive: true, force: true })
}

// THE REAL REPOSITORY, not only fixtures. A guard proven on synthetic trees
// has not shown the tree it ships in complies, and the registry's pending
// paths are claims about that tree specifically.
{
  const { status, out } = run(process.cwd())
  assert.equal(status, 0, out)
  assert.match(out, /4 contract\(s\) with one owner/)
  assert.match(out, /1 retired/)
  assert.match(out, /3 host exceptions; 0 pending/)
}

console.log("cross-surface schema guard: accept, drift, second-owner (rust), second-owner (js), mjs census gap, swift census gap, receipt and verifier second owners, retirement undone, every declaration form, exception drift/missing/intruder controls, pending registry-rot, owner-gone, mentions, untracked, real tree passed")
