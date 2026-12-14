import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { load } from "js-yaml";
import { assertMacosAppDependencyClosure, classifyPlatformPath, loadPlatformSurfaceRegistry, requiresMacosPullRequestProof, trackedPlatformPaths, validatePlatformSurface } from "../lib/platform-surface.ts";
import { requiresMacos, selectPlatformJobs } from "../ci/select-platform-jobs.ts";
import { withoutReuseGuard } from "../lib/ci-reuse-guard.ts";

const registry = loadPlatformSurfaceRegistry();

test("hidden native app resources keep the macOS owner", () => {
  for (const path of [
    "Sources/BurinApp/Resources/DemoProject/.gitignore",
    "Sources/BurinApp/.fixture",
  ]) {
    assert.equal(classifyPlatformPath(path, registry)?.id, "burin-app", path);
    assert.equal(requiresMacos([path], registry), true, path);
    assert.equal(selectPlatformJobs([path], [], [], registry, false).swiftMacosPullRequestProof, true, path);
  }
});

test("Mac PR proof reaches imported sandbox and completion owners", () => {
  for (const path of [
    "crates/burin-tui/engine/src/lib.rs",
    "crates/burin-tui/engine/src/capability.rs",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn",
  ]) {
    assert.equal(requiresMacosPullRequestProof([path], registry), true, path);
  }
});

test("the selected macOS TUI proof refuses fork code on persistent runners", () => {
  const workflow = load(readFileSync(".github/workflows/ci.yml", "utf8")) as {
    jobs: Record<string, { if: string }>;
  };
  const selected = selectPlatformJobs(["crates/burin-tui/engine/src/sandbox.rs"], [], [], registry, false);
  assert.equal(selected.rustTuiMacosPullRequestProof, true);
  const condition = withoutReuseGuard(workflow.jobs["rust-tui-macos"].if);
  const executes = (event: string, headRepository: string, selection = "true") => runInNewContext(condition, {
    needs: { changes: { outputs: { rust_tui_macos_selected: selection } } },
    github: { event_name: event, repository: "example-org/example-repo",
      event: { pull_request: { head: { repo: { full_name: headRepository } } } } },
  });
  assert.equal(executes("pull_request", "outside/example-repo"), false);
  assert.equal(executes("pull_request", ""), false);
  assert.equal(executes("pull_request", "example-org/example-repo"), true);
  assert.equal(executes("merge_group", ""), true);
  assert.equal(executes("push", ""), true);
  assert.equal(executes("pull_request", "example-org/example-repo", "false"), false);
});

test("the live census accepts covered additions and rejects uncovered additions", () => {
  const files = trackedPlatformPaths();
  const added = "Sources/BurinCore/FutureFeature.swift";
  assert.ok(validatePlatformSurface([...files, added], registry).get("dual")?.includes(added));
  assert.throws(() => validatePlatformSurface([...files, "Sources/UnownedTarget/new.swift"], registry),
    /Unclassified tracked paths/);
});

test("app dependency changes select the macOS canary; tooling-only Rust stays on Linux", () => {
  const darwin = "crates/burin-tui/host/src/credentials/macos_keychain.rs";
  const macosExternalRoots = "crates/burin-tui/permissions/src/permission_policy/external_roots.rs";
  const sharedUtility = "crates/burin-tui/util/src/skill_catalog.rs";
  const tooling = "crates/burin-tui/xtask/src/main.rs";
  assert.equal(requiresMacos([darwin], registry), true);
  assert.equal(requiresMacos([macosExternalRoots], registry), true);
  assert.equal(requiresMacos(["crates/burin-tui/engine/tests/handler_sandbox_seatbelt.rs"], registry), true);
  assert.equal(requiresMacos([sharedUtility], registry), true);
  assert.equal(requiresMacos(["crates/burin-tui/protocol/src/lib.rs"], registry), true);
  assert.equal(requiresMacos([tooling], registry), false);
  assert.equal(requiresMacos(["crates/burin-tui/Cargo.lock"], registry), true);
  assert.deepEqual(selectPlatformJobs([darwin], [], [], registry, false), { swiftMacos: false, swiftMacosPullRequestProof: false, rustTuiMacos: true, rustTuiMacosPullRequestProof: true });
  assert.deepEqual(selectPlatformJobs([sharedUtility], [], [sharedUtility], registry, false),
    { swiftMacos: false, swiftMacosPullRequestProof: false, rustTuiMacos: true, rustTuiMacosPullRequestProof: true });
  assert.deepEqual(selectPlatformJobs([tooling], [], [tooling], registry, false),
    { swiftMacos: false, swiftMacosPullRequestProof: false, rustTuiMacos: false, rustTuiMacosPullRequestProof: false });
});

