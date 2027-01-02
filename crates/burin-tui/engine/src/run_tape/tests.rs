use std::path::Path;
use std::process::Command;

use super::{
    claim_record_directory, RunFlags, StudioRequest, StudioRun, RECORDING_STARTED_NOTICE,
    RESULT_FILE_NAME, RUN_FILE_NAME, TAPE_FILE_NAME,
};

/// Runs one child case with its own home, and returns what the child wrote to
/// stderr.
fn run_in_isolated_home(case: &str) -> String {
    let home = tempfile::tempdir().unwrap();
    run_in_home(case, home.path())
}

fn run_in_home(case: &str, home: &Path) -> String {
    let output = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "run_tape::tests::recording_refusal_child",
            "--nocapture",
        ])
        .env("BURIN_STUDIO_REFUSAL_CASE", case)
        .env("HOME", home)
        .env("BURIN_HOME", home.join(".burin"))
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    assert!(
        output.status.success(),
        "child failed: {}\n{stderr}",
        String::from_utf8_lossy(&output.stdout),
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("1 passed"));
    stderr
}

/// Only the owner can open a closed recording or anything in it.
#[cfg(unix)]
fn assert_private_recording(dir: &Path) {
    use std::os::unix::fs::PermissionsExt;
    assert!(dir.join(TAPE_FILE_NAME).is_file());
    let mut pending = vec![dir.to_path_buf()];
    while let Some(path) = pending.pop() {
        let meta = std::fs::metadata(&path).unwrap();
        let expected = if meta.is_dir() { 0o700 } else { 0o600 };
        let mode = meta.permissions().mode() & 0o777;
        assert_eq!(mode, expected, "{} has mode {mode:o}", path.display());
        if meta.is_dir() {
            pending.extend(std::fs::read_dir(&path).unwrap().map(|e| e.unwrap().path()));
        }
    }
}

fn artifact_bytes(dir: &Path) -> Vec<Vec<u8>> {
    [
        TAPE_FILE_NAME,
        RUN_FILE_NAME,
        RESULT_FILE_NAME,
        "run.tape.cas/kept",
    ]
    .iter()
    .map(|name| {
        let bytes = std::fs::read(dir.join(name)).unwrap();
        assert!(!bytes.is_empty(), "{name} must exist and be nonempty");
        bytes
    })
    .collect()
}

fn run_workspace_probe(root: &Path, value: &str, branch: Option<harn_vm::run_tape::BranchScope>) {
    // The probe runs Harn code directly, so the child installs the standard
    // library itself; its only error is that it is already installed.
    let _ = harn_stdlib::install();
    let root = root.to_path_buf();
    let value = serde_json::to_string(value).unwrap();
    harn_vm::on_vm_stack(move || {
        harn_vm::reset_thread_local_state();
        harn_vm::stdlib::process::set_thread_execution_context(Some(
            harn_vm::orchestration::RunExecutionRecord {
                cwd: Some(root.display().to_string()),
                project_root: Some(root.display().to_string()),
                ..Default::default()
            },
        ));
        let source = format!(
            r#"
import {{ with_llm_script }} from "std/testing"
fn main(harness: Harness) {{
  with_llm_script(harness.llm, [{{text: "done", model: "mock"}}], {{ ->
    harness.llm.call("probe", nil, {{provider: "mock", model: "mock"}})
    harness.fs.write_text(path_join(harness.fs.cwd(), "branch-marker"), {value})
  }})
}}
"#
        );
        let chunk = harn_vm::compile_source(&source).unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        tokio::task::LocalSet::new().block_on(&runtime, async {
            let run = async {
                let mut vm = harn_vm::new_vm();
                harn_vm::register_vm_stdlib(&mut vm);
                vm.set_harness(harn_vm::Harness::real());
                let policy = harn_vm::orchestration::CapabilityPolicy {
                    workspace_roots: vec![root.display().to_string()],
                    sandbox_profile: harn_vm::orchestration::SandboxProfile::WorkspacePaths,
                    ..Default::default()
                };
                harn_vm::orchestration::scope_execution_policy(policy, vm.execute(&chunk))
                    .await
                    .unwrap();
            };
            match branch {
                Some(branch) => branch.run(run).await,
                None => run.await,
            }
        });
    });
}

