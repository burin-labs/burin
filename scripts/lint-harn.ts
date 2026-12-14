// `pnpm run lint:harn` — the Harn drift + lint + checks.
//
// This list is the SINGLE SOURCE OF TRUTH for those checks, and CI runs it by
// invoking this file's language and policies scopes. That is load-bearing, not a
// convenience: CI used to hand-copy a SUBSET of these commands into its own
// `run:` block, which meant two lists, only one of them enforced anywhere but a
// laptop, and nothing making them agree. They drifted, and #4976 landed three
// defects through the gap at once — an unwired test script, an uncounted
// duration limit that had the census RED on main for a day, and three
// HARN-TYP-006 errors that `check:scripts` catches locally and CI never ran.
//
// Jobs marked language are language checks; generated projections are their own
// fast local scope; all others are repository policies. All three scopes run on
// main. The workflow owns PR surface selection, so changes
// to a module still check its callers throughout the selected Harn surface.
// Adding a job here is what wires it into CI. Do not add a Harn check
// straight to a workflow `run:` block — a check that isn't in this list is a
// check contributors can't run locally, and one that is here but not in CI is a
// check that only fails after merge.
//
// This used to be a ~20-link `&&` chain in package.json that ran every check
// strictly one after another, so the wall time was the *sum* of every Harn
// invocation's startup + parse cost. The checks are independent and read-only
// (each `--check`, `harn lint`, `harn check`, and `fmt --check` only inspects
// files; none mutate the tree), so they can run concurrently. This driver
// hands the job list to the shared `run-parallel-checks.ts` worker pool, the
// same harness `lint`, `lint:ts`, and `typecheck` already use.
//
// Concurrency is capped (not unbounded) because several jobs shell out to the
// Harn binary over large pipeline directories; a bounded pool keeps a wide
// fan-out from thrashing memory on smaller machines while still collapsing the
// serial tail. Override with `BURIN_LINT_HARN_CONCURRENCY=<n>` (1 = serial,
// for bisecting a flaky check).

import { spawnSync } from "node:child_process"
import { readCpuCapacity } from "./lib/cpu-capacity.ts"
import path from "node:path"
import process from "node:process"
import { fileURLToPath, pathToFileURL } from "node:url"
import { runIndexProjections } from "./lib/index-projections.ts"

export type Job = import("./run-parallel-checks.ts").Job & {
  language?: true
  projection?: true
  // The owning generator's source-only priming command. Setup runs it outside
  // the repair sandbox: unavailable inputs fail, while generated drift remains
  // repairable. Ordinary projection checks keep their original commands.
  harnSource?: string
  // CI runs these policies only after installing the locked Node dependencies.
  nodeDependencies?: true
  // A language check whose measured cost is large enough that it must own a
  // workflow job of its own. The pool this driver feeds is sized by core
  // count, so on the 2-core hosted runner the main-only Harn lint job gets two
  // slots for the whole language scope; one 261-second check inside a
  // 665-second corpus then decides the job's wall clock. `heavy` is the
  // registry's answer to which checks are split out, so the workflow names a
  // scope instead of hand-copying labels (the drift this file exists to stop).
  heavy?: true
  // THE WRITER THAT MAKES THIS CHECK PASS, for `pnpm run codegen`.
  //
  // A projection check says an artifact is stale; this says what regenerates
  // it. Both live on one row because the alternative is what #8423 found: a
  // check list and a writer list that only a person joins, so a fix-forward
  // is a hunt through package.json and a new projection can arrive with no
  // way to regenerate it at all. `codegen:<name>` runs that package script;
  // anything else is run as a command.
  write?: string
  // ...or, for a row that checks something it does not own, who does write
  // it. Every `projection` row must carry exactly one of these two, which
  // `run-codegen.ts --check-registry` enforces, so "no writer" is a stated
  // fact with a reason rather than an omission that reads like one.
  writtenBy?: string
  // Runs after every other writer. A manifest that enumerates the tree reads
  // files the other writers produce, so regenerating it first records the
  // tree as it was.
  writeLast?: true
  // Why the commit hook leaves this row to CI's generated-projections job,
  // which runs the whole scope on every pull request.
  notInCommitHook?: string
}

export type LintHarnOptions = {
  filters: string[]
  list: boolean
  scope?: LintHarnScope
  staged?: true
  commitHook?: true
  changedSince?: string
}

// `language` stays the union of `language-heavy` and `language-light` so a
// local `--scope language` still runs exactly what the two CI jobs run
// between them. `selectLintHarnScope` asserts that partition rather than
// trusting it.
export type LintHarnScope =
  | "all"
  | "language"
  | "language-heavy"
  | "language-light"
  | "projections"
  | "policies"
  | "policies-bootstrap"
  | "policies-installed"
  | "harn-source"

const LINT_HARN_SCOPES: readonly LintHarnScope[] = [
  "all",
  "language",
  "language-heavy",
  "language-light",
  "projections",
  "policies",
  "policies-bootstrap",
  "policies-installed",
  "harn-source",
]

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const checksScript = path.join(repoRoot, "scripts", "run-parallel-checks.ts")

// Package modules may initialize Harn's event log while they are inspected.
// Keep that runtime state out of immutable materialized package trees, where it
// would invalidate their content hashes and force an otherwise unnecessary
// network refetch.
process.env.HARN_STATE_DIR ??= path.join(repoRoot, ".build", "harn-lint-state")

// All jobs reach the pinned runtime through `./scripts/harnw`, which resolves
// the bundled/override/PATH binary and execs it (no build, so concurrent
// invocations don't race a compile).
const harnw = "./scripts/harnw"
const node = `${JSON.stringify(process.execPath)} --experimental-strip-types --no-warnings`

