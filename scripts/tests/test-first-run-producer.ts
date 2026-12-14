import assert from "node:assert/strict";
import { copyFileSync, chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { load } from "js-yaml";
import { data, Evaluator, Lexer, Parser } from "@actions/expressions";

type UploadStep = { if?: string; with?: { path: string } };

const root = mkdtempSync(join(tmpdir(), "burin-first-run-producer-"));
let assertions = 0;
// The Harn PR and base rehearsals must build the gauntlet against the same
// source as their selected CLI, while every other leg keeps its existing path.
const rehearsal = load(readFileSync(".github/workflows/harn-repin-rehearsal.yml", "utf8")) as {
  jobs: Record<string, { env: Record<string, string>; steps: Array<{ id?: string; name?: string; uses?: string; if?: string; run?: string; env?: Record<string, string>; with?: { path: string; "include-hidden-files"?: boolean } }> }>;
};
const prSteps = rehearsal.jobs["harn-pr-check"].steps;
const namedStep = (name: string) => {
  const step = prSteps.find((candidate) => candidate.name === name);
  assert.ok(step, `missing Harn PR step: ${name}`);
  return step;
};
const expressionValue = (expression: string, context: object) => {
  const source = expression.replace(/^\$\{\{\s*|\s*\}\}$/g, "");
  const ast = new Parser(new Lexer(source).lex().tokens, ["matrix", "inputs"], []).parse();
  return JSON.parse(JSON.stringify(new Evaluator(ast, JSON.parse(JSON.stringify(context), data.reviver), new Map()).evaluate(), data.replacer));
};
const repin = namedStep("Repin the gauntlet host to the selected Harn revision");
const pin = namedStep("Pin the tree to the Harn pull request");
const install = namedStep("Install the Harn pull request's CLI");
const build = namedStep("Build the gauntlet with the pull request's runtime bundled");
const gauntlet = namedStep("Run the first-run gauntlet");
const identity = namedStep("Verify the gauntlet's selected Harn revision");
const rust = prSteps.find((step) => step.uses === "./.github/actions/setup-rustup");
assert.ok(rust?.if && repin.if && pin.if && install.if);
for (const leg of ["first-run-gauntlet", "precise-rename", "pipeline-tests"]) {
  const context = { matrix: { leg }, inputs: {} };
  assert.equal(expressionValue(repin.if, context), leg === "first-run-gauntlet");
  assert.equal(expressionValue(pin.if, context), leg !== "first-run-gauntlet");
  assert.equal(expressionValue(install.if, context), leg !== "first-run-gauntlet");
  assert.equal(expressionValue(rust.if, context), leg !== "pipeline-tests");
}
const head = "a".repeat(40), base = "b".repeat(40);
const selectedRevision = rehearsal.jobs["harn-pr-check"].env.BURIN_HARN_SELECTED_REVISION;
assert.equal(repin.env!.REVISION, "${{ env.BURIN_HARN_SELECTED_REVISION }}");
assert.equal(pin.env!.REVISION, repin.env!.REVISION);
for (const [artifact, expected] of [["harn-cli.tar.zst", head], ["harn-base-cli.tar.zst", base]]) {
  assert.equal(expressionValue(selectedRevision, { inputs: { harn_cli_artifact: artifact, harn_base: base, source_revision: head } }), expected);
}
assert.match(repin.run!, /scripts\/repin-harn\.ts\s*\\\s*\n\s*"\$TARGET" --source-revision "\$REVISION" --skip-verify --runtime-only$/m);
assert.ok(prSteps.indexOf(repin) < prSteps.indexOf(build) && prSteps.indexOf(build) < prSteps.indexOf(gauntlet));
assert.ok(prSteps.indexOf(gauntlet) < prSteps.indexOf(identity));
assert.equal(gauntlet.id, "harn-pr-gauntlet");
assert.equal(identity.env!.REVISION, repin.env!.REVISION);
assert.equal(identity.env!.REPORT, "${{ steps.harn-pr-gauntlet.outputs.report }}");
assert.equal(identity.env!.PRODUCER, "${{ steps.harn-pr-gauntlet.outputs.receipt }}");
assert.match(identity.run!, /check-harn-crate-pin\.ts --eval-source-pin/);
assert.match(identity.run!, /write-candidate-gauntlet-receipt\.ts/);
assert.match(identity.run!, /\.revision == \$revision and \.testsRun >= 5 and \.observation\.outcome == "passed"/);
assert.ok(!gauntlet.env?.FIRST_RUN_GAUNTLET_IDE_RUNTIME_SKIP, "the repinned IDE runtime must be exercised");
assertions += 26;
const currentCommand = join("harn-command-artifacts-current", "command", "combined.txt");
const secondCommand = join("harn-command-artifacts-second", "command", "combined.txt");
const retainedJournal = join("session-journals", "burin-first-run-gauntlet-current", ".harn", "session-store.sqlite");
const retainedEventLog = join("agent-events", "burin-first-run-gauntlet-current", ".harn", "events", "event_log-current.jsonl");
try {
  for (const directory of ["scripts/lib", "scripts/ci", "bin", "Sources/BurinCore/Resources/bin", ".build/debug"]) mkdirSync(join(root, directory), { recursive: true });
  for (const file of ["scripts/run-first-run-gauntlet.sh", "scripts/check-first-run-gauntlet.ts", "scripts/write-candidate-gauntlet-receipt.ts", "scripts/check-pretag-candidate-leg.ts", "scripts/lib/consumer-product-decision.ts", "scripts/lib/pretag-candidate-leg.ts", "scripts/native-build-artifact.ts", "scripts/build-tree-seed.sh", "scripts/ci/require-disk-headroom.sh"]) copyFileSync(file, join(root, file));
  const candidateRevision = "9".repeat(40);
  writeFileSync(join(root, ".gitignore"), ".build/\n");
  writeFileSync(join(root, ".harn-version"), "v0.10.157\n");
  writeFileSync(join(root, "bin/harn"), "fixture-runtime-157\n");
  copyFileSync(join(root, "bin/harn"), join(root, "Sources/BurinCore/Resources/bin/harn"));
  copyFileSync(join(root, "bin/harn"), join(root, ".build/debug/harn"));
  writeFileSync(join(root, "scripts/ci-resource-limits.sh"), `ci_resource_limits_swiftpm() {
    [ "\${FIXTURE_BUILD_FAIL:-0}" = 0 ] || return 17
    case "$*" in *--show-bin-path*) printf '%s/.build/debug\\n' "$PWD" ;; esac
  }\n`);
  writeFileSync(join(root, "bin/burin-gauntlet"), `#!/bin/sh
    printf 'started\\n' >> "$PWD/.build/gauntlet-starts"
    printf '%s' "$TMPDIR" > "$PWD/.build/last-command-temp"
    mkdir -p "$TMPDIR/burin-first-run-gauntlet-current/.harn/events"
    printf '{"event":{"kind":"loop_control_decision","reason":"thrash_hard_stop"}}\\n' > "$TMPDIR/burin-first-run-gauntlet-current/.harn/events/event_log-current.jsonl"
    mkdir -p "$TMPDIR/harn-command-artifacts-current/command"
    printf 'current command diagnostics\\n' > "$TMPDIR/harn-command-artifacts-current/command/combined.txt"
    touch -t 200001010000 "$TMPDIR/harn-command-artifacts-current/command/combined.txt"
    mkdir -p "$TMPDIR/harn-command-artifacts-second/command"
    printf 'second command diagnostics\\n' > "$TMPDIR/harn-command-artifacts-second/command/combined.txt"
    case " $* " in
      *" --keep-scratch "*)
        mkdir -p "$TMPDIR/burin-first-run-gauntlet-current/.harn"
        printf 'durable session journal\\n' > "$TMPDIR/burin-first-run-gauntlet-current/.harn/session-store.sqlite"
        printf 'pending wal\\n' > "$TMPDIR/burin-first-run-gauntlet-current/.harn/session-store.sqlite-wal"
        ;;
    esac
    [ "\${FIXTURE_EMPTY_REPORT:-0}" = 0 ] || exit 0
    cat "$PWD/report-fixture.json"
    exit "\${FIXTURE_GAUNTLET_EXIT:-0}"
  `);
  chmodSync(join(root, "bin/burin-gauntlet"), 0o755);
  copyFileSync(join(root, "bin/burin-gauntlet"), join(root, ".build/debug/burin-gauntlet"));
  chmodSync(join(root, ".build/debug/burin-gauntlet"), 0o755);
  // The producer builds the IDE runtime when no caller staged one; the fixture
  // stands in for that build with an existing executable.
  mkdirSync(join(root, "target/debug"), { recursive: true });
  writeFileSync(join(root, "target/debug/burin"), "#!/bin/sh\nexit 0\n");
  chmodSync(join(root, "target/debug/burin"), 0o755);
  writeFileSync(join(root, "scripts/tui-cargo.sh"), `#!/bin/sh
case "$1" in
  build) exit 0 ;;
  target-dir) printf '%s\\n' "$(pwd)/target" ;;
  *) exit 2 ;;
esac
`);
  chmodSync(join(root, "scripts/tui-cargo.sh"), 0o755);
  const stages = ["harn_binary", "runtime_projection", "credential_grant", "session_new", "first_turn", "typed_failure_surfacing", "live_provider_turn"].map((id) => ({
    id, status: ["credential_grant", "live_provider_turn"].includes(id) ? "skipped" : "passed",
    skipReason: id === "credential_grant" ? "keychain_disabled_by_contract" : id === "live_provider_turn" ? "preceding_stage_skipped" : null,
    detail: "fixture", durationSeconds: 0.01,
    facts: id === "harn_binary" ? { harn_binary_path: join(root, ".build/debug/harn"), harn_version: "harn 0.10.157" } : {},
  }));
  const report = { gauntlet: "first-run", schemaVersion: 1, mode: "offline", stages, stagesExecuted: 5, stagesPassed: 5, stagesFailed: 0, stagesSkipped: 2, exitCode: 0 };
  const reportFixture = join(root, "report-fixture.json");
  writeFileSync(reportFixture, JSON.stringify(report));
  for (const args of [["init", "-q"], ["add", "."], ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "Producer fixture"]]) {
    const git = spawnSync("git", args, { cwd: root, encoding: "utf8" });
    assert.equal(git.status, 0, git.stderr);
  }
  const workflow = load(readFileSync(".github/workflows/ci.yml", "utf8")) as { jobs: Record<string, { steps: { name: string; if?: string; with?: { path: string; "include-hidden-files"?: boolean } }[] }> };
  const upload = Object.values(workflow.jobs).flatMap((job) => job.steps ?? []).find((step) => step.name === "Upload first-run gauntlet report");
  assert(upload?.if && upload.with?.path.includes("steps.first-run-gauntlet.outputs.report"), "actual upload must consume the producing step output");
  assert.equal(upload.with?.["include-hidden-files"], true, "explicit invocation paths must survive the artifact action's hidden-file exclusion");
  const nativeUpload = Object.values(workflow.jobs).flatMap((job) => job.steps ?? []).find((step) => step.name === "Upload native acceptance snapshot receipt");
  assert.equal(nativeUpload?.with?.["include-hidden-files"], true);
  assertions += 2;
  function uploads(output: Record<string, string>, step: UploadStep = upload!, producerId = "first-run-gauntlet", leg = "first-run-gauntlet"): boolean {
    let alwaysCalls = 0;
    const always = { name: "always", minArgs: 0, maxArgs: 0, call: () => { alwaysCalls++; return new data.BooleanData(true); } };
    const expression = step.if!.replace(/^\$\{\{\s*|\s*\}\}$/g, "");
    const ast = new Parser(new Lexer(expression).lex().tokens, ["steps", "matrix"], [always]).parse();
    const result = new Evaluator(ast, JSON.parse(JSON.stringify({ steps: { [producerId]: { outputs: output } }, matrix: { leg } }), data.reviver), new Map([["always", always]])).evaluate();
    assert.ok(alwaysCalls > 0, "diagnostic upload must explicitly run after producer failure");
    return JSON.parse(JSON.stringify(result, data.replacer)) === true;
  }
  function uploadPaths(output: Record<string, string>, step: UploadStep = upload!, producerId = "first-run-gauntlet"): string[] {
    return step.with!.path.trim().split("\n").map((template) => {
      const ast = new Parser(new Lexer(template.replace(/^\$\{\{\s*|\s*\}\}$/g, "")).lex().tokens, ["steps"], []).parse();
      return new Evaluator(ast,
        JSON.parse(JSON.stringify({ steps: { [producerId]: { outputs: output } } }), data.reviver), new Map()).evaluate().coerceString();
    }).filter((path) => path !== "");
  }
  function run(env: NodeJS.ProcessEnv = {}, args: string[] = []): { status: number | null; outputs: Record<string, string>; stderr: string } {
    const outputFile = join(root, ".build/outputs");
    writeFileSync(outputFile, "");
    const commandTemp = mkdtempSync(join(root, ".build/command-temp-"));
    const peerOutput = join(commandTemp, "harn-command-artifacts-peer", "command", "combined.txt");
    mkdirSync(join(peerOutput, ".."), { recursive: true });
    writeFileSync(peerOutput, "another invocation must not be collected\n");
    const future = new Date(Date.now() + 600_000);
    utimesSync(peerOutput, future, future);
    const result = spawnSync("bash", ["scripts/run-first-run-gauntlet.sh", ...args], { cwd: root, env: { HOME: process.env.HOME, PATH: process.env.PATH, TMPDIR: commandTemp, GITHUB_RUN_ID: "123", GITHUB_RUN_ATTEMPT: "2", GITHUB_JOB: "swift", ...env, GITHUB_OUTPUT: outputFile }, encoding: "utf8" });
    const outputs: Record<string, string> = {};
    const lines = readFileSync(outputFile, "utf8").trim().split("\n");
    for (let at = 0; at < lines.length; at += 3) if (lines[at].includes("<<")) outputs[lines[at].split("<<")[0]] = lines[at + 1];
    return { status: result.status, outputs, stderr: result.stderr };
  }
  const positive = run();
  assert.equal(positive.status, 0, positive.stderr);
  assert(uploads(positive.outputs));
  assert.deepEqual(uploadPaths(positive.outputs), [positive.outputs.report, positive.outputs.receipt, positive.outputs.command_output]);
  const receipt = JSON.parse(readFileSync(positive.outputs.receipt, "utf8"));
  assert.equal(receipt.gate.executed, 5);
  assert.equal(receipt.gate.passed, true);
  assert.equal(receipt.eligibleForSourceReuse, true);
  assert.equal(receipt.runtime.measuredSha256, receipt.runtime.bundledSha256);
  assert.equal(receipt.source.head, spawnSync("git", ["rev-parse", "HEAD"], { cwd: root, encoding: "utf8" }).stdout.trim());
  assert.equal(typeof positive.outputs.command_output, "string", "the producer must publish its invocation-specific diagnostic path");
  assert.equal(readFileSync(join(positive.outputs.command_output, currentCommand), "utf8"), "current command diagnostics\n", "owned output does not depend on its modification time");
  assert.equal(readFileSync(join(positive.outputs.command_output, secondCommand), "utf8"), "second command diagnostics\n", "equal command basenames in separate Harn namespaces remain distinct");
  assert.equal(existsSync(join(positive.outputs.command_output, "harn-command-artifacts-peer")), false, "a newer peer artifact outside the invocation stays excluded");
  assert.equal(existsSync(join(positive.outputs.command_output, retainedJournal)), false, "a passing run does not publish its scratch journal");
  assert.equal(existsSync(join(positive.outputs.command_output, retainedEventLog)), false, "a passing run does not publish its event log");
  assert.equal(existsSync(readFileSync(join(root, ".build/last-command-temp"), "utf8")), false, "ordinary success cleans its scratch root");
  assert.equal(join(positive.outputs.command_output, ".."), join(positive.outputs.report, ".."));
  assertions += 16;
  const remoteHead = spawnSync("git", ["rev-parse", "HEAD"], { cwd: root, encoding: "utf8" }).stdout.trim();
  const remoteTree = spawnSync("git", ["rev-parse", "HEAD^{tree}"], { cwd: root, encoding: "utf8" }).stdout.trim();
  const localWithRemoteEnv = run({ BURIN_REMOTE_BUILD_SOURCE_HEAD: "1".repeat(40), BURIN_REMOTE_BUILD_SOURCE_TREE: "2".repeat(40) });
  assert.equal(localWithRemoteEnv.status, 0, localWithRemoteEnv.stderr);
  assert.equal(JSON.parse(readFileSync(localWithRemoteEnv.outputs.receipt, "utf8")).source.head, remoteHead);
  assertions += 2;
  renameSync(join(root, ".git"), join(root, ".build/git-fixture"));
  try {
    const remote = run({ BURIN_REMOTE_BUILD_SOURCE_HEAD: remoteHead, BURIN_REMOTE_BUILD_SOURCE_TREE: remoteTree });
    assert.equal(remote.status, 0, remote.stderr);
    const remoteReceipt = JSON.parse(readFileSync(remote.outputs.receipt, "utf8"));
    assert.equal(remoteReceipt.source.head, remoteHead);
    assert.equal(remoteReceipt.source.tree, remoteTree);
    assert.equal(remoteReceipt.source.clean, false);
    assert.equal(remoteReceipt.gate.passed, true);
    assert.equal(remoteReceipt.eligibleForSourceReuse, false);
    for (const identity of [{}, { BURIN_REMOTE_BUILD_SOURCE_HEAD: "bad", BURIN_REMOTE_BUILD_SOURCE_TREE: remoteTree }]) {
      const unmeasured = run(identity);
      assert.notEqual(unmeasured.status, 0, "an absent or malformed originating revision must fail closed");
      assert.match(unmeasured.stderr, /source identity is unmeasured/);
      assert.equal(JSON.parse(readFileSync(unmeasured.outputs.receipt, "utf8")).gate.passed, false);
    }
    assertions += 12;
  } finally {
    renameSync(join(root, ".build/git-fixture"), join(root, ".git"));
  }
  const retainedScratch = run({}, ["--keep-scratch"]);
  assert.equal(retainedScratch.status, 0, retainedScratch.stderr);
  assert.equal(existsSync(join(readFileSync(join(root, ".build/last-command-temp"), "utf8"), "burin-first-run-gauntlet-current", ".harn", "session-store.sqlite")), true, "explicit keep-scratch keeps the requested workspace");
  assertions += 2;
  // The familiar prior success remains, but neither build failure nor an empty
  // producer can publish it through the actual workflow expression.
  for (const env of [{ FIXTURE_BUILD_FAIL: "1" }, { FIXTURE_EMPTY_REPORT: "1" }]) {
    const failed = run(env);
    assert.notEqual(failed.status, 0);
    assert.equal(failed.outputs.report, undefined);
    assert.equal(failed.outputs.receipt, undefined);
    if (env.FIXTURE_BUILD_FAIL) assert.equal(failed.outputs.command_output, undefined);
    else {
      assert.notEqual(failed.outputs.command_output, positive.outputs.command_output);
      assert.equal(readFileSync(join(failed.outputs.command_output, currentCommand), "utf8"), "current command diagnostics\n");
      assert.equal(readFileSync(join(failed.outputs.command_output, retainedJournal), "utf8"), "durable session journal\n", "a crash retains the current invocation's journal");
      assert.equal(readFileSync(join(failed.outputs.command_output, retainedJournal + "-wal"), "utf8"), "pending wal\n", "a crash retains uncheckpointed journal data");
      assert.equal(JSON.parse(readFileSync(join(failed.outputs.command_output, retainedEventLog), "utf8")).event.reason, "thrash_hard_stop", "a crash retains the stop decision");
    }
    assert.equal(uploads(failed.outputs), !env.FIXTURE_BUILD_FAIL, "a current crash keeps its logs, while a build failure uploads nothing");
    assert.deepEqual(uploadPaths(failed.outputs), env.FIXTURE_BUILD_FAIL ? [] : [failed.outputs.command_output]);
    assert.equal(readFileSync(join(root, ".build/first-run-gauntlet.json"), "utf8"), readFileSync(positive.outputs.report, "utf8"));
    assertions += env.FIXTURE_BUILD_FAIL ? 7 : 11;
  }
  assert.equal(uploads({}), false, "skipped producer has no report output");
  assert.deepEqual(uploadPaths({}), [], "skipped producer cannot select cached upload paths");
  assertions += 2;
  stages[4].status = "failed";
  report.stagesPassed = 4;
  report.stagesFailed = 1;
  report.exitCode = 1;
  writeFileSync(reportFixture, JSON.stringify(report));
  const freshFailure = run({ FIXTURE_GAUNTLET_EXIT: "1" });
  assert.notEqual(freshFailure.status, 0);
  assert.equal(uploads(freshFailure.outputs), true, "a genuine current failure remains available for diagnosis");
  assert.equal(JSON.parse(readFileSync(freshFailure.outputs.receipt, "utf8")).eligibleForSourceReuse, false);
  assert.equal(JSON.parse(readFileSync(freshFailure.outputs.report, "utf8")).stagesFailed, 1);
  assert.equal(readFileSync(join(freshFailure.outputs.command_output, retainedJournal), "utf8"), "durable session journal\n", "a reported failure retains the current journal");
  assert.equal(readFileSync(join(freshFailure.outputs.command_output, retainedJournal + "-wal"), "utf8"), "pending wal\n");
  assert.equal(JSON.parse(readFileSync(join(freshFailure.outputs.command_output, retainedEventLog), "utf8")).event.reason, "thrash_hard_stop", "a reported failure retains the stop decision");
  assertions += 7;
  const failedCopyBin = join(root, ".build", "failed-copy-bin");
  mkdirSync(failedCopyBin);
  writeFileSync(join(failedCopyBin, "cp"), `#!/bin/sh
case "$*" in *session-journals*) exit 9 ;; *) exec /bin/cp "$@" ;; esac
`);
  chmodSync(join(failedCopyBin, "cp"), 0o755);
  const failedCopy = run({ FIXTURE_GAUNTLET_EXIT: "1", PATH: `${failedCopyBin}:${process.env.PATH}` });
  assert.notEqual(failedCopy.status, 0);
  assert.match(failedCopy.stderr, /could not retain journals; scratch remains at/);
  assert.equal(readFileSync(join(readFileSync(join(root, ".build/last-command-temp"), "utf8"), "burin-first-run-gauntlet-current", ".harn", "session-store.sqlite"), "utf8"), "durable session journal\n", "a failed copy leaves the original evidence in place");
  assertions += 3;
  // A candidate consumes the same reached judgment and immutable invocation,
  // rather than a familiar report left by a previous success.
  writeFileSync(join(root, ".harn-revision"), `${candidateRevision}\n`);
  writeFileSync(join(root, "Sources/BurinCore/Resources/bin/.harn-source-revision"), `${candidateRevision}\n`);
  const candidateFailure = run({ FIXTURE_GAUNTLET_EXIT: "1" });
  const candidateWorkflow = load(readFileSync(".github/workflows/harn-repin-rehearsal.yml", "utf8")) as any;
  const candidateUpload = candidateWorkflow.jobs["candidate-first-run-gauntlet"].steps.find((step: any) => step.name === "Publish the candidate gauntlet report");
  assert.equal(candidateUpload.with.path.trim(), "${{ steps.gauntlet.outputs.report }}\n${{ steps.gauntlet.outputs.command_output }}");
  const candidateAlways = { name: "always", minArgs: 0, maxArgs: 0, call: () => new data.BooleanData(true) };
  const candidateUploadAst = new Parser(new Lexer(candidateUpload.if.replace(/^\$\{\{\s*|\s*\}\}$/g, "")).lex().tokens, ["steps"], [candidateAlways]).parse();
  function uploadsCandidate(outputs: Record<string, string>): boolean {
    return JSON.parse(JSON.stringify(new Evaluator(candidateUploadAst,
      JSON.parse(JSON.stringify({ steps: { gauntlet: { outputs } } }), data.reviver),
      new Map([["always", candidateAlways]])).evaluate(), data.replacer)) === true;
  }
  assert.equal(uploadsCandidate({}), false, "setup failure cannot select cached candidate artifacts");
  assert.equal(uploadsCandidate(run({ FIXTURE_BUILD_FAIL: "1" }).outputs), false, "build failure cannot select prior command output");
  const diagnosticFailure = run({ FIXTURE_EMPTY_REPORT: "1" });
  assert.equal(uploadsCandidate(diagnosticFailure.outputs), true, "a current crash still publishes its command diagnostics");
  assert.equal(existsSync(diagnosticFailure.outputs.command_output), true);
  assertions += 5;
  const prUpload = namedStep("Publish the Harn pull request gauntlet report");
  assert.ok(prSteps.indexOf(prUpload) > prSteps.indexOf(gauntlet));
  assert.match(prUpload.uses!, /^actions\/upload-artifact@/);
  assert.equal(prUpload.with!["include-hidden-files"], true);
  for (const outputs of [positive.outputs, freshFailure.outputs, diagnosticFailure.outputs]) {
    assert.equal(uploads(outputs, prUpload, "harn-pr-gauntlet"), true);
    const paths = uploadPaths(outputs, prUpload, "harn-pr-gauntlet");
    assert.deepEqual(paths, [outputs.report, outputs.receipt, outputs.command_output].filter(Boolean));
    assert.ok(paths.length > 0 && paths.every((path) => existsSync(path)), "only the reached producer's existing evidence is selected");
  }
  assert.equal(uploads({}, prUpload, "harn-pr-gauntlet"), false, "a skipped or failed build cannot select an old report");
  assert.equal(uploads(freshFailure.outputs, prUpload, "harn-pr-gauntlet", "pipeline-tests"), false);
  assert.throws(() => uploads(freshFailure.outputs, { ...prUpload, if: "steps.harn-pr-gauntlet.outputs.report != ''" }, "harn-pr-gauntlet"), /explicitly run after producer failure/);
  assertions += 15;
  const projection = candidateWorkflow.jobs["candidate-first-run-gauntlet"].steps.find((step: any) => step.id === "receipt");
  assert.equal(candidateWorkflow.jobs["candidate-first-run-gauntlet"].steps.find((step: any) => step.id === "gauntlet").run,
    "./scripts/run-first-run-gauntlet.sh");
  const always = { name: "always", minArgs: 0, maxArgs: 0, call: () => new data.BooleanData(true) };
  const projectionAst = new Parser(new Lexer(projection.if.replace(/^\$\{\{\s*|\s*\}\}$/g, "")).lex().tokens, ["steps"], [always]).parse();
  function projects(outputs: Record<string, string>): boolean {
    return JSON.parse(JSON.stringify(new Evaluator(projectionAst,
      JSON.parse(JSON.stringify({ steps: { gauntlet: { outputs } } }), data.reviver),
      new Map([["always", always]])).evaluate(), data.replacer)) === true;
  }
  assert.equal(projects(candidateFailure.outputs), true);
  const incompleteOutputs: Record<string, string>[] = [{}, { report: candidateFailure.outputs.report }, { receipt: candidateFailure.outputs.receipt }];
  for (const outputs of incompleteOutputs) {
    assert.equal(projects(outputs), false, "missing current producer or report cannot select projection");
  }
  const projectionScript = join(root, ".build/project-current-gauntlet.sh");
  writeFileSync(projectionScript, projection.run);
  function candidate(output: Record<string, string>, extra: Record<string, string> = {}) {
    const destination = join(root, ".build/project-output");
    writeFileSync(destination, "");
    const result = spawnSync("bash", [projectionScript], { cwd: root,
      env: { HOME: process.env.HOME, PATH: process.env.PATH, GITHUB_RUN_ID: "123", GITHUB_RUN_ATTEMPT: "2", GITHUB_JOB: "swift",
        GAUNTLET_REPORT: output.report, GAUNTLET_PRODUCER_RECEIPT: output.receipt, GITHUB_OUTPUT: destination, ...extra }, encoding: "utf8" });
    return { ...result, stdout: readFileSync(destination, "utf8").replace(/^receipt=/, "").trim() };
  }
  const negative = candidate(candidateFailure.outputs);
  assert.equal(negative.status, 0, negative.stderr);
  const negativeReceipt = JSON.parse(negative.stdout);
  assert.deepEqual(negativeReceipt.observation, { outcome: "failed", producerExitCode: 1, logExitCode: 0 });
  const decisionFile = join(root, ".build/current-negative-product.json");
  const decision = spawnSync("node", ["--experimental-strip-types", "--no-warnings", "scripts/check-pretag-candidate-leg.ts"], { cwd: root,
    env: { HOME: process.env.HOME, PATH: process.env.PATH, PRODUCT_DECISION_FILE: decisionFile,
      PRETAG_SOURCE_REVISION: candidateRevision, PRETAG_LEG_RESULT: "success",
      PRETAG_LEG_RECEIPT: JSON.stringify({ revision: candidateRevision, suite: "harn-linked", testsRun: 1,
        observation: { outcome: "passed", producerExitCode: 0, logExitCode: 0 } }),
      PRETAG_GAUNTLET_LEG_RESULT: "failure", PRETAG_GAUNTLET_LEG_RECEIPT: negative.stdout }, encoding: "utf8" });
  assert.equal(decision.status, 1, "a reached negative keeps the candidate red");
  assert.deepEqual(JSON.parse(readFileSync(decisionFile, "utf8")), { source_revision: candidateRevision,
    verdict: "fail", owed: 2, proven: 1, pending: 0, failed: 1, failed_suites: ["first-run-gauntlet"] });
  // A stage allowed to skip can still reach a real product failure. The
  // credential prerequisite is independent of the offline session stages.
  const credentialReport = JSON.parse(readFileSync(reportFixture, "utf8"));
  credentialReport.stages[4].status = "passed";
  credentialReport.stages[2].status = "failed";
  credentialReport.stages[2].skipReason = null;
  credentialReport.stages[2].cause = "credential_projection_failed";
  credentialReport.stages[6].skipReason = "preceding_stage_failed";
  Object.assign(credentialReport, { stagesExecuted: 6, stagesPassed: 5, stagesFailed: 1,
    stagesSkipped: 1, firstFailure: "credential_grant", exitCode: 12 });
  const requiredFailureText = readFileSync(reportFixture, "utf8");
  writeFileSync(reportFixture, JSON.stringify(credentialReport));
  const credentialFailure = run({ FIXTURE_GAUNTLET_EXIT: "12" });
  assert.equal(credentialFailure.status, 1, "the real gauntlet gate keeps a credential failure red");
  const credentialReceipt = candidate(credentialFailure.outputs);
  assert.equal(credentialReceipt.status, 0, credentialReceipt.stderr);
  assert.deepEqual(JSON.parse(credentialReceipt.stdout).observation,
    { outcome: "failed", producerExitCode: 12, logExitCode: 0 });
  const credentialDecisionFile = join(root, ".build/current-credential-negative-product.json");
  const credentialDecision = spawnSync("node", ["--experimental-strip-types", "--no-warnings", "scripts/check-pretag-candidate-leg.ts"], { cwd: root,
    env: { HOME: process.env.HOME, PATH: process.env.PATH, PRODUCT_DECISION_FILE: credentialDecisionFile,
      PRETAG_SOURCE_REVISION: candidateRevision, PRETAG_LEG_RESULT: "success",
      PRETAG_LEG_RECEIPT: JSON.stringify({ revision: candidateRevision, suite: "harn-linked", testsRun: 1,
        observation: { outcome: "passed", producerExitCode: 0, logExitCode: 0 } }),
      PRETAG_GAUNTLET_LEG_RESULT: "failure", PRETAG_GAUNTLET_LEG_RECEIPT: credentialReceipt.stdout }, encoding: "utf8" });
  assert.equal(credentialDecision.status, 1);
  assert.deepEqual(JSON.parse(readFileSync(credentialDecisionFile, "utf8")), { source_revision: candidateRevision,
    verdict: "fail", owed: 2, proven: 1, pending: 0, failed: 1, failed_suites: ["first-run-gauntlet"] });
  assertions += 5;
  writeFileSync(reportFixture, requiredFailureText);
  for (const input of [
    { ...candidateFailure.outputs, report: positive.outputs.report },
    { ...candidateFailure.outputs, receipt: positive.outputs.receipt },
  ]) assert.notEqual(candidate(input).status, 0, "a prior invocation cannot supply current proof");
  assert.notEqual(candidate(candidateFailure.outputs, { GITHUB_RUN_ATTEMPT: "3" }).status, 0);
  const producerPath = candidateFailure.outputs.receipt;
  const producerText = readFileSync(producerPath, "utf8");
  for (const mutate of [
    (value: Record<string, any>) => { value.processExitCode = null; },
    (value: Record<string, any>) => { value.reportExitCode = 1; },
    (value: Record<string, any>) => { value.source.head = "8".repeat(40); },
    (value: Record<string, any>) => { value.runtime.revision = "8".repeat(40); },
  ]) {
    const value = JSON.parse(producerText); mutate(value);
    writeFileSync(producerPath, JSON.stringify(value));
    assert.notEqual(candidate(candidateFailure.outputs).status, 0);
  }
  writeFileSync(producerPath, producerText);
  const failureReportText = readFileSync(reportFixture, "utf8");
  for (const mutate of [
    (value: Record<string, any>) => { value.stages = value.stages.slice(1); },
    (value: Record<string, any>) => { value.stagesExecuted = 0; },
    (value: Record<string, any>) => { value.stages[4].status = "unknown"; },
    (value: Record<string, any>) => { value.stages[4].status = "skipped"; value.stages[4].skipReason = "unmeasured"; value.stagesExecuted = 4; value.stagesFailed = 0; value.stagesSkipped = 3; },
  ]) {
    const value = JSON.parse(failureReportText); mutate(value);
    writeFileSync(reportFixture, JSON.stringify(value));
    const incomplete = run({ FIXTURE_GAUNTLET_EXIT: "1" });
    if (incomplete.outputs.receipt) assert.notEqual(candidate(incomplete.outputs).status, 0);
    else assert.equal(projects(incomplete.outputs), false);
  }
  writeFileSync(reportFixture, failureReportText);
  const completePass = JSON.parse(failureReportText);
  completePass.stages[4].status = "passed";
  completePass.stagesPassed = 5;
  completePass.stagesFailed = 0;
  completePass.exitCode = 0;
  writeFileSync(reportFixture, JSON.stringify(completePass));
  const candidatePass = candidate(run().outputs);
  assert.equal(candidatePass.status, 0, candidatePass.stderr);
  assert.deepEqual(JSON.parse(candidatePass.stdout).observation,
    { outcome: "passed", producerExitCode: 0, logExitCode: 0 });
  // Live coverage is selected by the wrapper's argv, never by report contents.
  // The real wrapper and checker run against a non-billing producer fixture.
  const liveReport = structuredClone(completePass);
  liveReport.mode = "live";
  for (const stage of liveReport.stages) Object.assign(stage, { status: "passed", skipReason: null });
  Object.assign(liveReport, { stagesExecuted: 7, stagesPassed: 7, stagesSkipped: 0 });
  writeFileSync(reportFixture, JSON.stringify(liveReport));
  const unsolicitedLive = run();
  assert.notEqual(unsolicitedLive.status, 0, "a report cannot opt itself into live judgment");
  assert.match(unsolicitedLive.stderr, /expected offline gauntlet mode/);
  const livePass = run({}, ["--live"]);
  assert.equal(livePass.status, 0, livePass.stderr);
  const liveReceipt = JSON.parse(readFileSync(livePass.outputs.receipt, "utf8"));
  assert.equal(liveReceipt.gate.mode, "live");
  assert.equal(liveReceipt.gate.executed, 7);
  assert.equal(liveReceipt.gate.passed, true);
  assert.equal(liveReceipt.eligibleForSourceReuse, false, "paid coverage cannot certify the offline CI artifact");
  assert.notEqual(candidate(livePass.outputs).status, 0, "candidate projection remains strictly offline");
  assertions += 8;
  for (const env of [{ CI: "true" }, { CI: "1" }, { GITHUB_ACTIONS: "true" }, { GITHUB_ACTIONS: "1" }]) {
    const starts = readFileSync(join(root, ".build/gauntlet-starts"), "utf8");
    const refused = run({ ...env, FIXTURE_BUILD_FAIL: "1" }, ["--live"]);
    assert.notEqual(refused.status, 0);
    assert.match(refused.stderr, /--live is forbidden in CI/);
    assert.deepEqual(refused.outputs, {});
    assert.equal(readFileSync(join(root, ".build/gauntlet-starts"), "utf8"), starts, "CI refusal happens before the producer starts");
    const checker = spawnSync("node", ["--experimental-strip-types", "--no-warnings", "scripts/check-first-run-gauntlet.ts",
      "--report", reportFixture, "--gauntlet-exit", "0", "--expected-mode", "live"],
    { cwd: root, env: { HOME: process.env.HOME, PATH: process.env.PATH, ...env }, encoding: "utf8" });
    assert.notEqual(checker.status, 0);
    assert.match(checker.stderr, /live gauntlet judgment is forbidden in CI/);
    assertions += 6;
  }
  for (const mutate of [
    (value: typeof liveReport) => { value.stages = value.stages.slice(1); value.stagesExecuted = 6; value.stagesPassed = 6; },
    (value: typeof liveReport) => { value.stages[2].status = "skipped"; value.stages[2].skipReason = "no_credential_discoverable"; value.stagesExecuted = 6; value.stagesPassed = 6; value.stagesSkipped = 1; },
    (value: typeof liveReport) => { value.stages[6].status = "skipped"; value.stages[6].skipReason = "not_requested"; value.stagesExecuted = 6; value.stagesPassed = 6; value.stagesSkipped = 1; },
    (value: typeof liveReport) => { value.stages[6].status = "unknown"; },
    (value: typeof liveReport) => { value.stages[6].durationSeconds = null; },
    (value: typeof liveReport) => { value.stages[6].durationSeconds = -1; },
    (value: typeof liveReport) => { delete value.stages[6].detail; },
    (value: typeof liveReport) => { value.stagesExecuted = 0; },
  ]) {
    const value = structuredClone(liveReport); mutate(value);
    writeFileSync(reportFixture, JSON.stringify(value));
    const incompleteLive = run({}, ["--live"]);
    assert.notEqual(incompleteLive.status, 0, "incomplete or malformed live coverage stays red");
    if (incompleteLive.outputs.receipt) assert.equal(JSON.parse(readFileSync(incompleteLive.outputs.receipt, "utf8")).gate.passed, false);
    assertions++;
  }
  writeFileSync(reportFixture, JSON.stringify(completePass));
  assert.notEqual(run({}, ["--live"]).status, 0, "live intent cannot accept an offline report");
  assert.equal(run({ CI: "true" }, ["--provider", "--live"]).status, 0, "a CLI option value does not opt into live execution");
  assertions += 2;
  writeFileSync(reportFixture, failureReportText);
  rmSync(join(root, ".harn-revision"));
  rmSync(join(root, "Sources/BurinCore/Resources/bin/.harn-source-revision"));
  assertions += 22;
  stages[4].status = "passed";
  report.stagesPassed = 5;
  report.stagesFailed = 0;
  report.exitCode = 0;
  stages[0].facts.harn_version = "harn 0.10.155";
  writeFileSync(reportFixture, JSON.stringify(report));
  const stale = run();
  assert.notEqual(stale.status, 0);
  assert.equal(JSON.parse(readFileSync(stale.outputs.receipt, "utf8")).gate.passed, false);
  assert.match(stale.stderr, /expected v0.10.157/);
  assertions += 3;
  stages[0].facts.harn_version = "harn 0.10.157";
  writeFileSync(reportFixture, JSON.stringify(report));
  writeFileSync(join(root, ".build/debug/harn"), "different-runtime\n");
  const different = run();
  assert.notEqual(different.status, 0);
  assert.match(different.stderr, /different Harn binary/);
  assertions += 2;
  // Exercise the actual seed publisher and consumer with small artifact bytes,
  // including its ordinary warming policy and source-qualified retention.
  copyFileSync(join(root, "bin/harn"), join(root, ".build/debug/harn"));
  writeFileSync(join(root, ".build/test-results.xml"), "<testsuite tests=\"5\" failures=\"0\"/>\n");
  const fresh = run();
  assert.equal(fresh.status, 0, fresh.stderr);
  const nativeEnv: NodeJS.ProcessEnv = { ...process.env, GITHUB_RUN_ID: "123", GITHUB_RUN_ATTEMPT: "2", GITHUB_JOB: "swift", BURIN_NATIVE_GAUNTLET_PRODUCER: fresh.outputs.receipt, BURIN_BUILD_TREE_SEED_KEY: "fixture-key", BURIN_BUILD_TREE_SEED_TEST_COPY: "1", NATIVE_FULL_SELECTED: "true", NATIVE_FULL_OUTCOME: "success", NATIVE_APP_SELECTED: "false", NATIVE_APP_OUTCOME: "skipped", NATIVE_APP_TESTS_SELECTED: "false", NATIVE_APP_TESTS_OUTCOME: "skipped", NATIVE_INTEGRATION_SELECTED: "false", NATIVE_INTEGRATION_OUTCOME: "skipped" };
  // Storage is external to the cloned build so publication cannot recurse.
  const storage = mkdtempSync(join(tmpdir(), "burin-native-seed-"));
  const seedTool = (action: string, destination: string, env: NodeJS.ProcessEnv = {}) => spawnSync("bash", ["scripts/build-tree-seed.sh", action, "swift", "native-acceptance", destination, storage], { cwd: root, env: { ...nativeEnv, ...env }, encoding: "utf8" });
  try {
    const published = seedTool("publish", join(root, ".build"));
    assert.equal(published.status, 0, published.stderr);
    assert.match(published.stdout, /Published source-qualified native acceptance/);
    const restored = join(root, ".build/private-consumer");
    const consumer = seedTool("restore", restored);
    assert.equal(consumer.status, 0, consumer.stderr);
    assert.equal(readFileSync(join(restored, "debug/harn"), "utf8"), "fixture-runtime-157\n");
    const requiredMissing = seedTool("restore", join(root, ".build/missing-app"), { NATIVE_REQUIRE_APP: "true" });
    assert.notEqual(requiredMissing.status, 0);
    assert.match(requiredMissing.stderr, /app was not reached/);
    const absentSelection = seedTool("publish", join(root, ".build"), { NATIVE_APP_SELECTED: "" });
    assert.notEqual(absentSelection.status, 0);
    assert.match(absentSelection.stderr, /app selection is unmeasured/);
    const failedGate = seedTool("publish", join(root, ".build"), { NATIVE_INTEGRATION_SELECTED: "true", NATIVE_INTEGRATION_OUTCOME: "failure" });
    assert.notEqual(failedGate.status, 0);
    assert.match(failedGate.stderr, /did not complete/);
    writeFileSync(join(root, ".build/debug/harn"), "mutated-runtime\n");
    const changed = seedTool("publish", join(root, ".build"));
    assert.notEqual(changed.status, 0);
    assert.match(changed.stderr, /harn changed after/);
    // The private consumer remains isolated from its producer's mutation.
    assert.equal(readFileSync(join(restored, "debug/harn"), "utf8"), "fixture-runtime-157\n");
    assertions += 13;
    copyFileSync(join(root, "bin/harn"), join(root, ".build/debug/harn"));
    const snapshots = join(storage, "build-tree-seeds/swift/native-acceptance/fixture-key");
    const firstSnapshot = join(snapshots, readdirSync(snapshots)[0]);
    const secondPublish = seedTool("publish", join(root, ".build"));
    assert.equal(secondPublish.status, 0, secondPublish.stderr);
    assert.equal(readdirSync(snapshots).length, 2, "a fresh publish must preserve the previous unexpired acceptance");
    const cap = seedTool("publish", join(root, ".build"), { BURIN_BUILD_TREE_SEED_MAX_KIB: "1" });
    assert.equal(cap.status, 0);
    assert.match(cap.stdout, /exceeds the 1 KiB ceiling/);
    assert.equal(readdirSync(snapshots).length, 2, "capacity refusal must preserve existing snapshots");
    const size = spawnSync("du", ["-sk", join(root, ".build")], { encoding: "utf8" });
    assert.equal(size.status, 0);
    const buildKib = Number(size.stdout.split(/\s/)[0]);
    assert(buildKib > 0, "collection ceiling must use a non-null measured build size");
    const collectionCap = seedTool("publish", join(root, ".build"), { BURIN_BUILD_TREE_SEED_MAX_KIB: String(buildKib + 1) });
    assert.equal(collectionCap.status, 0);
    assert.match(collectionCap.stdout, /protected snapshots plus current build exceed/);
    assert.equal(readdirSync(snapshots).length, 2);
    assertions += 5;
    const nativeReceipt = join(firstSnapshot, ".burin-native-acceptance.json");
    const originalReceipt = readFileSync(nativeReceipt, "utf8");
    const expired = { ...JSON.parse(originalReceipt), expiresAt: "2000-01-01T00:00:00.000Z" };
    writeFileSync(nativeReceipt, JSON.stringify(expired));
    const pruned = seedTool("publish", join(root, ".build"));
    assert.equal(pruned.status, 0, pruned.stderr);
    assert.equal(existsSync(firstSnapshot), false, "only an explicitly expired qualified snapshot may be pruned");
    assert.equal(readdirSync(snapshots).length, 2);
    const verify = (key: string) => spawnSync("node", ["scripts/native-build-artifact.ts", "verify", "--repository", root, "--build", restored, "--toolchain-key", key, "--receipt", join(restored, ".burin-native-acceptance.json")], { cwd: root, encoding: "utf8" });
    assert.notEqual(verify("wrong-toolchain").status, 0);
    writeFileSync(join(restored, "debug/harn"), "corrupted-private-copy\n");
    assert.notEqual(verify("fixture-key").status, 0);
    assertions += 10;
    const sameTreeCommit = spawnSync("git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "Equivalent tree"], { cwd: root, encoding: "utf8" });
    assert.equal(sameTreeCommit.status, 0, sameTreeCommit.stderr);
    const carried = seedTool("restore", join(root, ".build/equivalent-tree-consumer"));
    assert.equal(carried.status, 0, carried.stderr);
    assert.match(carried.stdout, /Native acceptance artifact verified/);
    assertions += 3;
  } finally { rmSync(storage, { recursive: true, force: true }); }
  console.log(`first-run producer: ${assertions} assertions passed, 0 skipped`);
} finally {
  rmSync(root, { recursive: true, force: true });
}