#[test]
fn branch_results_and_recordings_retain_their_own_workspace_after_exit() {
    run_in_isolated_home("retained-branch");
}

/// A seed carries the project's shared Burin context but leaves out this
/// machine's index, caches and transcripts, and a replay still runs from it.
#[test]
fn a_seed_leaves_local_burin_state_out_and_still_replays() {
    run_in_isolated_home("local-burin-state");
}

/// The seed store removes a seed no run names once its grace window passes,
/// and keeps a seed a recording names or a run holds.
#[test]
fn the_seed_store_removes_only_unused_seeds() {
    run_in_isolated_home("retention");
}

/// A home reached through a symlink still matches each seed to its owner.
#[cfg(unix)]
#[test]
fn an_owned_seed_survives_retention_under_a_symlinked_home() {
    let real = tempfile::tempdir().unwrap();
    let links = tempfile::tempdir().unwrap();
    let home = links.path().join("home");
    std::os::unix::fs::symlink(real.path(), &home).unwrap();
    run_in_home("retention", &home);
}

/// A working copy has the trust its project has when the run starts.
#[cfg(unix)]
#[test]
fn a_copy_is_trusted_only_while_its_project_is() {
    run_in_isolated_home("project-trust");
}

#[test]
fn a_replay_stopped_by_lost_trust_says_so() {
    let refusal = super::trust_taken_away(&harn_vm::run_tape::BranchDivergence {
        call: 2,
        what: "tool call".into(),
        detail: "the recording made no such call".into(),
    });
    assert_eq!(refusal["message"], super::TRUST_TAKEN_AWAY);
    assert_eq!(refusal["diagnostic"], "the recording made no such call");
}

#[test]
fn recording_twice_keeps_the_original_artifacts() {
    run_in_isolated_home("record-twice");
}

#[test]
fn branch_destination_equal_to_source_keeps_the_original_artifacts() {
    run_in_isolated_home("branch-to-source");
}

#[test]
fn a_recording_warns_once_when_it_starts_and_once_when_it_is_saved() {
    let stderr = run_in_isolated_home("recording-only");
    assert_eq!(
        stderr.matches(RECORDING_STARTED_NOTICE).count(),
        1,
        "{stderr}"
    );
    assert_eq!(
        stderr.matches("check it before you share it").count(),
        1,
        "{stderr}"
    );
    assert!(stderr.contains("runs/first"), "{stderr}");
}

#[test]
fn a_tape_from_a_newer_format_is_refused_before_anything_runs() {
    let stderr = run_in_isolated_home("newer-tape");
    assert_eq!(
        stderr.matches(RECORDING_STARTED_NOTICE).count(),
        1,
        "only the baseline may start recording: {stderr}"
    );
}

#[test]
fn a_tape_from_an_older_format_is_refused_in_plain_words_before_anything_is_copied() {
    run_in_isolated_home("older-tape");
}

#[test]
fn a_run_runs_its_check_in_its_own_workspace() {
    run_in_isolated_home("checked");
}

#[test]
fn an_unclosed_session_blocks_the_check_until_cleanup_is_confirmed() {
    run_in_isolated_home("unclosed-session");
}

#[test]
fn concurrent_recordings_have_one_destination_owner() {
    let home = tempfile::tempdir().unwrap();
    let path = home.path().join("run");
    let barrier = std::sync::Arc::new(std::sync::Barrier::new(3));
    let workers: Vec<_> = (0..2)
        .map(|_| {
            let path = path.clone();
            let barrier = barrier.clone();
            std::thread::spawn(move || {
                barrier.wait();
                claim_record_directory(&path).is_ok()
            })
        })
        .collect();
    barrier.wait();
    let winners = workers
        .into_iter()
        .map(|worker| worker.join().unwrap())
        .filter(|won| *won)
        .count();
    assert_eq!(winners, 1);
}