const FILE_LENGTH_RATCHET = "scripts/check-file-length-ratchet.harn"

/**
 * A partial clone (a runner workspace an earlier sparse checkout filtered) lacks
 * the comparison base's blobs, and the sandboxed ratchet cannot fetch them.
 * Fetch them once, unsandboxed, before the checks start.
 */
function hydrateRatchetBase(selectedJobs: Job[], cwd = repoRoot): void {
  if (!selectedJobs.some(job => job.ratchetSource === FILE_LENGTH_RATCHET)) return
  // A sparse checkout into an existing clone marks only `remote.origin.promisor`;
  // a fresh partial clone also sets `extensions.partialclone`.
  const partial = spawnSync(
    "git", ["config", "--get-regexp", "^(extensions\\.partialclone|remote\\..*\\.promisor)$"],
    { cwd, encoding: "utf8" },
  )
  if (partial.status !== 0 || partial.stdout.trim() === "") return
  const hydrated = spawnSync(harnw, ["run", "--no-sandbox", FILE_LENGTH_RATCHET, "--", "--hydrate"], {
    cwd, stdio: "inherit",
  })
  if (hydrated.status !== 0) {
    process.stderr.write("file-length ratchet: could not hydrate the comparison base in this partial clone\n")
    process.exit(1)
  }
}

function ratchetCommand(ratchetSource: string): Pick<Job, "command" | "ratchetSource"> {
  return {command: `${harnw} run ${ratchetSource}`, ratchetSource}
}

