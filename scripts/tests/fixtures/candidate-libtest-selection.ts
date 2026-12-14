import assert from "node:assert/strict"
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { spawnSync } from "node:child_process"
import os from "node:os"
import path from "node:path"

// Exercise the shipped argv through real libtest, including the live-name suffix
// collision that filtered out the deterministic prompt case in run 36959689518.
export function verifyCandidateLibtestSelection(repository: string): void {
  const workflow = readFileSync(
    path.join(repository, ".github/workflows/harn-repin-rehearsal.yml"),
    "utf8",
  )
  const start = workflow.indexOf("          selection=(")
  const end = workflow.indexOf("\n      - name: Record the linked candidate outcome", start)
  assert.ok(start > 0 && end > start)
  const selection = workflow.slice(start, end).replace(/^          /gm, "")
  const root = mkdtempSync(path.join(os.tmpdir(), "candidate-libtest-selection-"))
  const source = path.join(root, "cases.rs")
  const binary = path.join(root, "cases")
  const log = path.join(root, "cargo.log")
  const calls = path.join(root, "cargo-calls.tsv")
  const script = path.join(root, "run.sh")
  const receipt = path.join(root, "candidate-harn-linked-producer.json")
  const helper = "control_socket::workers_pool::orphan_parent_process"
  const parent = "control_socket::workers_pool::a_worker_whose_parent_is_killed_exits_on_its_own"
  const selected = spawnSync(path.join(repository, "scripts/harnw"), ["run", "scripts/candidate-test-selection.harn"], {
    cwd: repository, encoding: "utf8",
  })
  assert.equal(selected.status, 0, selected.stderr)
  const disposition: { excluded: string[]; required: string[] } = JSON.parse(selected.stdout)
  assert.ok(disposition.excluded.includes(helper))
  assert.ok(disposition.required.includes(parent))
  writeFileSync(
    source,
    `
#[test] fn project_facts_round_trip_through_burin_host_responder() {}
#[test] fn scripted_prompt_turn_streams_assistant_text_and_renders() {}
#[test] #[ignore] fn prompt_turn_streams_assistant_text_and_renders() { panic!("live probe must stay unmeasured") }
#[test] #[ignore] fn tool_using_turn_with_hostlib_and_thin_host_completes() { panic!("live probe must stay unmeasured") }
mod core { mod tests { mod slash_context {
#[test] #[ignore] fn context_surface_evidence() { panic!("manual evidence cannot pass") }
}}}
mod control_socket { pub mod workers_pool {
#[test] #[ignore] fn orphan_parent_process() { println!("CHILD_ENTRYPOINT_EXECUTED"); }
#[test] fn a_worker_whose_parent_is_killed_exits_on_its_own() {
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "${helper}", "--ignored", "--nocapture"])
        .output().unwrap();
    assert!(child.status.success());
    assert!(String::from_utf8(child.stdout).unwrap().contains("CHILD_ENTRYPOINT_EXECUTED"));
}
}}
`,
  )
  try {
    const compiled = spawnSync("rustc", ["--test", source, "-o", binary], { encoding: "utf8" })
    assert.equal(compiled.status, 0, compiled.stderr)
    // Mutate executed arguments so moving the flag cannot disable the negative control.
    writeFileSync(
      script,
      `set -euo pipefail
cargo() {
  printf '%s\\t' "$@" >> "$calls"
  printf '\\n' >> "$calls"
  local packages="" previous="" argument
  for argument in "$@"; do
    if [ "$previous" = -p ]; then packages="$packages $argument"; fi
    previous="$argument"
  done
  if [ "$failureMode" = engine ] && [ "$packages" = ' burin-tui-engine' ]; then return 23; fi
  if [ "$failureMode" = app ] && [[ "$packages" == *' burin-tui-app'* ]]; then return 24; fi
  while [ "$1" != -- ]; do shift; done
  shift
  local test_args=() removed=0 arg
  for arg in "$@"; do
    if [ "$selectionMode" = substring ] && [ "$arg" = --exact ]; then
      removed=$((removed + 1))
    else
      test_args+=("$arg")
    fi
  done
  if [ "$selectionMode" = missing-parent ]; then test_args+=(--skip '${parent}'); fi
  if [ "$selectionMode" = substring ] && [ "$removed" -eq 0 ]; then
    echo 'negative control removed no executed --exact argument' >&2
    return 2
  fi
  "$binary" "\${test_args[@]}"
}
if [ "$failureMode" = log ]; then
  tee() { cat >/dev/null; return 25; }
fi
${selection}`,
    )
    const run = (selectionMode = "exact", failureMode = "none") => {
      writeFileSync(calls, "")
      rmSync(receipt, { force: true })
      rmSync(log, { force: true })
      const result = spawnSync("bash", [script], {
        encoding: "utf8",
        env: {
          ...process.env,
          binary,
          log,
          calls,
          failureMode,
          REVISION: "a".repeat(40),
          CANDIDATE_LINKED_RECEIPT_DIR: root,
          selectionMode,
          excluded: disposition.excluded.filter((name) => selectionMode !== "missing-helper" || name !== helper).join("\n"),
          required: disposition.required.join("\n"),
        },
      })
      const argumentsByCall = readFileSync(calls, "utf8")
        .trim()
        .split("\n")
        .map((line) => line.trimEnd().split("\t"))
      return { ...result, argumentsByCall, receipt: JSON.parse(readFileSync(receipt, "utf8")) }
    }
    const old = run("substring")
    assert.equal(old.status, 1, `${old.stderr}\n${old.stdout}`)
    assert.match(old.stdout, /2 passed; 0 failed; 0 ignored/)
    assert.match(old.stdout, /Required candidate integration case did not execute: scripted_prompt/)
    assert.doesNotMatch(
      old.stdout,
      /^test scripted_prompt_turn_streams_assistant_text_and_renders \.\.\. ok$/m,
    )
    const fixed = run()
    assert.equal(fixed.status, 0, `${fixed.stderr}\n${fixed.stdout}`)
    for (const name of [
      "project_facts_round_trip_through_burin_host_responder",
      "scripted_prompt_turn_streams_assistant_text_and_renders",
      parent,
    ]) {
      assert.ok(fixed.stdout.split("\n").includes(`test ${name} ... ok`), fixed.stdout)
    }
    assert.match(fixed.stdout, /3 passed; 0 failed; 0 ignored/)
    const unexcludedHelper = run("missing-helper")
    assert.equal(unexcludedHelper.status, 1, `${unexcludedHelper.stderr}\n${unexcludedHelper.stdout}`)
    assert.match(unexcludedHelper.stdout, /3 passed; 0 failed; 1 ignored/)
    assert.match(unexcludedHelper.stdout, /A harn-linked test skipped itself/)
    const missingParent = run("missing-parent")
    assert.equal(missingParent.status, 1, `${missingParent.stderr}\n${missingParent.stdout}`)
    assert.match(missingParent.stdout, /2 passed; 0 failed; 0 ignored/)
    assert.ok(missingParent.stdout.includes(`Required candidate integration case did not execute: ${parent}`))
    const packages = (args: string[]) => args.filter((_, index) => args[index - 1] === "-p")
    assert.deepEqual(
      fixed.argumentsByCall.map(packages),
      [["burin-tui-engine"], ["burin-tui-app", "burin-tui-headless", "burin-tui-session-core"]],
      "the engine must finish before any consuming package is tested",
    )
    assert.deepEqual(
      fixed.argumentsByCall[0].slice(fixed.argumentsByCall[0].indexOf("--")),
      fixed.argumentsByCall[1].slice(fixed.argumentsByCall[1].indexOf("--")),
      "both stages retain the same exact exclusions",
    )
    assert.deepEqual(fixed.receipt, {
      revision: "a".repeat(40),
      producerExitCode: 0,
      logExitCode: 0,
    })
    const failedEngine = run("exact", "engine")
    assert.equal(failedEngine.status, 23)
    assert.deepEqual(failedEngine.argumentsByCall.map(packages), [["burin-tui-engine"]])
    assert.equal(failedEngine.receipt.producerExitCode, 23)
    const failedApp = run("exact", "app")
    assert.equal(failedApp.status, 24)
    assert.equal(failedApp.argumentsByCall.length, 2)
    assert.equal(failedApp.receipt.producerExitCode, 24)
    const failedLog = run("exact", "log")
    assert.equal(failedLog.status, 25)
    assert.deepEqual(failedLog.receipt, {
      revision: "a".repeat(40),
      producerExitCode: 0,
      logExitCode: 25,
    })
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
}
