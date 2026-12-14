#!/usr/bin/env node
/**
 * Judge a first-run gauntlet report.
 *
 * The point of this file is that a green gate must mean work happened. The
 * gauntlet exits 0 when nothing failed, and "nothing failed" is also true of a
 * run that skipped every stage or never reached one. So the checks below are
 * on the report's own accounting: which stages ran, which passed, and whether
 * each skip has a reason this environment is allowed to produce.
 */

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { basename, dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { gauntletMeasuredBinary, gauntletReceipt, type CandidateLegReceipt } from "./lib/pretag-candidate-leg.ts";

/**
 * Every stage the gauntlet is expected to report, in order.
 *
 * This is the roster, and it is checked in both directions. A missing id means
 * a stage silently stopped being reported; an unrecognized id means the
 * gauntlet grew a stage this gate has never been taught to judge, and a gate
 * that shrugs at a stage it does not know is not a gate.
 */
const KNOWN_STAGES = [
  "harn_binary",
  "runtime_projection",
  "credential_grant",
  "session_new",
  "first_turn",
  "typed_failure_surfacing",
  "live_provider_turn",
] as const;

/** Stages that must pass on every CI run. */
const REQUIRED_PASS = [
  "harn_binary",
  "runtime_projection",
  "session_new",
  "first_turn",
  "typed_failure_surfacing",
] as const;

/**
 * `credential_grant` is the one stage allowed to skip, and only for these two
 * reasons.
 *
 * CI has no usable login keychain, so it sets `BURIN_SKIP_KEYCHAIN=1`, which is
 * the cross-surface hermetic-run contract and makes credential projection grant
 * nothing by design. That leaves the credential path genuinely uncovered in CI
 * — a gap this gate declares rather than papers over. A developer running the
 * gauntlet on a real machine does exercise it, and on a machine with a working
 * keychain the stage currently FAILS on bc#6651 (Harn account names emitted
 * with a JSON slash escape, so post-write verification reads a key that does
 * not exist and every provider credential is dropped from the session).
 *
 * When bc#6651 lands, `no_credential_discoverable` remains legitimate — a
 * machine with no provider keys has nothing to project — but
 * `keychain_disabled_by_contract` should stay confined to CI. If this stage
 * ever skips for that reason on a developer machine, the run proved nothing
 * about credentials.
 */
const SKIPPABLE = new Map<string, ReadonlySet<string>>([
  [
    "credential_grant",
    new Set(["keychain_disabled_by_contract", "no_credential_discoverable"]),
  ],
  // The live turn spends money and must never run in CI. It also lists
  // credential_grant as a real prerequisite, so when that stage skips, this one
  // skips behind it — both spellings are expected here and neither is a pass.
  [
    "live_provider_turn",
    new Set(["not_requested", "preceding_stage_failed", "preceding_stage_skipped"]),
  ],
]);

interface StageResult {
  id: string;
  status: "passed" | "failed" | "skipped";
  cause?: string | null;
  skipReason?: string | null;
  detail: string;
  durationSeconds: number;
  facts?: Record<string, string>;
}

interface Report {
  gauntlet: string;
  schemaVersion: number;
  mode: string;
  stages: StageResult[];
  stagesExecuted: number;
  stagesPassed: number;
  stagesFailed: number;
  stagesSkipped: number;
  firstFailure?: string | null;
  firstFailureCause?: string | null;
  exitCode: number;
}

interface ProducerOptions {
  receipt: string;
  invocation: string;
  binary: string;
  repository: string;
  bundle: string;
  reportExit: number;
}

type GauntletMode = "offline" | "live";

function parseArgs(argv: string[]): { report: string; gauntletExit: number; expectedMode: GauntletMode; producer?: ProducerOptions } {
  let report = "";
  let gauntletExit = Number.NaN;
  let expectedMode: GauntletMode = "offline";
  const producerFields = new Map<string, string>();
  const producerFlags = ["--producer-receipt", "--invocation", "--gauntlet-bin", "--repo-root", "--bundle-dir", "--report-exit"];
  for (let index = 0; index < argv.length; index += 2) {
    const key = argv[index];
    const value = argv[index + 1];
    if (value === undefined) throw new Error(`${key} needs a value`);
    if (key === "--report") report = value;
    else if (key === "--gauntlet-exit") gauntletExit = Number(value);
    else if (key === "--expected-mode") {
      if (value !== "offline" && value !== "live") throw new Error("--expected-mode must be offline or live");
      expectedMode = value;
    }
    else if (producerFlags.includes(key)) producerFields.set(key, value);
    else throw new Error(`unknown option ${key}`);
  }
  if (!report) throw new Error("--report is required");
  if (!Number.isInteger(gauntletExit)) {
    throw new Error("--gauntlet-exit must be an integer");
  }
  if (producerFields.size === 0) return { report, gauntletExit, expectedMode };
  if (producerFlags.some((key) => !producerFields.get(key))) {
    throw new Error("producer receipt requires invocation, gauntlet binary, repository and bundle identity");
  }
  return { report, gauntletExit, expectedMode, producer: {
    receipt: producerFields.get("--producer-receipt")!,
    invocation: producerFields.get("--invocation")!,
    binary: producerFields.get("--gauntlet-bin")!,
    repository: producerFields.get("--repo-root")!,
    bundle: producerFields.get("--bundle-dir")!,
    reportExit: Number(producerFields.get("--report-exit")),
  } };
}

function digest(file: string): string {
  return createHash("sha256").update(readFileSync(file)).digest("hex");
}

function recordProducer(options: ProducerOptions, reportPath: string, report: Report, problems: string[], gauntletExit: number, expectedMode: GauntletMode): void {
  const git = (...args: string[]): string => execFileSync("git", ["-C", options.repository, ...args], { encoding: "utf8" }).trim();
  if (basename(dirname(resolve(reportPath))) !== options.invocation ||
      dirname(resolve(reportPath)) !== dirname(resolve(options.receipt))) {
    problems.push("report and producer receipt must belong to the current invocation directory");
  }
  if (options.reportExit !== 0) problems.push("the gauntlet report capture did not complete successfully");
  let runtime: Record<string, string> | null = null;
  try {
    const measuredPath = gauntletMeasuredBinary(readFileSync(reportPath, "utf8"));
    const measuredSha256 = digest(measuredPath);
    const bundledSha256 = digest(join(options.bundle, "harn"));
    if (measuredSha256 !== bundledSha256) problems.push("the gauntlet executed a different Harn binary from the current bundle");
    const pin = readFileSync(join(options.repository, ".harn-version"), "utf8").trim();
    const revisionFile = join(options.bundle, ".harn-source-revision");
    const revision = existsSync(revisionFile) ? readFileSync(revisionFile, "utf8").trim() : "";
    const requestedRevisionFile = join(options.repository, ".harn-revision");
    const requestedRevision = existsSync(requestedRevisionFile) ? readFileSync(requestedRevisionFile, "utf8").trim() : "";
    if (revision !== requestedRevision) problems.push("the Harn bundle source revision does not match this checkout's requested revision");
    const version = report.stages.find((stage) => stage.id === "harn_binary")?.facts?.harn_version ?? "";
    if (!revision && version !== `harn ${pin.replace(/^v/, "")}`) {
      problems.push(`the gauntlet reported ${version || "no Harn version"}, expected ${pin}`);
    }
    runtime = { measuredPath, measuredSha256, bundledSha256, pin, revision, version };
  } catch (error) {
    problems.push(`runtime identity is unmeasured: ${(error as Error).message}`);
  }
  let source: { head: string | null; tree: string | null; clean: boolean };
  if (existsSync(join(options.repository, ".git"))) {
    source = { head: git("rev-parse", "HEAD"), tree: git("rev-parse", "HEAD^{tree}"), clean: git("status", "--porcelain") === "" };
  } else {
    const head = process.env.BURIN_REMOTE_BUILD_SOURCE_HEAD ?? "";
    const tree = process.env.BURIN_REMOTE_BUILD_SOURCE_TREE ?? "";
    if (!/^[0-9a-f]{40}$/.test(head) || !/^[0-9a-f]{40}$/.test(tree)) {
      problems.push("source identity is unmeasured: Git metadata and remote build revision are unavailable");
    }
    // A copied checkout can contain changes beyond its originating commit.
    source = { head: head || null, tree: tree || null, clean: false };
  }
  writeFileSync(options.receipt, `${JSON.stringify({
    schemaVersion: 1,
    invocation: options.invocation,
    source,
    reportSha256: digest(reportPath),
    processExitCode: gauntletExit,
    reportExitCode: options.reportExit,
    reportPath: resolve(reportPath),
    gauntletPath: resolve(options.binary),
    gauntletSha256: digest(options.binary),
    runtime,
    gate: { mode: expectedMode, passed: problems.length === 0, executed: report.stagesExecuted, failing: problems },
    eligibleForSourceReuse: expectedMode === "offline" && source.clean && problems.length === 0,
    producer: { runId: process.env.GITHUB_RUN_ID ?? null, attempt: process.env.GITHUB_RUN_ATTEMPT ?? null, job: process.env.GITHUB_JOB ?? null },
  }, null, 2)}\n`);
}

export function judgeFirstRunGauntlet(reportText: string, gauntletExit: number, expectedMode: GauntletMode = "offline"): {
  report: Report;
  problems: string[];
  measurementProblems: string[];
  reachedFailure: boolean;
} {
  // The report is one JSON line on stdout. Take the last non-empty line so a
  // stray warning ahead of it cannot break parsing.
  const lines = reportText
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.length > 0);
  const lastLine = lines.at(-1);
  if (!lastLine) {
    throw new Error("gauntlet contained no report line");
  }

  let report: Report;
  try {
    report = JSON.parse(lastLine) as Report;
  } catch (error) {
    throw new Error(`gauntlet is not valid JSON: ${(error as Error).message}`);
  }

  // Check the shape before reading through it. A report missing `stages`
  // would otherwise throw a TypeError, and a gate that crashes reports a
  // broken gate rather than the broken run it was asked about.
  if (!Array.isArray(report?.stages)) {
    throw new Error('gauntlet has no "stages" array; this is not a gauntlet report');
  }
  const malformed = report.stages.filter(
    (stage) => typeof stage?.id !== "string" || !["passed", "failed", "skipped"].includes(stage?.status) ||
      typeof stage.detail !== "string" || !Number.isFinite(stage.durationSeconds) || stage.durationSeconds < 0,
  );
  if (malformed.length > 0) {
    throw new Error(`${malformed.length} stage entr(ies) have no valid id, status, detail or finite nonnegative duration`);
  }

  const problems: string[] = [];

  if (report.gauntlet !== "first-run") {
    problems.push(`expected a first-run report, got "${report.gauntlet}"`);
  }
  if (report.schemaVersion !== 1) {
    problems.push(
      `report schema version ${report.schemaVersion} is not the version this gate understands (1)`,
    );
  }
  if (report.mode !== expectedMode) {
    problems.push(`expected ${expectedMode} gauntlet mode, got "${report.mode}"`);
  }
  const requiredPass = expectedMode === "live" ? KNOWN_STAGES : REQUIRED_PASS;

  const byId = new Map(report.stages.map((stage) => [stage.id, stage]));

  // The roster, checked both ways.
  const known = new Set<string>(KNOWN_STAGES);
  for (const id of KNOWN_STAGES) {
    if (!byId.has(id)) {
      problems.push(`stage ${id} is missing from the report; the gauntlet stopped reporting it`);
    }
  }
  for (const stage of report.stages) {
    if (!known.has(stage.id)) {
      problems.push(
        `stage ${stage.id} is not on this gate's roster (status ${stage.status}); ` +
          `teach the gate how to judge it before shipping it`,
      );
    }
  }
  if (byId.size !== report.stages.length) {
    problems.push(`the report lists ${report.stages.length} stages but only ${byId.size} distinct ids`);
  }
  const measurementProblems = [...problems];

  // Every stage this gate claims to cover must be present AND have run. A
  // stage that vanished from the report is a silently narrowed gate.
  for (const id of requiredPass) {
    const stage = byId.get(id);
    if (!stage) {
      problems.push(`stage ${id} is missing from the report entirely`);
      continue;
    }
    if (stage.status !== "passed") {
      const reason = stage.cause ?? stage.skipReason ?? "no reason given";
      problems.push(`stage ${id} must pass in ${expectedMode} mode but was ${stage.status} [${reason}]: ${stage.detail}`);
    }
  }

  for (const stage of report.stages) {
    if (stage.status !== "skipped") continue;
    const allowed = SKIPPABLE.get(stage.id);
    if (!allowed) {
      problems.push(`stage ${stage.id} is not allowed to skip in CI (${stage.detail})`);
      const precedingFailure = report.stages.slice(0, report.stages.indexOf(stage)).some(
        (prior) => requiredPass.some((id) => id === prior.id) && prior.status === "failed",
      );
      if (stage.skipReason !== "preceding_stage_failed" || !precedingFailure) {
        measurementProblems.push(`stage ${stage.id} skipped without a reached required predecessor failure`);
      }
      continue;
    }
    const reason = stage.skipReason ?? "";
    if (!allowed.has(reason)) {
      problems.push(
        `stage ${stage.id} skipped for "${reason}", which is not one of: ${[...allowed].join(", ")}`,
      );
      measurementProblems.push(`stage ${stage.id} has an unqualified skip reason`);
    }
  }

  if (report.stagesFailed !== 0) {
    problems.push(
      `${report.stagesFailed} stage(s) failed; first was ${report.firstFailure} [${report.firstFailureCause}]`,
    );
  }

  // Guard the accounting itself: a report whose counters disagree with its own
  // stage list cannot be trusted to have told us anything.
  const countedExecuted = report.stages.filter((stage) => stage.status !== "skipped").length;
  if (countedExecuted !== report.stagesExecuted) {
    problems.push(
      `stagesExecuted says ${report.stagesExecuted} but ${countedExecuted} stages have a non-skipped status`,
    );
    measurementProblems.push("executed accounting differs from the stage census");
  }
  const countedPassed = report.stages.filter((stage) => stage.status === "passed").length;
  if (countedPassed !== report.stagesPassed) {
    problems.push(
      `stagesPassed says ${report.stagesPassed} but ${countedPassed} stages have status "passed"`,
    );
    measurementProblems.push("passed accounting differs from the stage census");
  }
  const countedFailed = report.stages.filter((stage) => stage.status === "failed").length;
  if (countedFailed !== report.stagesFailed) {
    problems.push(
      `stagesFailed says ${report.stagesFailed} but ${countedFailed} stages have status "failed"`,
    );
    measurementProblems.push("failed accounting differs from the stage census");
  }
  const countedSkipped = report.stages.filter((stage) => stage.status === "skipped").length;
  if (countedSkipped !== report.stagesSkipped) {
    problems.push(
      `stagesSkipped says ${report.stagesSkipped} but ${countedSkipped} stages have status "skipped"`,
    );
    measurementProblems.push("skipped accounting differs from the stage census");
  }
  if (countedPassed < requiredPass.length) {
    problems.push(
      `only ${countedPassed} stage(s) passed; this gate covers ${requiredPass.length}`,
    );
  }
  if (report.stagesExecuted < requiredPass.length) {
    problems.push(
      `only ${report.stagesExecuted} stage(s) executed; at least ${requiredPass.length} must run for this gate to mean anything`,
    );
  }
  // Money is not spent in CI, and "offline" above is a label the binary writes.
  // This checks the stage that would actually do the spending.
  const live = byId.get("live_provider_turn");
  if (expectedMode === "offline" && live && live.status !== "skipped") {
    problems.push(
      `live_provider_turn ran in CI (status ${live.status}); the live smoke must never execute here`,
    );
    measurementProblems.push("the live provider stage ran in an offline judgment");
  }
  if (report.exitCode !== gauntletExit) {
    problems.push(
      `the report claims exit code ${report.exitCode} but the process exited ${gauntletExit}`,
    );
    measurementProblems.push("report exit does not match the actual process exit");
  }
  if (!Number.isInteger(gauntletExit) || gauntletExit < 0 || gauntletExit > 255) {
    measurementProblems.push("process exit is unmeasured");
  }
  if (gauntletExit !== 0) problems.push(`the gauntlet process exited ${gauntletExit}`);
  const reachedFailure = measurementProblems.length === 0 && gauntletExit > 0 &&
    countedFailed > 0;
  return { report, problems, measurementProblems, reachedFailure };
}