export const jobs: Job[] = [
  {
    label: "native-localizations",
    command: "./scripts/harnw run scripts/check-native-localizations.harn",
  },
  {
    label: "native-localizations-tests",
    command: "./scripts/harnw test scripts/tests/test_native_localizations.harn",
  },
  // Generated-artifact drift checks.
  {
    label: "owned-pr-workflows",
    command: "./scripts/harnw run scripts/check-owned-pr-workflows.harn",
    write: "./scripts/harnw run scripts/generate-owned-pr-workflows.harn",
    projection: true,
  },
  {
    label: "brand-assets",
    command: `${node} scripts/generate-brand-assets.mjs --check`,
    writtenBy: "node scripts/generate-brand-assets.mjs on macOS; AppKit and iconutil own native rasterization",
    projection: true,
  },
  {
    label: "harn-cargo-source",
    command: `${node} scripts/generate-harn-cargo-source.ts --check`,
    write: "codegen:harn-cargo-source",
    projection: true,
  },
  {
    label: "language-catalog",
    command: "./scripts/harnw run scripts/generate-language-catalog.harn -- --check",
    write: "codegen:language-catalog",
    projection: true,
  },
  {
    label: "bundle-projection",
    command: "./scripts/harnw run scripts/generate-bundle-projection.harn -- --check",
    write: "codegen:bundle-projection",
    writeLast: true,
    projection: true,
  },
  {
    label: "shortcut-reference",
    command: "./scripts/harnw run scripts/generate-shortcut-reference.harn -- --check",
    write: "codegen:shortcuts",
    projection: true,
  },
  {
    label: "slash-command-reference",
    command: "./scripts/harnw run scripts/generate-slash-command-reference.harn -- --check",
    write: "codegen:slash-commands",
    projection: true,
  },
  {
    label: "launch-surface-visibility",
    command: "./scripts/harnw run scripts/generate-launch-surface-visibility.harn -- --check",
    write: "codegen:launch-surface-visibility",
    projection: true,
  },
  {
    label: "config-reference",
    command: "./scripts/harnw run scripts/generate-config-reference.harn -- --check",
    write: "codegen:config-reference",
    projection: true,
  },
  // Ahead of the egress allowlist: `pnpm run codegen` runs writers in row
  // order, and the allowlist is projected from this catalog.
  {
    label: "model-catalog",
    command: `${node} scripts/generate-model-catalog.ts --check`,
    write: "codegen:models",
    projection: true,
  },
  {
    label: "review-verified-artifacts",
    command: `${node} scripts/generate-review-verified-artifacts.ts --check`,
    write: "codegen:review-verified-artifacts",
    projection: true,
  },
  {
    label: "provider-egress-allowlist",
    command: "./scripts/harnw run scripts/generate-provider-egress-allowlist.harn -- --check",
    write: "codegen:provider-egress-allowlist",
    projection: true,
  },
  {
    label: "repin-trigger-paths",
    command: `${node} scripts/generate-repin-trigger-paths.ts --check`,
    write: "codegen:repin-trigger-paths",
    projection: true,
  },
  {
    label: "ci-latency-baseline",
    command: `${harnw} run scripts/generate-ci-latency-baseline.harn -- --check`,
    writtenBy: "harnw run scripts/generate-ci-latency-baseline.harn -- --samples <file>, which needs sampled run durations; the baseline is a measurement, not a derivation of the tree, so a blanket regeneration cannot produce it",
    projection: true,
  },
  {
    label: "experiment-artifact-contracts",
    command: `${harnw} run scripts/generate-experiment-artifact-contracts.harn -- --check`,
    write: "codegen:experiment-artifacts",
    projection: true,
  },
  {
    label: "protocol-bindings",
    command: `${node} scripts/generate-protocol-bindings.ts --check`,
    write: `${node} scripts/generate-protocol-bindings.ts`,
    projection: true,
    harnSource: `${node} scripts/generate-protocol-bindings.ts --prefetch`,
  },
  {
    label: "side-effect-levels",
    command: `${harnw} run scripts/generate-side-effect-levels.harn`,
    write: "codegen:side-effect-levels",
    projection: true,
    // A cold build in the index snapshot also waits for a build slot.
    notInCommitHook: "it builds Rust",
  },
  {
    // Drift only. The pr-issue-subasks policy row also runs this --check ahead
    // of a 70-second checker suite, which is too slow for this scope.
    label: "issue-ask-headings",
    command: `${harnw} run scripts/generate-issue-ask-headings.harn -- --check`,
    write: "codegen:issue-ask-headings",
    projection: true,
  },
  {
    label: "command-catalog",
    command: `${harnw} run scripts/generate-command-catalog.harn -- --check`,
    write: "codegen:commands",
    projection: true,
  },
  {
    label: "host-capability-surface",
    command: "./scripts/harnw run scripts/generate-host-capability-surface.harn -- --check",
    write: "codegen:host-capabilities",
    projection: true,
  },
  {
    label: "toolchain-read-roots",
    command: `${harnw} run scripts/generate-toolchain-read-roots.harn -- --check`,
    write: "codegen:toolchain-read-roots",
    projection: true,
  },
  {
    label: "sandbox-profile-mapping",
    command: `${harnw} run scripts/generate-sandbox-profile-mapping.harn -- --check`,
    write: "codegen:sandbox-profile-mapping",
    projection: true,
  },
  {
    label: "environment-tool-catalog",
    command: `${harnw} run scripts/generate-environment-tool-catalog.harn -- --check`,
    write: "codegen:environment-tool-catalog",
    projection: true,
  },
  {
    label: "research-eval-catalog",
    command: `${harnw} run scripts/generate-research-eval-catalog.harn -- --check`,
    write: "codegen:research-eval-catalog",
    projection: true,
  },
  {
    label: "agent-tool-catalog",
    command: `${harnw} run scripts/generate-agent-tool-catalog.harn -- --check`,
    write: "codegen:agent-tool-catalog",
    projection: true,
  },
  {
    label: "harn-sandbox-exceptions",
    command: `${harnw} run scripts/check-harn-sandbox-exceptions.harn`,
    write: "codegen:harn-sandbox-exceptions",
    projection: true,
  },
  {
    label: "command-labels",
    command: "./scripts/harnw run scripts/generate-command-labels.harn -- --check",
    write: "codegen:command-labels",
    projection: true,
  },
  {
    label: "review-withholding",
    command: `${node} scripts/generate-review-withholding.ts --check`,
    projection: true,
    write: "codegen:review-withholding",
  },
  {
    label: "secret-catalog-swift",
    command: `${node} scripts/generate-secret-catalog-swift.ts --check`,
    write: "codegen:secret-catalog",
    projection: true,
    harnSource: `${node} scripts/generate-secret-catalog-swift.ts --prefetch`,
  },
  {
    label: "crystallization-bundle-swift",
    command: `${node} scripts/generate-crystallization-bundle-swift.ts --check`,
    write: "codegen:crystallization-bundle",
    projection: true,
    harnSource: `${node} scripts/generate-crystallization-bundle-swift.ts --prefetch`,
  },
  {
    label: "run-tape-format",
    command: `${node} scripts/generate-run-tape-format-swift.ts --check`,
    write: "codegen:run-tape-format",
    projection: true,
    harnSource: `${node} scripts/generate-run-tape-format-swift.ts --prefetch`,
  },
  {
    label: "support-report",
    command: "./scripts/harnw run scripts/generate-support-report-contract.harn -- --check",
    write: "codegen:support-report",
    projection: true,
  },
  {
    label: "harn-agents-sdk-drift",
    command: `${node} scripts/check-harn-agents-sdk-drift.ts`,
    write: "codegen:agents-sdk",
    projection: true,
    harnSource: `${node} scripts/check-harn-agents-sdk-drift.ts --prefetch`,
  },
  // A unit test whose verdict is decided by this machine goes red on a number
  // that has nothing to do with the change under review. This censuses the
  // served debugger surface and refuses a live-state tool the response-budget
  // sweep calls without acknowledging.
  {
    label: "hermetic-tests",
    command: `${node} scripts/check-hermetic-tests.ts`,
  },
  {
    label: "pipeline-reachability",
    command: `${harnw} run scripts/check-pipeline-reachability.harn && ${harnw} test scripts/tests/test_pipeline_reachability_harn.harn`,
  },
  {
    label: "hermetic-pipeline-tests",
    command: `${harnw} run scripts/check-hermetic-pipeline-tests.harn --`,
  },
  {
    label: "ci-step-budgets",
    command: `${node} scripts/check-ci-step-budgets.ts`,
  },
  {
    label: "design-metrics",
    command: `${harnw} run scripts/generate-design-metrics.harn`,
    write: `${harnw} run scripts/generate-design-metrics.harn -- --write`,
    projection: true,
  },
  {
    label: "theme-packs",
    command: `${harnw} run scripts/generate-theme-packs.harn`,
    write: "codegen:theme-packs",
    projection: true,
  },
  {
    label: "status-line-items",
    command: `${harnw} run scripts/generate-status-line-items.harn`,
    write: "codegen:status-line-items",
    projection: true,
  },
  {
    label: "transcript-density",
    command: `${harnw} run scripts/generate-transcript-density.harn`,
    write: "codegen:transcript-density",
    projection: true,
  },
  {
    label: "turn-stop-notices",
    command: `${harnw} run scripts/generate-turn-stop-notices.harn -- --check`,
    write: "codegen:turn-stop-notices",
    projection: true,
  },
  {
    label: "tool-side-effects",
    command: `${harnw} run scripts/generate-tool-side-effects.harn`,
    write: "codegen:tool-side-effects",
    projection: true,
  },
  {
    label: "harn-crate-pin",
    command: `${node} scripts/check-harn-crate-pin.ts`,
  },
  // The rate-limit gate re-exports a fresh catalog from the pinned harn (a
  // subprocess + temp-dir write), so it runs UNSANDBOXED; the two offline
  // catalog reads run under the default sandbox.
  {
    label: "rate-limit-drift",
    command: `${harnw} run --no-sandbox scripts/check-catalog-rate-limit-drift.harn`,
  },
  {
    label: "tool-format-footgun",
    command: `${harnw} run scripts/check-catalog-tool-format-footgun.harn`,
  },
  // Harn capability lookup is first-match-wins with no field-wise merge, so a
  // harn.toml capability row without `extends` wins whole and silently discards
  // every field it omits. Harn 0.10.117 classifies capability lookup as
  // network-observing because self-hosted providers may be probed. These rows
  // are remote providers, so the explicit ceiling grant performs no I/O while
  // keeping the runtime's effect contract honest.
  {
    label: "capability-overlay-field-drops",
    command: `${harnw} run --allow-process-network scripts/check-capability-overlay-field-drops.harn`,
  },
  // Keeps providers.toml a set of deltas rather than a second catalog: fails
  // on any entry the pinned Harn baseline already covers.
  {
    label: "provider-overlay-audit",
    command: `${node} scripts/check-provider-overlay-audit.ts`,
  },
  {
    label: "family-parity-promotion",
    command: `${harnw} run scripts/check-catalog-family-parity-promotion.harn`,
  },
  // Keeps overlay pricing tables whole: a cache-capable route Burin prices must
  // price its cached reads too, or estimate_cost_usd bills them at the full
  // input rate and overstates that route's cost by up to 10x (bc#3542).
  {
    label: "overlay-cache-tier-pricing",
    command: `${harnw} run scripts/check-catalog-overlay-cache-tier-pricing.harn`,
  },
  // Keeps streaming token counts from vanishing silently: harn asks a streaming
  // provider for usage only when its row opts in, and an undeclared row is
  // false, so calls succeed with correct content and no token counts at all
  // (bc#7091 — every local trial recorded input_tokens 0 / output_tokens 0).
  {
    label: "overlay-stream-usage-accounting",
    command: `${harnw} run scripts/check-overlay-stream-usage-accounting.harn`,
  },
  // Doc-side drift guard for the generated `burin headless` CLI reference. The
  // full-fidelity guard is the Rust test reference::tests::reference_page_is_current,
  // but that sits behind the Rust CI path filter, so a hand-edit to the page —
  // which touches no Rust file — would never reach it. This runs in the docs/lint
  // batch with no cargo build and owns the page's subcommand inventory.
  {
    label: "headless-cli-reference",
    command: `${node} scripts/check-headless-cli-reference.ts`,
    nodeDependencies: true,
    writtenBy: "make headless-reference, which renders the page from the Rust clap tree and so needs the crate built",
    projection: true,
  },
  {
    label: "harn-cli-arguments",
    command: "./scripts/harnw run scripts/generate-headless-cli-arguments.harn -- --check",
    nodeDependencies: true,
    write: "./scripts/harnw run scripts/generate-headless-cli-arguments.harn",
    projection: true,
  },
  // Coverage ratchet over the generated-artifact block above: every generated
  // file in the tree must be claimed by a group in scripts/generated-artifacts.ts
  // whose checkJobLabel is one of THESE jobs, and every generator must be
  // registered — so a new generated artifact can't land with no `--check`.
  {
    // Both halves of the codegen join, checked in CI rather than trusted: a
    // projection whose row declares no writer is a check nobody can clear,
    // and a `codegen:*` script the aggregate would not run is an artifact
    // "regenerate everything" leaves stale.
    label: "codegen-registry",
    command: `${node} scripts/run-codegen.ts --check-registry`,
    writtenBy: "nothing; it checks that every other projection row declares its writer",
    projection: true,
  },
  {
    label: "generated-artifact-coverage",
    command: `${node} scripts/check-generated-artifact-coverage.ts`,
    writtenBy: "nothing; it checks that every generated artifact is claimed and drift-guarded, and has no artifact of its own",
    projection: true,
  },
  {
    label: "tool-name-references",
    command: `${node} scripts/check-tool-name-references.ts`,
  },
  {
    label: "tracked-flag-doc-gates",
    command: `${node} scripts/check-tracked-flag-doc-gates.ts`,
  },
  {
    label: "harn-file-length-ratchet",
    ...ratchetCommand("scripts/check-file-length-ratchet.harn"),
  },
  // Run-on sentences in AGENTS.md / SKILL.md. These are read by a model that
  // cannot ask what a 53-word sentence meant, so the cap is 0 for any document
  // nobody has baselined; recorded debt is down-only.
  {
    label: "agent-prose-ratchet",
    ...ratchetCommand("scripts/check-agent-prose-ratchet.harn"),
  },
  // Model-facing directive prose belongs in `.harn.prompt` assets so every rendered
  // span names its fragment file and line. No file may add an inline directive
  // literal; a recorded file fails only when its count grows.
  {
    label: "prompt-literal-ratchet",
    ...ratchetCommand("scripts/check-prompt-literal-ratchet.harn"),
  },
  // Drift gate for the failure-marker golden (bc#5582). The corpus bodies are real
  // toolchain output and the golden records which line a model is shown FIRST on a
  // failed verify, so a silent change there is a product-behavior change. Check mode is
  // the generator with no `--write`.
  {
    label: "failure-marker-golden",
    command: `${harnw} run scripts/generate-failure-marker-golden.harn`,
  },
  // The mutation corpus is fully determined by its generator, so unlike the mined span
  // corpus its staleness is checkable anywhere — no eval archives, no model. Check mode is
  // the generator with no `--write`.
  {
    label: "tool-call-mutations",
    command: `${harnw} run scripts/generate-tool-call-mutations.harn --`,
  },
  {
    label: "dead-inner-default",
    command: `${harnw} run scripts/check-dead-inner-default.harn`,
  },
  {
    label: "tracked-flag-live-read",
    command: `${node} scripts/check-tracked-flag-live-read.ts`,
  },
  {
    label: "host-alias-fold",
    command: `${harnw} run scripts/check-host-alias-fold.harn`,
  },
  {
    label: "verdict-proof",
    command: `${node} scripts/check-verdict-proof.ts`,
  },
  {
    label: "ci-test-script-coverage",
    command: `${node} scripts/check-ci-test-script-coverage.ts`,
    nodeDependencies: true,
  },
  {
    label: "platform-surface",
    command: `${node} scripts/check-platform-surface.ts`,
  },
  {
    label: "platform-job-selection",
    command: `${node} --test scripts/tests/test-select-platform-jobs.ts`,
    nodeDependencies: true,
  },
  {
    label: "ci-tier-selection",
    command: `${node} --test scripts/tests/test-ci-selection.ts scripts/tests/test-ci-stack-selection.ts scripts/tests/test-rust-job-proof-plan.ts scripts/tests/test-job-input-identity.ts scripts/tests/test-harn-cache-warmth.ts`,
    nodeDependencies: true,
  },
  {
    // Every file a CI test exercises selects a job that runs the test before
    // landing (bc#10452).
    label: "ci-selection-closure",
    command: `${node} scripts/check-ci-selection-closure.ts && ${node} --test scripts/tests/test-ci-selection-closure.ts`,
    nodeDependencies: true,
    projection: true,
    writtenBy: "CI workflow and selection registry authors; this checks their execution projection",
    notInCommitHook: "it censuses every CI test's inputs, which takes minutes",
  },
  {
    label: "main-red-response",
    command: `${node} --test scripts/tests/test-main-red-response.ts scripts/tests/test-main-red-failure-identity.ts scripts/tests/test-release-full-suite.ts scripts/tests/test-green-checkpoint.ts scripts/tests/test-green-lag.ts scripts/tests/test-disabled-workflows.ts scripts/tests/test-release-rehearsal.ts scripts/tests/test-release-recovery-producer.ts`,
    nodeDependencies: true,
  },
  {
    label: "ci-job-observation",
    command: "npm run test:script:ci-job-observation",
    nodeDependencies: true,
  },
  {
    label: "pr-issue-subasks",
    command: "npm run test:script:pr-issue-subasks",
  },
  {
    label: "fleet-ops",
    command: `${node} --test scripts/tests/test-fleet-ops.ts scripts/tests/test-fleet-review-admission.ts scripts/tests/test-fleet-check-admission.ts scripts/tests/test-fleet-ci-scope.ts`,
  },
  {
    label: "pr-metadata-input",
    command: "npm run test:script:pr-metadata-input",
    nodeDependencies: true,
  },
  {
    label: "fixture-verdict-authority",
    command: "npm run test:script:fixture-verdict-authority",
  },
  {
    // Through the shim, never `harnw run` directly. The check reads two facts
    // out of Git, and doing that in-process spawns a child under a nested
    // sandbox that macOS refuses, which is what kept this check out of the
    // pre-commit group. The shim derives the facts with an ordinary exec and
    // passes them in as data.
    label: "harness-ownership",
    command: `${node} scripts/run-harness-ownership.ts`,
  },
  {
    label: "tracked-file-visibility",
    command: `${harnw} run scripts/check-tracked-file-visibility.harn`,
  },
  // Harn-script audits.
  {
    label: "host-surface",
    command: `${harnw} run scripts/check-harn-host-surface.harn`,
  },
  {
    // Public host and durable artifact boundaries must project named records or
    // an explicitly registered keyed/opaque map. The live inventory is the
    // enforcement surface; the companion fixture suite proves the classifier.
    label: "harn-struct-boundaries",
    command: `${node} scripts/audit-harn-struct-hotspots.ts --check-boundaries`,
  },
  {
    label: "tool-surface-consistency",
    command: `${harnw} run scripts/check-tool-surface-consistency.harn`,
  },
  {
    label: "cross-surface-matrix",
    command: `${harnw} run scripts/check-cross-surface-matrix.harn`,
  },
  {
    label: "env-registry",
    command: `${harnw} run scripts/check-env-registry.harn`,
  },
  {
    // Not a projection row: it also audits unregistered reads, and it costs
    // ~20 s, too much for every commit. It still declares its writer, because
    // the pinned runtime's std/dev/agent_gates writes this registry and a repin
    // can change it with no source change here.
    label: "agent-gates",
    command: `${harnw} run scripts/check-agent-gates.harn`,
    write: "pnpm run docs:agent-gates",
  },
  {
    // The ownership registry is policy only when the checked-in reviewable
    // paths are measured against it; an unmapped path must stop the gate.
    label: "review-ownership",
    command: `${node} scripts/check-review-ownership.ts`,
  },
  // Guards Harn's reserved `HARN_` namespace against Burin-owned names. It lived only in the root `pnpm lint` aggregate, which no
  // CI job runs, so the gate that exists to stop the class regrowing was never
  // reached on a pull request. Its behavioural coverage rides here with it.
  // bc#8710. The prior-findings packet schema string has one owner, and a
  // reintroduced second copy is silent: it compiles, and reviews stay green
  // for as long as the copies happen to agree. The break waits for the next
  // bump, and then it is every open pull request at once.
  {
    label: "prior-findings-schema-owner",
    command: `${node} scripts/check-prior-findings-schema-owner.ts`,
  },
  {
    label: "prior-findings-schema-owner-test",
    command: `${node} scripts/tests/test-check-prior-findings-schema-owner.ts`,
  },
  {
    label: "harn-env-namespace",
    command: `${node} scripts/check-harn-env-namespace.ts`,
  },
  {
    label: "harn-env-namespace-test",
    command: `${node} scripts/tests/test-harn-env-namespace-guard.ts`,
  },
  // Also orphaned: it sat only in the root `pnpm lint` aggregate, which no
  // workflow runs, so the guard over AGENTS.md/CLAUDE.md projection topology
  // never ran on a pull request. Node-only and deterministic, so it is safe
  // anywhere this job runs.
  {
    label: "agent-guidance",
    command: "./scripts/harnw run scripts/check-agent-guidance.harn",
  },
  // bc#7428: Harn owns the set of typed `session/update` extensions and
  // generates a union per host language. A kind it adds must not reach the
  // product as an untyped update, so both host consumer tables are compared
  // against the generated unions here.
  {
    label: "session-update-consumers",
    command: `${node} scripts/check-session-update-consumers.ts`,
  },
  {
    label: "agent-supervision-closeout",
    command: `${harnw} run scripts/check-agent-supervision-closeout.harn`,
  },
  {
    // bc#5683: the headline-primary model declared in
    // docs/eval/measurement-governance.md drifted from every code default for
    // roughly two months with nothing comparing the two. This check reads the
    // owner (scripts/lib/baseline-model-policy.harn), the doc's slot table, and
    // every model-id literal under scripts/, and reddens when they disagree.
    label: "baseline-model-policy",
    command: `${harnw} run scripts/check-baseline-model-policy.harn`,
  },
  {
    label: "python-boundary",
    command: `${harnw} run scripts/check-python-boundary.harn -- --check`,
  },
  // The open-source export is an allowlist over the git tree; the eval data
  // this repository owns must never be in it, by path or by copied bytes.
  {
    label: "open-source-export",
    command: `${harnw} run scripts/check-open-source-export.harn`,
  },
  // Every Burin LLM call must declare its purpose. Harn defaults an undeclared
  // call to `unattributed`, which is indistinguishable from "not yet stamped":
  // eval telemetry cannot separate the response from agent narration (#5565)
  // and --llm-mock cannot give it its own fixture bucket (#4969). Both failures
  // are silent, so the invariant is enforced structurally rather than by review.
  {
    label: "call-role-coverage",
    command: `${harnw} run scripts/check-call-role-coverage.harn`,
  },
  // Product chrome must read its color from the generated theme authority, or
  // switching theme packs leaves hard-coded blues and purples behind. Structural
  // by design: numeric color literals and the three theme-owned system hues are
  // flagged; adapters that project data into a color, and whole files that own
  // authored content colors, are not (bc#5153).
  {
    label: "chrome-colors",
    command: `${harnw} run scripts/check-chrome-colors.harn -- --check`,
  },
  // Single-reader gate: a merge-queue entry NULLS `autoMergeRequest`, so any lane
  // that reads the raw field misreports a queued PR as "auto-merge vanished" (the
  // #5015/#5028 three-lane false alarm). Every interpretation must go through
  // project_pr_merge_state() in scripts/lib/github-pr-status.harn; this forbids a
  // raw property-read anywhere else.
  {
    label: "pr-merge-state-reader",
    command: `${harnw} run scripts/check-pr-merge-state-reader.harn -- --check`,
  },
  // The no-side-by-side gate for the budget-engine cutover: every duration limit
  // must end up DERIVED from measured receipts or declared as a hang backstop
  // with a sizing rule. This counts the third category and never lets it grow.
  {
    label: "duration-limit-census",
    ...ratchetCommand("scripts/check-duration-limit-census.harn"),
  },
  // The language scope is ordered longest-measured-first, because the pool this
  // driver feeds is a bounded worker pool and a long job scheduled last is pure
  // tail. Measured on a passing main receipt (`running 14 jobs (max 2 at a
  // time)`, `parallel checks finished in 416.5s`): 665.3 seconds of work over
  // two slots has a perfect-packing floor of 332.6s, and the registry order at
  // the time spent 416.5s because `check:scripts` (260.5s) ran last and alone.
  // Keep new entries in descending measured cost; the seconds in each comment
  // are that receipt's `check timings:` line, so a re-measure updates them.
  //
  // `harn check` (cross-module type/symbol resolution).
  {
    label: "check:scripts",
    language: true,
    // 260.5s — the single most expensive check in the scope, and the reason
    // `harn-check-scripts` is its own workflow job.
    heavy: true,
    command: `${harnw} check scripts`,
  },
  {
    label: "check:pipeline-tests",
    language: true,
    // 196.9s. `harn check --workspace` does not cover pipeline-tests
    // (#5678 / #5900). Gate the suite corpus the same way as scripts and lora
    // so typed-Harness residue cannot return silently.
    command: `${harnw} check Sources/BurinCore/Resources/pipeline-tests`,
  },
  // 131.2s.
  { label: "check:workspace", language: true, command: `${harnw} check --workspace` },
  // `harn check` misses a removed function's string-dispatch and host callers.
  // 7.1s.
  {
    label: "removed-harn-callers",
    language: true,
    command: `${node} --test scripts/tests/test-check-removed-harn-callers.ts && ${node} scripts/check-removed-harn-callers.ts`,
  },
  // `harn lint` per directory (matches the directory-level invocation CI uses;
  // see burin-labs/harn#93 / #748 for why these stay directory-scoped).
  // 28.8s.
  { label: "lint:scripts", language: true, command: `${harnw} lint scripts` },
  {
    label: "lint:pipelines",
    language: true,
    // 17.7s.
    command: `${harnw} lint Sources/BurinCore/Resources/pipelines`,
  },
  {
    label: "lint:pipeline-tests",
    language: true,
    // 16.0s.
    command: `${harnw} lint Sources/BurinCore/Resources/pipeline-tests`,
  },
  // The Agent Studio pair runner sits outside every directory above. 1s.
  {
    label: "check:studio",
    language: true,
    command: `${harnw} check crates/burin-tui/headless/studio && ${harnw} lint crates/burin-tui/headless/studio && ${harnw} fmt --check crates/burin-tui/headless/studio`,
  },
  // Formatting. 5.6s.
  {
    label: "harn-format",
    language: true,
    command: `${harnw} run scripts/check-harn-format.harn`,
  },
  // 3.3s.
  // `harn check --strict-types` ratchet over subtrees that are already clean.
  // `harn check` exits 0 on type warnings, so this check parses the JSON report
  // and fails on any `source: "type"` finding in the allowlisted subtrees. 1.5s.
  {
    label: "check:strict-types",
    language: true,
    command: "./scripts/harnw run scripts/check-strict-types.harn",
  },
  // 1.5s.
  {
    label: "check:app-scripts",
    language: true,
    // 0.9s.
    command: `${harnw} check Sources/BurinApp/Resources/harn-scripts`,
  },
  {
    label: "check:host-pipelines",
    language: true,
    // 0.6s.
    command: `${harnw} check Sources/BurinCore/Resources/host-pipelines`,
  },
  {
    label: "lint:host-pipelines",
    language: true,
    // 0.4s.
    command: `${harnw} lint Sources/BurinCore/Resources/host-pipelines`,
  },
  {
    label: "lint:app-scripts",
    language: true,
    // 0.4s.
    command: `${harnw} lint Sources/BurinApp/Resources/harn-scripts`,
  },
]