test("Mac PR proof follows the complete Rust filter input projection", () => {
  for (const path of [
    ".harn-version",
    "scripts/tui-cargo.sh",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn",
  ]) {
    assert.deepEqual(selectPlatformJobs([], [], [path], registry, false), {
      swiftMacos: false,
      swiftMacosPullRequestProof: false,
      rustTuiMacos: true,
      rustTuiMacosPullRequestProof: true,
    }, path);
  }
  assert.deepEqual(
    selectPlatformJobs([], [], ["crates/burin-tui/xtask/src/main.rs"], registry, false),
    { swiftMacos: false, swiftMacosPullRequestProof: false, rustTuiMacos: false, rustTuiMacosPullRequestProof: false },
  );
});

test("macOS TUI PR proof follows the runtime owner and app dependency closure", () => {
  const affected = [
    "crates/burin-tui/engine/src/sandbox.rs",
    "crates/burin-tui/engine/src/sandbox_tests.rs",
    "crates/burin-tui/engine/tests/handler_sandbox_seatbelt.rs",
    "crates/burin-tui/engine/tests/macos_toolchain_sandbox.rs",
    "crates/burin-tui/headless/src/completion_verdict.rs",
    "crates/burin-tui/util/src/sandbox_roots.rs",
    "crates/burin-tui/util/src/completion_control.rs",
    "crates/burin-tui/engine/src/transport.rs",
    "crates/burin-tui/app/src/main.rs",
    "Sources/BurinCore/Resources/pipelines/mode/research.harn",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/completion-judge.harn",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/workflow/completion-attempt.harn",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/completion-judge-shards/gate-decision.harn",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/repository-commit-checks.harn",
    "Sources/BurinCore/Resources/pipelines/lib/runtime/repository-commit-checks-unmeasured.harn.prompt",
  ];
  for (const path of affected) assert.equal(requiresMacosPullRequestProof([path], registry), true, path);
  for (const path of [
    "crates/burin-tui/xtask/src/main.rs",
    "Sources/BurinCore/Agent/LanguageConfig.swift",
  ]) assert.equal(requiresMacosPullRequestProof([path], registry), false, path);
  assert.equal(selectPlatformJobs(affected, [], affected, registry, false).rustTuiMacosPullRequestProof, true);
  assert.equal(selectPlatformJobs([], [], [], registry, false).rustTuiMacosPullRequestProof, false);
});

test("every local Cargo dependency of the app keeps macOS coverage", () => {
  const files = trackedPlatformPaths();
  assert.ok(assertMacosAppDependencyClosure(files, registry) > 0);
  const missingUtility = {
    ...registry,
    rules: registry.rules.map((rule) => rule.id === "rust-macos-app-dependency-crates"
      ? { ...rule, include: rule.include.filter((pattern) => pattern !== "crates/burin-tui/util/**") }
      : rule),
  };
  assert.throws(() => assertMacosAppDependencyClosure(files, missingUtility), /util\/.*lacks macOS coverage/);
  const missingProof = {
    ...registry,
    rules: registry.rules.map((rule) => rule.id === "rust-macos-app-dependency-crates"
      ? { ...rule, macosPullRequestProof: undefined }
      : rule),
  };
  assert.throws(() => assertMacosAppDependencyClosure(files, missingProof), /lacks macOS pull request proof/);
});

test("PR proof globs cannot select files owned by another registry rule", () => {
  const invalid = {
    ...registry,
    rules: registry.rules.map((rule) => rule.id === "rust-macos-app-dependency-crates"
      ? { ...rule, macosPullRequestProof: ["crates/burin-tui/xtask/**"] }
      : rule),
  };
  assert.throws(() => validatePlatformSurface(trackedPlatformPaths(), invalid), /escapes its owning rule/);
});