/** Project only the current invocation's source-qualified reached judgment. */
export function candidateGauntletReceipt(reportPath: string, producerPath: string, bundleDir: string): CandidateLegReceipt {
  const producer = JSON.parse(readFileSync(producerPath, "utf8"));
  if (producer?.schemaVersion !== 1 || !producer.invocation ||
      producer.reportExitCode !== 0 ||
      producer.reportPath !== resolve(reportPath) ||
      dirname(resolve(producerPath)) !== dirname(resolve(reportPath)) ||
      basename(dirname(resolve(reportPath))) !== producer.invocation ||
      producer.reportSha256 !== digest(reportPath)) {
    throw new Error("gauntlet producer does not bind the current invocation report");
  }
  const repository = resolve(bundleDir, "../../../..");
  const git = (...args: string[]): string => execFileSync("git", ["-C", repository, ...args], { encoding: "utf8" }).trim();
  if (producer.source?.head !== git("rev-parse", "HEAD") ||
      producer.source?.tree !== git("rev-parse", "HEAD^{tree}") ||
      producer.producer?.runId !== (process.env.GITHUB_RUN_ID ?? null) ||
      producer.producer?.attempt !== (process.env.GITHUB_RUN_ATTEMPT ?? null) ||
      producer.producer?.job !== (process.env.GITHUB_JOB ?? null) ||
      typeof producer.gauntletPath !== "string" || producer.gauntletSha256 !== digest(producer.gauntletPath)) {
    throw new Error("gauntlet producer source, attempt or binary identity differs from the current owner");
  }
  const reportText = readFileSync(reportPath, "utf8");
  const judgment = judgeFirstRunGauntlet(reportText, producer.processExitCode);
  if (judgment.problems.length !== 0 && !judgment.reachedFailure) {
    throw new Error("gauntlet judgment is incomplete or unmeasured");
  }
  const measuredPath = gauntletMeasuredBinary(reportText);
  const revision = readFileSync(join(bundleDir, ".harn-source-revision"), "utf8").trim();
  const requestedRevision = readFileSync(join(repository, ".harn-revision"), "utf8").trim();
  const measuredDigest = digest(measuredPath);
  const bundledDigest = digest(join(bundleDir, "harn"));
  if (!/^[0-9a-f]{40}$/.test(revision) || revision !== requestedRevision ||
      producer.runtime?.revision !== revision || producer.runtime?.measuredPath !== measuredPath ||
      producer.runtime?.measuredSha256 !== measuredDigest || producer.runtime?.bundledSha256 !== bundledDigest) {
    throw new Error("gauntlet producer runtime identity differs from the current source bundle");
  }
  return { ...gauntletReceipt({ reportText, bundledRevision: revision, bundledDigest, measuredDigest }),
    testsRun: judgment.report.stagesExecuted,
    observation: { outcome: judgment.reachedFailure ? "failed" : "passed",
      producerExitCode: producer.processExitCode, logExitCode: 0 } };
}