export function parseLintHarnArgs(argv: string[]): LintHarnOptions {
  const filters: string[] = []
  let list = false
  let scope: LintHarnOptions["scope"]
  let staged = false
  let commitHook = false
  let changedSince: string | undefined

  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]
    if (arg === "--staged") {
      staged = true
      continue
    }
    if (arg === "--commit-hook") {
      commitHook = true
      continue
    }
    if (arg === "--changed-since") {
      const value = argv[++index]
      if (value === undefined || value === "" || value.startsWith("-")) {
        throw new Error("--changed-since requires a git revision")
      }
      changedSince = value
      continue
    }
    if (arg === "--scope") {
      const value = argv[++index]
      if (!LINT_HARN_SCOPES.includes(value as LintHarnScope)) {
        throw new Error(`--scope requires one of: ${LINT_HARN_SCOPES.join(", ")}`)
      }
      scope = value as LintHarnScope
      continue
    }
    if (arg === "--") {
      continue
    }
    if (arg === "--filter") {
      const value = argv[index + 1]
      if (value === undefined || value === "") {
        throw new Error("--filter requires a non-empty job-label substring")
      }
      filters.push(value)
      index += 1
      continue
    }
    if (arg.startsWith("--filter=")) {
      const value = arg.slice("--filter=".length)
      if (value === "") {
        throw new Error("--filter requires a non-empty job-label substring")
      }
      filters.push(value)
      continue
    }
    if (arg === "--list") {
      list = true
      continue
    }
    throw new Error(`unknown lint:harn argument: ${arg}`)
  }

  if (staged && (scope !== "projections" || list)) {
    throw new Error("--staged requires --scope projections without --list")
  }
  if (commitHook && scope !== "projections") {
    throw new Error("--commit-hook requires --scope projections")
  }
  if (changedSince !== undefined && (scope !== undefined || staged || commitHook)) {
    throw new Error("--changed-since selects its own checks; drop --scope, --staged and --commit-hook")
  }
  return {
    filters,
    list,
    ...(scope ? { scope } : {}),
    ...(staged ? { staged: true as const } : {}),
    ...(commitHook ? { commitHook: true as const } : {}),
    ...(changedSince !== undefined ? { changedSince } : {}),
  }
}