test("Darwin Swift and app inputs keep macOS coverage", () => {
  assert.equal(requiresMacos(["Sources/BurinCore/Daemon/FSEventsFileSystemWatcher.swift"], registry), true);
  assert.equal(requiresMacos(["Sources/BurinApp/Services/Flow/FlowSliceService.swift"], registry), true);
  assert.equal(requiresMacos(["Sources/BurinCore/Resources/pipelines/lib/tools/annotations.harn"], registry), true);
  // The first-run gauntlet launches mode/auto, whose import graph includes
  // agent-loop. The Rust TUI filter also selects all bundled pipelines.
  const agentLoop = "Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn";
  assert.deepEqual(selectPlatformJobs([agentLoop], [], [agentLoop], registry, false),
    { swiftMacos: true, swiftMacosPullRequestProof: false, rustTuiMacos: true, rustTuiMacosPullRequestProof: true });
  assert.equal(requiresMacos(["Sources/BurinCore/Resources/pipelines/mode/research.harn"], registry), true);
  assert.equal(requiresMacos(["Package.swift"], registry), true);
});

test("unknown code refuses selection and the comprehensive control stays explicit", () => {
  assert.throws(() => requiresMacos(["crates/new-crate/src/lib.rs"], registry), /no registry rule/);
  assert.throws(() => selectPlatformJobs(["Package.swift"], [], [], registry, false), /outside its roots/);
  assert.deepEqual(selectPlatformJobs([], [], [], registry, true), { swiftMacos: true, swiftMacosPullRequestProof: false, rustTuiMacos: true, rustTuiMacosPullRequestProof: true });
});