function main(): void {
  const { report: reportPath, gauntletExit, expectedMode, producer } = parseArgs(process.argv.slice(2));
  if (expectedMode === "live" && [process.env.CI, process.env.GITHUB_ACTIONS].some((value) => value === "true" || value === "1")) {
    fail(["live gauntlet judgment is forbidden in CI"]);
  }
  const { report, problems } = judgeFirstRunGauntlet(readFileSync(reportPath, "utf8"), gauntletExit, expectedMode);
  if (producer) recordProducer(producer, reportPath, report, problems, gauntletExit, expectedMode);
  if (problems.length > 0) {
    fail(problems);
  }

  const skipped = report.stages.filter((stage) => stage.status === "skipped");
  console.log(
    `first-run gauntlet OK: ${report.stagesPassed} passed, ${report.stagesExecuted} executed` +
      (skipped.length > 0
        ? `, ${skipped.length} skipped (${skipped.map((stage) => `${stage.id}:${stage.skipReason}`).join(", ")})`
        : ""),
  );
  for (const stage of report.stages) {
    console.log(`  ${stage.status.padEnd(7)} ${stage.id} (${stage.durationSeconds.toFixed(1)}s)`);
  }
}

function fail(problems: string[]): never {
  console.error("first-run gauntlet gate FAILED:");
  for (const problem of problems) {
    console.error(`  - ${problem}`);
  }
  process.exit(1);
}

if (process.argv[1] !== undefined && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