const HARN_SOURCE_SUFFIXES = [".harn", ".harn.prompt"]

/**
 * The checks a change since a revision can affect, for a verifier that must
 * finish inside an agent's turn. Any change runs the commit hook's projection
 * checks; a Harn source change also runs the language scope, which checks
 * callers across the whole Harn surface. Repository policies stay with CI.
 */
export function selectChangedJobs(allJobs: Job[], changedPaths: string[]): Job[] {
  if (changedPaths.length === 0) return []
  const projections = commitHookJobs(allJobs.filter(job => job.projection === true)).kept
  const harnChanged = changedPaths.some(file => HARN_SOURCE_SUFFIXES.some(suffix => file.endsWith(suffix)))
  return harnChanged ? [...allJobs.filter(job => job.language === true), ...projections] : projections
}

/** Committed, uncommitted and untracked paths changed since the merge base with `revision`. */
/** Committed, staged, unstaged and untracked changes since the merge base; an unknown revision throws. */
export function changedPathsSince(revision: string, cwd = repoRoot): string[] {
  const git = (args: string[]): string => {
    const result = spawnSync("git", args, { cwd, encoding: "utf8" })
    if (result.error || result.status !== 0) {
      throw new Error(`git ${args.join(" ")} failed: ${(result.stderr || result.error?.message || "").trim()}`)
    }
    return result.stdout
  }
  const base = git(["merge-base", revision, "HEAD"]).trim()
  const lines = [
    ...git(["diff", "--name-only", "--no-renames", base]).split("\n"),
    ...git(["ls-files", "--others", "--exclude-standard"]).split("\n"),
  ]
  return [...new Set(lines.map(line => line.trim()).filter(line => line !== ""))]
}