#[test]
fn recording_refusal_child() {
    let Ok(case) = std::env::var("BURIN_STUDIO_REFUSAL_CASE") else {
        return;
    };
    let home = std::path::PathBuf::from(std::env::var_os("HOME").unwrap());
    let project = home.join("project");
    std::fs::create_dir(&project).unwrap();
    std::fs::write(project.join("input.txt"), "original project").unwrap();
    if case == "local-burin-state" {
        // Shared project context the agent reads, beside this machine's state.
        let burin = project.join(".burin");
        for (path, contents) in [
            ("rules.md", "shared rule"),
            ("personas/reviewer.toml", "shared persona"),
            ("personas/state/session.json", "local persona state"),
            ("personas/reviewer/events.ndjson", "local persona events"),
            ("conversations/one.jsonl", "local transcript"),
        ] {
            std::fs::create_dir_all(burin.join(path).parent().unwrap()).unwrap();
            std::fs::write(burin.join(path), contents).unwrap();
        }
        std::fs::create_dir_all(burin.join("index")).unwrap();
        std::fs::write(burin.join("index/symbols.db"), vec![7u8; 8 << 20]).unwrap();
    }
    let run_dir = home.join("runs").join("first");
    let record = StudioRequest {
        record: Some(run_dir.clone()),
        ..StudioRequest::default()
    };
    let mut first = StudioRun::start(
        &record,
        &project,
        Some("task A"),
        None,
        "agent",
        &RunFlags::default(),
    )
    .unwrap();
    if [
        "retained-branch",
        "local-burin-state",
        "retention",
        "project-trust",
    ]
    .contains(&case.as_str())
    {
        run_workspace_probe(first.workspace_root(), "baseline", None);
    }
    if case == "recording-only" {
        // Harn keeps long texts in files of their own below the tape.
        std::fs::create_dir_all(run_dir.join("run.tape.cas")).unwrap();
        std::fs::write(run_dir.join("run.tape.cas/text"), "recorded").unwrap();
    }
    first.finish(None);
    drop(first);
    #[cfg(unix)]
    assert_private_recording(&run_dir);

    match case.as_str() {
        "recording-only" => return,
        "unclosed-session" => {
            let flags = RunFlags {
                verify_command: Some("printf checked > made-by-check".into()),
                ..RunFlags::default()
            };
            for (name, outcome) in [
                ("pending", None),
                ("unreported", None),
                ("skipped", Some(crate::SessionCloseOutcome::Skipped)),
                (
                    "refused",
                    Some(crate::SessionCloseOutcome::Failed {
                        reason: "session close was refused".to_string(),
                    }),
                ),
                ("closed", Some(crate::SessionCloseOutcome::Closed)),
            ] {
                let request = StudioRequest {
                    record: Some(home.join("runs").join(name)),
                    ..StudioRequest::default()
                };
                let mut run =
                    StudioRun::start(&request, &project, Some("task"), None, "agent", &flags)
                        .unwrap();
                let marker = run.workspace_root().join("made-by-check");
                assert!(!marker.exists(), "the seed check must have been reset");
                run.await_session_close();
                if name != "pending" {
                    run.record_session_close(outcome.as_ref());
                }
                let result = run.finish(None);
                if matches!(outcome.as_ref(), Some(crate::SessionCloseOutcome::Closed)) {
                    assert_eq!(std::fs::read_to_string(marker).unwrap(), "checked");
                    assert_eq!(result["check"]["status"], "passed");
                    assert!(result["check_blocked_reason"].is_null());
                } else {
                    assert!(
                        !marker.exists(),
                        "an unclosed session started its grading process"
                    );
                    assert!(result["check"].is_null());
                    assert_eq!(result["unchecked"], "session_not_closed");
                    assert!(!result["check_blocked_reason"].as_str().unwrap().is_empty());
                    if let Some(crate::SessionCloseOutcome::Failed { reason }) = outcome {
                        assert_eq!(result["check_blocked_reason"], reason);
                    }
                }
            }
            return;
        }
        "checked" => {
            let result = |dir: &Path| -> serde_json::Value {
                serde_json::from_slice(&std::fs::read(dir.join(RESULT_FILE_NAME)).unwrap()).unwrap()
            };
            let unchecked = result(&run_dir);
            assert_eq!(unchecked["check"], serde_json::Value::Null);
            assert_eq!(unchecked["unchecked"], "no_check");
            let flags = RunFlags {
                verify_command: Some("grep -q fixed input.txt".into()),
                ..RunFlags::default()
            };
            for (name, fix, status) in [("failing", false, "failed"), ("passing", true, "passed")] {
                let dir = home.join("runs").join(name);
                let request = StudioRequest {
                    record: Some(dir.clone()),
                    ..StudioRequest::default()
                };
                let mut run =
                    StudioRun::start(&request, &project, Some("fix it"), None, "agent", &flags)
                        .unwrap();
                if fix {
                    std::fs::write(run.workspace_root().join("input.txt"), "fixed").unwrap();
                }
                run.finish(Some(0.25));
                drop(run);
                let checked = result(&dir);
                assert_eq!(checked["check"]["status"], status, "{checked}");
                assert_eq!(checked["check"]["command"], "grep -q fixed input.txt");
                // The untouched seed fails this check, so a pass is the agent's.
                assert_eq!(checked["check_before"]["status"], "failed", "{checked}");
                assert_eq!(checked["cost_usd"], 0.25);
                assert!(checked["wall_ms"].is_u64(), "{checked}");
            }
            // A check that already passes on the seed says so, and its output
            // is gone before the agent starts.
            let dir = home.join("runs").join("already-passing");
            let request = StudioRequest {
                record: Some(dir.clone()),
                ..StudioRequest::default()
            };
            let flags = RunFlags {
                verify_command: Some("touch made-by-check".into()),
                ..RunFlags::default()
            };
            let mut run =
                StudioRun::start(&request, &project, Some("fix it"), None, "agent", &flags)
                    .unwrap();
            assert!(!run.workspace_root().join("made-by-check").exists());
            run.finish(None);
            drop(run);
            assert_eq!(result(&dir)["check_before"]["status"], "passed");
            // The check ran in each run's copy, never in the project.
            assert_eq!(
                std::fs::read_to_string(project.join("input.txt")).unwrap(),
                "original project"
            );
            return;
        }
        "retained-branch" => {
            // An older Burin recorded flags that are gone since. They are skipped.
            let run_file = run_dir.join(super::RUN_FILE_NAME);
            let mut recorded: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&run_file).unwrap()).unwrap();
            for gone in ["smart_model", "smart_provider", "smart_tool_format"] {
                recorded["flags"][gone] = "old".into();
            }
            std::fs::write(&run_file, recorded.to_string()).unwrap();
            let baseline = super::StudioRunFile::load(&run_dir).unwrap();
            let baseline_root = baseline.workspace.storage_path().join("workspace");
            for record in [true, false] {
                let branch_dir = home.join(if record {
                    "recorded-branch"
                } else {
                    "unrecorded-branch"
                });
                let request = StudioRequest {
                    record: record.then(|| branch_dir.clone()),
                    branch_from: Some(run_dir.clone()),
                    live_after: Some(0),
                    ..StudioRequest::default()
                };
                let mut branch = StudioRun::start(
                    &request,
                    &project,
                    None,
                    None,
                    "agent",
                    &RunFlags::default(),
                )
                .unwrap();
                let root = branch.workspace_root().to_path_buf();
                assert_ne!(root, baseline_root);
                run_workspace_probe(&root, "branch", super::armed_branch());
                let result = branch.finish(None);
                assert_eq!(result["branch"]["live_calls"], 1);
                assert_eq!(result["branch"]["served_calls"], 0);
                drop(branch);
                assert_eq!(
                    std::fs::read_to_string(root.join("branch-marker")).unwrap(),
                    "branch"
                );
                if record {
                    let retained = super::StudioRunFile::load(&branch_dir).unwrap();
                    assert_ne!(
                        retained.workspace.storage_path(),
                        baseline.workspace.storage_path()
                    );
                    assert_eq!(retained.workspace.storage_path().join("workspace"), root);
                    let restored =
                        harn_hostlib::workspace_checkpoint::ReplayWorkspace::restore_saved(
                            &retained.workspace,
                        )
                        .unwrap();
                    assert!(
                        !restored.path().join("branch-marker").exists(),
                        "the recording retains its starting seed"
                    );
                }
                assert_eq!(
                    std::fs::read_to_string(baseline_root.join("branch-marker")).unwrap(),
                    "baseline"
                );
            }
            return;
        }
        "local-burin-state" => {
            // What a copy carries: the shared context, never the local state.
            let assert_copy = |root: &Path, what: &str| {
                for kept in ["rules.md", "personas/reviewer.toml"] {
                    assert!(
                        root.join(".burin").join(kept).is_file(),
                        "{what} lost {kept}"
                    );
                }
                for left_out in [
                    "index",
                    "conversations",
                    "personas/state",
                    "personas/reviewer/events.ndjson",
                ] {
                    assert!(
                        !root.join(".burin").join(left_out).exists(),
                        "{what} copied local state {left_out}"
                    );
                }
                assert_eq!(
                    std::fs::read_to_string(root.join("input.txt")).unwrap(),
                    "original project"
                );
            };
            let baseline = super::StudioRunFile::load(&run_dir).unwrap();
            assert_copy(
                &baseline.workspace.storage_path().join("seed"),
                "the recording's seed",
            );
            assert!(
                baseline.workspace.receipt().bytes < 1 << 20,
                "the seed still measures {} bytes",
                baseline.workspace.receipt().bytes
            );
            let branch_dir = home.join("runs").join("branch");
            let request = StudioRequest {
                record: Some(branch_dir.clone()),
                branch_from: Some(run_dir),
                live_after: Some(0),
                ..StudioRequest::default()
            };
            let mut branch = StudioRun::start(
                &request,
                &project,
                None,
                None,
                "agent",
                &RunFlags::default(),
            )
            .unwrap();
            assert_copy(branch.workspace_root(), "the replay's working copy");
            run_workspace_probe(branch.workspace_root(), "branch", super::armed_branch());
            let result = branch.finish(None);
            assert_eq!(result["branch"]["live_calls"], 1, "{result}");
            return;
        }
        "retention" => {
            let storage = home.join(".burin/studio/seeds");
            let record = |name: &str| {
                let dir = home.join("runs").join(name);
                let request = StudioRequest {
                    record: Some(dir.clone()),
                    ..StudioRequest::default()
                };
                let mut run = StudioRun::start(
                    &request,
                    &project,
                    Some("task"),
                    None,
                    "agent",
                    &RunFlags::default(),
                )
                .unwrap();
                run.finish(None);
                drop(run);
                let seed = super::StudioRunFile::load(&dir)
                    .unwrap()
                    .workspace
                    .storage_path()
                    .to_path_buf();
                (dir, seed)
            };
            let kept_seed = super::StudioRunFile::load(&run_dir)
                .unwrap()
                .workspace
                .storage_path()
                .to_path_buf();
            let (gone_dir, gone_seed) = record("deleted");
            let (held_dir, held_seed) = record("held");
            std::fs::remove_dir_all(&gone_dir).unwrap();
            std::fs::remove_dir_all(&held_dir).unwrap();
            let expected_root = super::StudioRunFile::load(&run_dir).unwrap().pipeline_root;
            let references = super::seed_store::recorded_pipeline_roots(&storage).unwrap();
            assert!(
                references.contains(&expected_root),
                "the recording index must retain its runtime package"
            );
            let index = kept_seed.with_file_name(format!(
                "{}.owners",
                kept_seed.file_name().unwrap().to_string_lossy()
            ));
            let original = std::fs::read(&index).unwrap();
            let directory = run_dir.to_string_lossy();
            let truncated = &directory[..directory.len() - 1];
            assert!(!std::path::Path::new(truncated)
                .join(super::RUN_FILE_NAME)
                .exists());
            let isolated = home.join("owner-parser-seeds");
            let uncertain = isolated.join("harn-replay-incomplete-index");
            std::fs::create_dir_all(&uncertain).unwrap();
            std::fs::write(uncertain.join("workspace.lease"), "").unwrap();
            let uncertain_index = isolated.join("harn-replay-incomplete-index.owners");
            std::fs::write(&uncertain_index, truncated).unwrap();
            let expired = std::fs::metadata(&uncertain).unwrap().modified().unwrap()
                + 2 * super::seed_store::UNOWNED_GRACE;
            let inside = home.canonicalize().unwrap();
            for seed in [&uncertain, &gone_seed, &held_seed, &kept_seed] {
                assert!(
                    seed.canonicalize().unwrap().starts_with(&inside),
                    "every copy this test may remove is in its own home"
                );
            }
            let unknown = super::seed_store::prune(&isolated, expired);
            assert_eq!(unknown.removed, 0, "a corrupt index must retain its seed");
            assert!(uncertain.exists());
            assert!(super::seed_store::record_owner(&uncertain, &run_dir).is_err());
            assert_eq!(
                std::fs::read_to_string(&uncertain_index).unwrap(),
                truncated
            );
            std::fs::remove_file(uncertain_index).unwrap();
            assert_eq!(
                super::seed_store::prune(&isolated, std::time::SystemTime::now()).removed,
                0,
                "a seed no run has named yet may still be being set up"
            );
            assert_eq!(
                super::seed_store::prune(&isolated, expired).removed,
                1,
                "a measured missing index still permits unowned cleanup after grace"
            );
            #[cfg(unix)]
            {
                use std::os::unix::ffi::OsStrExt as _;
                let invalid = home.join(std::ffi::OsStr::from_bytes(b"recording-\xff"));
                std::fs::create_dir(&invalid).unwrap();
                let seed = isolated.join("harn-replay-non-utf8-owner");
                std::fs::create_dir(&seed).unwrap();
                let error = super::seed_store::record_owner(&seed, &invalid).unwrap_err();
                assert!(error.to_string().contains("UTF-8"), "{error}");
                assert!(!isolated.join("harn-replay-non-utf8-owner.owners").exists());
            }
            std::fs::write(&index, truncated).unwrap();
            assert!(
                super::seed_store::recorded_pipeline_roots(&storage).is_err(),
                "a crash-truncated absolute owner must not become measured absence"
            );
            for incomplete in ["", "\n"] {
                std::fs::write(&index, incomplete).unwrap();
                assert!(
                    super::seed_store::recorded_pipeline_roots(&storage).is_err(),
                    "an empty owner entry must not become measured absence"
                );
            }
            std::fs::write(&index, "relative/unmeasured-owner\n").unwrap();
            assert!(matches!(
                super::runtime_package_references(),
                burin_tui_util::runtime_package::RecordingReferences::Unmeasured(_)
            ));
            std::fs::write(&index, original).unwrap();
            // A read-only directory, as a Go module cache has, must not stop removal.
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt as _;
                let read_only = gone_seed.join("workspace/go-mod/pkg@v1");
                std::fs::create_dir_all(&read_only).unwrap();
                std::fs::write(read_only.join("go.mod"), "module pkg").unwrap();
                for dir in [read_only.as_path(), read_only.parent().unwrap()] {
                    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o555)).unwrap();
                }
            }
            // A run holding a seed locks its lease, as Harn does.
            let lease = std::fs::File::options()
                .read(true)
                .write(true)
                .open(held_seed.join("workspace.lease"))
                .unwrap();
            lease.try_lock().unwrap();

            // A deleted run's seed goes at once; a later pass finds nothing more.
            let report = super::seed_store::prune(&storage, std::time::SystemTime::now());
            let later = std::time::SystemTime::now() + 2 * super::seed_store::UNOWNED_GRACE;
            assert_eq!(super::seed_store::prune(&storage, later).removed, 0);
            assert_eq!(report.removed, 1, "{report:?}");
            assert!(report.reclaimed_bytes > 0, "{report:?}");
            assert!(report
                .notice()
                .unwrap()
                .starts_with("Studio removed 1 unused workspace copy ("));
            assert!(!gone_seed.exists(), "an unreferenced seed must be removed");
            assert!(!gone_seed
                .with_file_name(format!(
                    "{}.owners",
                    gone_seed.file_name().unwrap().to_string_lossy()
                ))
                .exists());
            assert!(held_seed.exists(), "a seed a run holds must be kept");
            assert!(kept_seed.exists(), "a seed a recording names must be kept");
            // The kept recording still branches.
            drop(lease);
            let request = StudioRequest {
                record: Some(home.join("runs").join("branch")),
                branch_from: Some(run_dir),
                live_after: Some(0),
                ..StudioRequest::default()
            };
            let mut branch = StudioRun::start(
                &request,
                &project,
                None,
                None,
                "agent",
                &RunFlags::default(),
            )
            .unwrap();
            run_workspace_probe(branch.workspace_root(), "branch", super::armed_branch());
            branch.finish(None);
            return;
        }
        "project-trust" => {
            use burin_tui_util::workspace_trust::{
                allows_project_programs, record_workspace_trust, workspace_trust_path,
                TrustDecision,
            };
            const NOW: &str = "2027-01-01T00:00:00Z";
            let root = project.to_str().unwrap();
            // Started in a folder nobody trusts, so only the copy's origin counts.
            let elsewhere = home.join("elsewhere");
            std::fs::create_dir(&elsewhere).unwrap();
            let replay = |from: &Path| {
                let request = StudioRequest {
                    branch_from: Some(from.to_path_buf()),
                    live_after: Some(0),
                    ..StudioRequest::default()
                };
                let flags = RunFlags::default();
                let run = StudioRun::start(&request, &elsewhere, None, None, "agent", &flags);
                let run = run.unwrap();
                let trusted = allows_project_programs(run.workspace_root());
                assert_eq!(run.is_trusted(), trusted);
                (trusted, run.trust_taken_away)
            };
            assert_eq!(replay(&run_dir), (false, false), "never trusted");

            record_workspace_trust(root, TrustDecision::Trust, NOW).unwrap();
            let ledger = std::fs::read(workspace_trust_path()).unwrap();
            let trusted_dir = home.join("runs/trusted");
            let request = StudioRequest {
                record: Some(trusted_dir.clone()),
                ..StudioRequest::default()
            };
            let flags = RunFlags::default();
            let mut run =
                StudioRun::start(&request, &project, Some("task"), None, "agent", &flags).unwrap();
            assert!(run.is_trusted());
            assert!(allows_project_programs(run.workspace_root()));
            run_workspace_probe(run.workspace_root(), "trusted", None);
            run.finish(None);
            drop(run);
            assert_eq!(replay(&trusted_dir), (true, false), "trusted");

            let load = |dir: &Path| super::StudioRunFile::load(dir).unwrap().workspace;
            let first_seed = load(&run_dir).storage_path().to_path_buf();
            let seed = load(&trusted_dir).storage_path().to_path_buf();
            assert!(!allows_project_programs(&first_seed.join("workspace")));
            assert!(!allows_project_programs(seed.parent().unwrap()));
            assert_eq!(
                std::fs::read(workspace_trust_path()).unwrap(),
                ledger,
                "a run must not record trust"
            );

            // A recording that brings its own copy can't vouch for it.
            let brought = home.canonicalize().unwrap().join("brought");
            let name = seed.file_name().unwrap().to_str().unwrap();
            std::fs::create_dir(&brought).unwrap();
            let origin = seed.with_file_name(format!("{name}.origin"));
            for from in [&seed, &origin, &trusted_dir] {
                let copied = Command::new("cp")
                    .arg("-Rp")
                    .arg(from)
                    .arg(&brought)
                    .status();
                assert!(copied.unwrap().success());
            }
            let brought_dir = brought.join("trusted");
            let run_file = brought_dir.join(RUN_FILE_NAME);
            let mut recorded: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&run_file).unwrap()).unwrap();
            recorded["workspace"]["storage_root"] = brought.join(name).to_str().unwrap().into();
            std::fs::write(&run_file, recorded.to_string()).unwrap();
            assert_eq!(replay(&brought_dir), (false, false), "not Burin's own copy");

            record_workspace_trust(root, TrustDecision::Forget, NOW).unwrap();
            assert_eq!(replay(&trusted_dir), (false, true), "trust taken away");
            return;
        }
        "newer-tape" | "older-tape" => {
            let tape_path = run_dir.join(TAPE_FILE_NAME);
            let tape = std::fs::read_to_string(&tape_path).unwrap();
            let (header, records) = tape.split_once('\n').unwrap();
            let mut header: serde_json::Value = serde_json::from_str(header).unwrap();
            let current = header["version"].as_u64().expect("the tape's version");
            let older = case == "older-tape";
            header["version"] = serde_json::json!(if older { current - 1 } else { current + 1 });
            std::fs::write(&tape_path, format!("{header}\n{records}")).unwrap();
            let seeds = home.join(".burin/studio/seeds");
            let seeds_before = std::fs::read_dir(&seeds).unwrap().count();
            let branch_dir = home.join("runs").join("branch");
            let request = StudioRequest {
                record: Some(branch_dir.clone()),
                branch_from: Some(run_dir),
                live_after: Some(0),
                ..StudioRequest::default()
            };
            let error = StudioRun::start(
                &request,
                &project,
                None,
                None,
                "agent",
                &RunFlags::default(),
            )
            .err()
            .expect("a tape in another format must be refused");
            if older {
                assert_eq!(format!("{error:#}"), super::OLDER_RECORDING);
                assert!(!branch_dir.exists(), "a refused branch claims no directory");
                assert_eq!(
                    std::fs::read_dir(&seeds).unwrap().count(),
                    seeds_before,
                    "a refused branch copies no workspace"
                );
            } else {
                assert!(
                    format!("{error:#}").contains(&format!("declares version {}", current + 1)),
                    "refusal must name the tape's version: {error:#}"
                );
            }
            assert!(!branch_dir.join(RUN_FILE_NAME).exists());
            return;
        }
        _ => {}
    }

    std::fs::create_dir_all(run_dir.join("run.tape.cas")).unwrap();
    std::fs::write(run_dir.join("run.tape.cas/kept"), "existing payload").unwrap();
    let before = artifact_bytes(&run_dir);

    let request = match case.as_str() {
        "record-twice" => record,
        "branch-to-source" => StudioRequest {
            record: Some(run_dir.clone()),
            branch_from: Some(run_dir.clone()),
            live_after: Some(0),
            ..StudioRequest::default()
        },
        _ => panic!("unknown case"),
    };
    let error = StudioRun::start(
        &request,
        &project,
        Some("task B"),
        None,
        "agent",
        &RunFlags::default(),
    )
    .err()
    .expect("the existing recording must be refused");
    assert!(
        format!("{error:#}").contains("must not already exist"),
        "refusal must identify the occupied destination: {error:#}"
    );
    let after = artifact_bytes(&run_dir);
    for (index, name) in [
        TAPE_FILE_NAME,
        RUN_FILE_NAME,
        RESULT_FILE_NAME,
        "run.tape.cas/kept",
    ]
    .iter()
    .enumerate()
    {
        assert!(after[index] == before[index], "{name} changed on refusal");
    }
}

/// A refused replay command reaches the person in the product's words; Harn's
/// text stays as the diagnostic. Other tool errors map to nothing.
#[test]
fn a_refused_replay_command_maps_to_the_plain_message() {
    let harn = "live commands in a relocated replay workspace require an enforced filesystem \
                namespace on this host";
    let events = serde_json::json!([
        {"tool_name": "read", "status": "completed", "raw_output": {"data": "ok"}},
        {"tool_name": "run", "status": "failed", "event": "tool_call_update",
         "raw_output": {"data": {"dispatch_error": true, "error": format!("Thrown: Error [tool_rejected]: {harn}")}}},
    ]);
    let refusal = super::replay_refusal(&events).expect("the refusal is recognized");
    assert_eq!(refusal["message"], super::REPLAY_COMMANDS_REFUSED);
    assert!(refusal["message"]
        .as_str()
        .unwrap()
        .starts_with("Replay can't run commands for this recording"));
    assert!(refusal["diagnostic"].as_str().unwrap().contains(harn));

    let other = serde_json::json!([
        {"tool_name": "run", "status": "failed", "raw_output": {"data": {"error": "command exited 1"}}},
    ]);
    assert!(super::replay_refusal(&other).is_none());
}