test("the workflow CLI writes measured booleans and refuses absent changed-file evidence", () => {
  const dir = mkdtempSync(join(tmpdir(), "burin-platform-select-"));
  try {
    const xtask = JSON.stringify(["crates/burin-tui/xtask/src/main.rs"]);
    const base: Record<string, string> = {
      platform_sources: "true", platform_sources_files: xtask,
      "swift-macos": "false", "swift-macos_files": "[]",
      "rust-tui": "true", "rust-tui_files": xtask,
    };
    const command = ["--experimental-strip-types", "--no-warnings", "scripts/ci/select-platform-jobs.ts"];
    let runs = 0;
    const run = (outputs: Record<string, string>, force = "false") => {
      runs += 1;
      const outputsPath = join(dir, `filter-outputs-${runs}.json`);
      const output = join(dir, `github-output-${runs}`);
      writeFileSync(outputsPath, JSON.stringify(outputs));
      const result = spawnSync(process.execPath, command, {
        env: { ...process.env, GITHUB_OUTPUT: output, FILTER_OUTPUTS_PATH: outputsPath, CI_PLATFORM_FORCE: force },
        encoding: "utf8",
      });
      return { ...result, written: result.status === 0 ? readFileSync(output, "utf8") : "" };
    };
    const portable = run(base);
    assert.equal(portable.status, 0, portable.stderr);
    assert.match(portable.written, /swift_macos=false\nrust_tui_macos=false\nrust_tui_pr_proof=false\n/);
    assert.match(portable.written, /swift_pr_proof=false\n/);
    const rustBuildInput = run({ ...base, platform_sources: "false", "rust-tui_files": JSON.stringify([".harn-version"]) });
    assert.equal(rustBuildInput.status, 0, rustBuildInput.stderr);
    assert.match(rustBuildInput.written, /swift_macos=false\nrust_tui_macos=true\nrust_tui_pr_proof=true\n/);
    const nativeAsset = run({
      ...base, "rust-tui": "false",
      platform_sources_files: JSON.stringify(["Sources/BurinApp/Assets.xcassets/AppIcon.appiconset/Contents.json"]),
    });
    assert.equal(nativeAsset.status, 0, nativeAsset.stderr);
    assert.match(nativeAsset.written, /swift_macos=true\n/);
    assert.match(nativeAsset.written, /swift_pr_proof=true\n/);
    const missingSources = run({ ...base, platform_sources_files: "" });
    assert.notEqual(missingSources.status, 0);
    assert.match(missingSources.stderr, /platform_sources filter selected true but reported no changed-file list/);
    const { "rust-tui_files": _, ...noRustFiles } = base;
    const missing = run(noRustFiles);
    assert.notEqual(missing.status, 0);
    assert.match(missing.stderr, /reported no changed-file list/);
    const { "swift-macos": _proof, ...noSwiftProof } = base;
    const missingSwiftProof = run(noSwiftProof);
    assert.notEqual(missingSwiftProof.status, 0);
    assert.match(missingSwiftProof.stderr, /swift-macos filter has no measured true\/false result/);
    const missingProofFiles = run({ ...base, "swift-macos": "true", "swift-macos_files": "" });
    assert.notEqual(missingProofFiles.status, 0);
    assert.match(missingProofFiles.stderr, /swift-macos filter selected true but reported no changed-file list/);
    const unknownForce = run(base, "");
    assert.notEqual(unknownForce.status, 0);
    assert.match(unknownForce.stderr, /CI_PLATFORM_FORCE has no measured true\/false result/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("CI selects both macOS jobs from the registry projection and checks the census first", () => {
  const workflow = load(readFileSync(".github/workflows/ci.yml", "utf8")) as {
    jobs: { changes: {
      outputs: Record<string, string>;
      steps: Array<{ id?: string; name?: string; env?: Record<string, string>; run?: string }>;
    } };
  };
  const changes = workflow.jobs.changes;
  const censusIndex = changes.steps.findIndex((step) => step.name === "Check platform file census");
  const filterIndex = changes.steps.findIndex((step) => step.id === "filter");
  const projection = changes.steps.find((step) => step.id === "platform");
  const filters = load(readFileSync(".github/ci-path-filters.yml", "utf8")) as Record<string, string[]>;
  assert.ok(censusIndex >= 0 && censusIndex < filterIndex, "census must gate path filtering");
  assert.ok(projection && filterIndex < changes.steps.indexOf(projection), "projection must read filter outputs");
  assert.deepEqual(filters.platform_sources, ["Sources/**", "crates/**"]);
  assert.ok(filters.ci_config?.includes("scripts/ci/cargo-app-dependency-closure.py"));
  assert.ok(filters["rust-tui"]?.includes("Sources/BurinCore/Resources/pipelines/**"));
  assert.ok(filters.rust_tui_supply_chain?.includes("Package.swift"));
  // The filter outputs as selection reads them: an unnarrowed CI policy edit
  // counts as a Swift input (scripts/ci/ci-policy-change.ts).
  assert.equal(projection.env?.FILTER_OUTPUTS_PATH, "${{ steps.ci-policy.outputs.filter_outputs_path }}");
  assert.equal(projection.env?.CI_PROVEN, undefined, "no merge-queue proof skips main's macOS proof");
  assert.match(projection.env?.CI_PLATFORM_FORCE ?? "", /github\.event_name == 'schedule'/);
  assert.doesNotMatch(projection.env?.CI_PLATFORM_FORCE ?? "", /manifest_wiring/);
  // CI wiring with an unnarrowed scripts/ci-policy.toml change folded in.
  assert.match(projection.env?.CI_PLATFORM_FORCE ?? "", /steps\.ci-policy\.outputs\.ci_config == 'true'/);
  assert.doesNotMatch(projection.env?.CI_PLATFORM_FORCE ?? "", /steps\.filter\.outputs\.ci_config/);
  assert.doesNotMatch(projection.env?.CI_PLATFORM_FORCE ?? "", /steps\.filter\.outputs\.package_manifest/);
  assert.match(changes.outputs.rust_tui_macos_selected, /steps\.platform\.outputs\.rust_tui_macos/);
  assert.match(changes.outputs.rust_tui_macos_selected, /steps\.platform\.outputs\.rust_tui_pr_proof/);
  assert.match(changes.outputs.rust_tui_fast_selected, /steps\.force\.outputs\.rust-tui/);
  assert.doesNotMatch(changes.outputs.rust_tui_fast_selected, /steps\.platform\.outputs/);
  assert.match(changes.outputs.swift_full_selected, /steps\.platform\.outputs\.swift_macos/);
  assert.match(changes.outputs.swift_full_selected, /steps\.platform\.outputs\.swift_pr_proof/);
});

// A package.json wiring change forces every surface except the macOS-bound
// ones (bc#9837): the platform projection above, and the surfaces the force
// step lists in PACKAGE_INSENSITIVE_SURFACES. That is sound only while those
// jobs never install packages or run a package script, so each one is held to
// it here, through every local composite action and shell script it runs.
test("macOS-bound jobs that package wiring does not force run no package manager", () => {
  type Step = { name?: string; id?: string; uses?: string; run?: string; env?: Record<string, string> };
  type Job = { if?: string; with?: Record<string, unknown>; steps?: Step[]; uses?: string };
  const ci = load(readFileSync(".github/workflows/ci.yml", "utf8")) as {
    jobs: Record<string, Job & { outputs?: Record<string, string> }>;
  };
  const golden = load(readFileSync(".github/workflows/eval-golden-selftest.yml", "utf8")) as { jobs: Record<string, Job> };
  const force = ci.jobs.changes.steps!.find((step) => step.id === "force")!;
  const insensitive = (force.env?.PACKAGE_INSENSITIVE_SURFACES ?? "").split(/\s+/).filter(Boolean);
  assert.deepEqual(insensitive, ["swift-burinapp", "swift-burinapp-tests", "swift-subprocess", "golden_replay"]);
  assert.match(force.run ?? "", /PACKAGE_INSENSITIVE_SURFACES/);

  // Every job a listed surface can select must be in the census. A new reader
  // of one of these surfaces fails here until it is censused or the surface
  // leaves the list.
  const censused = new Set(["swift", "rust-tui-macos", "eval-golden-selftest", "ci-status"]);
  const readsOutput = (text: string, output: string) => new RegExp(`\\b${output.replace(/-/g, "\\-")}\\b(?![-\\w])`).test(text);
  const outputs = Object.entries(ci.jobs.changes.outputs ?? {})
    .filter(([, expression]) => insensitive.some((surface) => readsOutput(expression, `steps.force.outputs.${surface}`)))
    .map(([name]) => name);
  assert.ok(outputs.includes("swift_app_selected") && outputs.includes("golden_replay"), outputs.join(","));
  for (const [name, job] of Object.entries(ci.jobs)) {
    if (name === "changes") continue;
    const text = JSON.stringify({ if: job.if, with: job.with, steps: job.steps });
    const reads = outputs.filter((output) => readsOutput(text, `needs.changes.outputs.${output}`));
    assert.ok(reads.length === 0 || censused.has(name), `${name} reads ${reads.join(", ")} but is not censused`);
  }

  // An invocation in command position that installs or runs something: any
  // npm subcommand that does, and any non-flag argument to the others (pnpm
  // and yarn run a script named as their first argument).
  const commandStart = String.raw`(?:^|[;&|({\x60]|\b(?:then|do|else|exec|sudo|time))\s*`;
  const packageManager = new RegExp(commandStart + String.raw`(?:npm\s+(?:run|run-script|install|i|ci|exec|test|start|x|explore)\b|(?:pnpm|yarn|npx|corepack)\s+[^-\s])`, "m");
  const offenders: string[] = [];
  const seen = new Set<string>();
  const scanText = (where: string, text: string) => {
    if (packageManager.test(text)) offenders.push(where);
    for (const [, path] of text.matchAll(/(?:^|[\s"'=])(?:\.\/)?(scripts\/[\w./-]+\.sh)\b/g)) {
      if (seen.has(path)) continue;
      seen.add(path);
      const body = readFileSync(path, "utf8").split("\n").filter((line) => !line.trimStart().startsWith("#")).join("\n");
      scanText(path, body);
    }
  };
  const scanSteps = (where: string, steps: Step[] = []) => {
    for (const step of steps) {
      const label = `${where} / ${step.name ?? step.id ?? step.uses}`;
      if (step.uses?.startsWith("./")) {
        const action = `${step.uses.slice(2)}/action.yml`;
        if (!seen.has(action)) {
          seen.add(action);
          scanSteps(action, (load(readFileSync(action, "utf8")) as { runs?: { steps?: Step[] } }).runs?.steps);
        }
      } else if (step.uses && /pnpm|yarn/.test(step.uses)) {
        offenders.push(label);
      }
      if (step.run) scanText(label, step.run);
    }
  };
  scanSteps("ci.yml swift", ci.jobs.swift.steps);
  scanSteps("ci.yml rust-tui-macos", ci.jobs["rust-tui-macos"].steps);
  assert.equal(ci.jobs["eval-golden-selftest"].uses, "./.github/workflows/eval-golden-selftest.yml");
  for (const [name, job] of Object.entries(golden.jobs)) scanSteps(`eval-golden-selftest.yml ${name}`, job.steps);
  assert.ok(seen.has(".github/actions/fetch-harn/action.yml"), "census must reach the local actions");
  assert.ok([...seen].some((path) => path.endsWith(".sh")), "census must reach the shell scripts the jobs run");
  assert.deepEqual(offenders, []);

  // Negative control: the same scan refuses a package script in one of these jobs.
  scanText("control", "set -e\npnpm run test:script:meter\n");
  assert.deepEqual(offenders, ["control"], "the package-manager census did not fire on a package script");
});