/** Drop rows the commit hook leaves to CI, naming each with its reason. */
export function commitHookJobs(selected: Job[]): { kept: Job[]; skipped: string[] } {
  const skipped = selected.filter(job => job.notInCommitHook !== undefined).map(job =>
    `Skipped ${job.label} (${job.notInCommitHook}); CI's generated-projections job runs it.`)
  return { kept: selected.filter(job => job.notInCommitHook === undefined), skipped }
}

export function selectLintHarnScope(allJobs: Job[], scope: LintHarnOptions["scope"]): Job[] {
  if (!scope || scope === "all") return [...allJobs]

  const language = allJobs.filter((job) => job.language === true)
  const policies = allJobs.filter((job) => job.language !== true && job.projection !== true)
  const selected = scope === "policies"
    ? policies
    : scope === "policies-bootstrap" || scope === "policies-installed"
      ? policies.filter(job => (job.nodeDependencies === true) === (scope === "policies-installed"))
    : scope === "projections"
      ? allJobs.filter((job) => job.projection === true)
    : scope === "harn-source"
      ? allJobs.flatMap((job) => job.harnSource === undefined ? [] : [{ ...job, command: job.harnSource }])
    : scope === "language"
      ? language
      : language.filter((job) => (job.heavy === true) === (scope === "language-heavy"))

  // The two halves partition `language` by construction (`heavy` is a boolean
  // predicate over the same list). What is NOT structural, and is therefore
  // asserted where it can actually break, is that CI still runs both halves:
  // `harn_lint_and_check_scripts_split_the_language_scope` in
  // `scripts/lib/ci-suite-execution-contract.harn` reads ci.yml and fails if a
  // job loses its scope or disappears.

  if (selected.length === 0) throw new Error(`empty ${scope} job registry`)
  return selected
}

export function filterLintHarnJobs(allJobs: Job[], filters: string[]): Job[] {
  if (filters.length === 0) {
    return [...allJobs]
  }

  const normalizedFilters = filters.map((filter) => filter.toLowerCase())
  const selected = allJobs.filter((job) =>
    normalizedFilters.some((filter) => job.label.toLowerCase().includes(filter)),
  )
  if (selected.length === 0) {
    const available = allJobs.map((job) => `  - ${job.label}`).join("\n")
    throw new Error(`no lint:harn jobs matched filter(s): ${filters.join(", ")}\n${available}`)
  }
  return selected
}

function resolveConcurrency(): number {
  const override = process.env.BURIN_LINT_HARN_CONCURRENCY
  if (override !== undefined && override !== "") {
    const value = Number(override)
    if (!Number.isInteger(value) || value <= 0) {
      process.stderr.write(
        `BURIN_LINT_HARN_CONCURRENCY must be a positive integer, got: ${override}\n`,
      )
      process.exit(2)
    }
    return value
  }
  // Default: keep the box busy without oversubscribing it with heavy Harn
  // processes. `lint:harn` is also itself one check inside `pnpm run lint`, so a
  // moderate cap avoids compounding that outer fan-out.
  return Math.max(1, Math.min(6, readCpuCapacity().cpus))
}

export function buildParallelCheckArgs(
  selectedJobs: Job[], concurrency: number, summaryJson?: string,
): string[] {
  const args = [
    "--experimental-strip-types",
    "--no-warnings",
    checksScript,
    "--max-concurrency",
    String(concurrency),
  ]
  for (const job of selectedJobs) {
    args.push("--job", job.label, job.command)
    if (job.ratchetSource) args.push("--ratchet-source", job.ratchetSource)
  }
  if (summaryJson) args.push("--summary-json", summaryJson)
  return args
}

function main(): void {
  let options: LintHarnOptions
  let selectedJobs: Job[]
  try {
    options = parseLintHarnArgs(process.argv.slice(2))
    const candidates = options.changedSince === undefined
      ? selectLintHarnScope(jobs, options.scope)
      : selectChangedJobs(jobs, changedPathsSince(options.changedSince))
    selectedJobs = candidates.length === 0 ? [] : filterLintHarnJobs(candidates, options.filters)
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    process.stderr.write(`${message}\n`)
    process.stderr.write(
      `usage: pnpm run lint:harn -- [--scope ${LINT_HARN_SCOPES.join("|")}]` +
        " [--filter <label-substring>] [--list] [--staged] [--commit-hook] [--changed-since <rev>]\n",
    )
    process.exit(2)
  }

  if (options.list) {
    for (const job of selectedJobs) {
      process.stdout.write(`${job.label}\n`)
    }
    return
  }

  if (options.staged) {
    try {
      const childArgs = process.argv.slice(2).filter(arg => arg !== "--staged" && arg !== "--commit-hook")
      process.exit(runIndexProjections(repoRoot, [...childArgs, "--commit-hook"]))
    } catch (error) {
      process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`)
      process.exit(1)
    }
  }

  if (options.commitHook) {
    const { kept, skipped } = commitHookJobs(selectedJobs)
    for (const line of skipped) process.stdout.write(`${line}\n`)
    selectedJobs = kept
  }

  // A verifier that checked nothing must not read as a pass.
  if (selectedJobs.length === 0) {
    process.stderr.write(`Nothing changed since ${options.changedSince}; no checks ran.\n`)
    process.exit(1)
  }
  process.stdout.write(`Selected ${selectedJobs.length} checks: ${selectedJobs.map(job => job.label).join(", ")}\n`)
  hydrateRatchetBase(selectedJobs)
  const concurrency = resolveConcurrency()
  const args = buildParallelCheckArgs(selectedJobs, concurrency, process.env.BURIN_VERIFY_REPORT)
  const result = spawnSync(process.execPath, args, {
    cwd: repoRoot,
    stdio: "inherit",
  })

  if (result.error) {
    process.stderr.write(`${result.error.message}\n`)
    process.exit(1)
  }
  process.exit(result.status ?? 1)
}

const invokedPath = process.argv[1]
if (
  invokedPath !== undefined &&
  import.meta.url === pathToFileURL(path.resolve(invokedPath)).href
) {
  main()
}
