use super::*;

#[test]
fn slash_checkpoint_toggles_persisted_session_setting() {
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().unwrap();
    guard.set("BURIN_HOME", home.path());
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(home.path().to_string_lossy().into_owned());

    // The undo point has to exist before the turn that needs it, so a fresh
    // install has the safety net on without being asked (#4285).
    let status = run_command(&mut app, &transport, "/checkpoint")
        .expect("checkpoint status")
        .expect("notice");
    assert_eq!(
        status,
        "Git checkpoint safety net: enabled. This workspace is not a Git worktree."
    );

    let disabled = run_command(&mut app, &transport, "/checkpoint off")
        .expect("checkpoint off")
        .expect("notice");
    assert_eq!(
        disabled,
        format!(
            "Git checkpoint safety net: disabled. Saved to {}.",
            home.path().join("config.json").display()
        )
    );
    let saved: Value =
        serde_json::from_str(&std::fs::read_to_string(home.path().join("config.json")).unwrap())
            .unwrap();
    assert_eq!(saved["tui"]["session"]["gitCheckpoint"], json!(false));

    let enabled = run_command(&mut app, &transport, "/checkpoint on")
        .expect("checkpoint on")
        .expect("notice");
    assert_eq!(
        enabled,
        format!(
            "Git checkpoint safety net: enabled. Saved to {}.",
            home.path().join("config.json").display()
        )
    );
    let saved: Value =
        serde_json::from_str(&std::fs::read_to_string(home.path().join("config.json")).unwrap())
            .unwrap();
    assert_eq!(saved["tui"]["session"]["gitCheckpoint"], json!(true));
}

#[test]
fn slash_checkpoint_create_and_revert_restores_workspace_snapshot() {
    let repo = init_git_repo();
    std::fs::write(repo.path().join("tracked.txt"), "pre-run dirty\n").unwrap();
    std::fs::write(repo.path().join("untracked.txt"), "pre-run untracked\n").unwrap();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/checkpoint create")
        .expect("checkpoint create")
        .expect("notice");
    let checkpoint_id = notice
        .split_whitespace()
        .nth(2)
        .expect("checkpoint id")
        .trim_end_matches('.')
        .to_string();

    std::fs::write(repo.path().join("tracked.txt"), "agent edit\n").unwrap();
    std::fs::write(repo.path().join("agent.txt"), "agent file\n").unwrap();

    // Step one names the damage and does none of it (#4285).
    let preview = run_command(
        &mut app,
        &transport,
        &format!("/checkpoint revert {checkpoint_id}"),
    )
    .expect("checkpoint revert preview")
    .expect("notice");
    assert_eq!(
        preview,
        format!(
            "Reverting to checkpoint {checkpoint_id} (tui-manual) would change 2 file(s):\n\nOverwrite 1 file(s) with the checkpoint's version:\n  tracked.txt\n\nDelete 1 file(s) that did not exist at the checkpoint:\n  agent.txt\n\nBurin saves a checkpoint of your current files first, so this is undoable.\nRun /checkpoint revert {checkpoint_id} confirm to go ahead."
        )
    );
    assert_eq!(
        std::fs::read_to_string(repo.path().join("tracked.txt")).unwrap(),
        "agent edit\n",
        "an unconfirmed revert must not touch the working tree"
    );
    assert!(
        repo.path().join("agent.txt").exists(),
        "an unconfirmed revert must not delete anything"
    );

    let restored = run_command(
        &mut app,
        &transport,
        &format!("/checkpoint revert {checkpoint_id} confirm"),
    )
    .expect("checkpoint revert")
    .expect("notice");

    let restored_prefix = format!(
        "Reverted to checkpoint {checkpoint_id}: 1 file(s) overwritten, 1 deleted.\nYour files from before the revert are checkpoint "
    );
    let undo_id = restored
        .strip_prefix(&restored_prefix)
        .and_then(|tail| tail.split_once('.'))
        .map(|(id, _)| id)
        .expect("revert notice carries an undo checkpoint id");
    assert_eq!(
        restored,
        format!("{restored_prefix}{undo_id}. Preview undo with /checkpoint revert {undo_id}.")
    );
    assert_eq!(
        std::fs::read_to_string(repo.path().join("tracked.txt")).unwrap(),
        "pre-run dirty\n"
    );
    assert_eq!(
        std::fs::read_to_string(repo.path().join("untracked.txt")).unwrap(),
        "pre-run untracked\n"
    );
    assert!(!repo.path().join("agent.txt").exists());
}

#[test]
fn slash_checkpoint_list_surfaces_revert_commands() {
    let repo = init_git_repo();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());

    let empty = run_command(&mut app, &transport, "/checkpoint list")
        .expect("checkpoint list")
        .expect("notice");
    assert_eq!(empty, "No Git checkpoints found for this workspace.");

    // Generated Burin state stays ignored; a dirty checkpoint must capture
    // an actual workspace edit rather than depend on that state leaking.
    std::fs::write(repo.path().join("authored.txt"), "workspace edit\n").unwrap();
    let notice = run_command(&mut app, &transport, "/checkpoint create")
        .expect("checkpoint create")
        .expect("notice");
    let checkpoint_id = notice
        .split_whitespace()
        .nth(2)
        .expect("checkpoint id")
        .trim_end_matches('.')
        .to_string();

    let listed = run_command(&mut app, &transport, "/checkpoint list")
        .expect("checkpoint list")
        .expect("notice");
    let lines = listed.lines().collect::<Vec<_>>();
    assert_eq!(lines.len(), 2, "{listed}");
    assert!(
        lines[0].starts_with("Git checkpoints (1 newest first, ")
            && lines[0].ends_with(" on disk):"),
        "{listed}"
    );
    let fields = lines[1].split(" | ").collect::<Vec<_>>();
    assert_eq!(fields.len(), 5, "{listed}");
    assert_eq!(fields[0], format!("- {checkpoint_id}"));
    assert_eq!(fields[1], "tui-manual");
    assert_eq!(fields[2], "dirty");
    assert!(fields[3].starts_with("base "), "{listed}");
    assert_eq!(fields[4], format!("/checkpoint revert {checkpoint_id}"));
}

#[test]
fn enabled_checkpoint_attaches_revert_id_to_review_window() {
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().unwrap();
    guard.set("BURIN_HOME", home.path());
    let repo = init_git_repo();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());

    run_command(&mut app, &transport, "/checkpoint on").expect("enable checkpoint");
    app.composer.insert_str("edit the workspace");
    submit_prompt(&mut app, &transport).expect("submit prompt");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    let saved = req_rx.try_recv().expect("save request");
    assert_eq!(saved["method"], json!("session/save_prompt"));
    let request = req_rx.try_recv().expect("session prompt request");
    assert_eq!(request["method"], json!("session/prompt"));

    let checkpoint_id = app
        .overlay_data
        .review
        .run_checkpoint_id()
        .expect("checkpoint id")
        .to_string();
    stage_review_diff(&mut app, "edit-1", "tracked.txt");
    assert_eq!(
        app.overlay_data.review.run_checkpoint_id(),
        Some(checkpoint_id.as_str())
    );
}

#[test]
fn slash_harn_delegated_commands_invoke_expected_pipelines() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let (fake_harn, args_path, input_path) = fake_harn_capture_script(
        temp.path(),
        r#"{"schemaVersion":1,"ok":true,"data":{"ok":true,"marker":7},"error":null,"warnings":[]}"#,
    );
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root");
    let pipeline_root = repo_root.join("Sources/BurinCore/Resources/pipelines");
    guard.set("BURIN_HARN_BINARY", &fake_harn);
    guard.set("BURIN_PIPELINE_DIR", &pipeline_root);

    let enveloped =
        r#"{"schemaVersion":1,"ok":true,"data":{"ok":true,"marker":7},"error":null,"warnings":[]}"#;
    let bare = r#"{"ok":true,"marker":7}"#;
    let cases: &[(&str, &str, &[&str], &str, bool)] = &[
        ("/context", "knowledge/context.harn", &[], enveloped, false),
        (
            "/env show",
            "workspace/env.harn",
            &["scan"],
            enveloped,
            false,
        ),
        (
            "/eval smoke",
            "eval/run.harn",
            &["smoke", "--json"],
            bare,
            false,
        ),
        (
            "/monitor-pr owner/repo 42",
            "pr/monitor.harn",
            &["owner/repo 42", "--json"],
            bare,
            false,
        ),
        (
            "/learn status",
            "knowledge/learn.harn",
            &["status"],
            enveloped,
            false,
        ),
        (
            "/learn accept candidate-123",
            "knowledge/learn.harn",
            &["accept", "candidate-123"],
            enveloped,
            true,
        ),
        ("/memory", "knowledge/memory.harn", &[], enveloped, false),
        (
            "/memory forget learned-command-test",
            "knowledge/memory.harn",
            &["forget", "learned-command-test"],
            enveloped,
            true,
        ),
        (
            "/checks",
            "knowledge/memory.harn",
            &["checks"],
            enveloped,
            false,
        ),
        (
            "/checks set test make test",
            "knowledge/memory.harn",
            &["checks", "set", "test", "make", "test"],
            enveloped,
            true,
        ),
        (
            "/library list",
            "knowledge/librarian.harn",
            &["list"],
            enveloped,
            false,
        ),
    ];

    for (input, pipeline_suffix, expected_tail, expected_notice, allows_project_write) in cases {
        let _ = std::fs::remove_file(&args_path);
        let _ = std::fs::remove_file(&input_path);

        let (transport, _req_rx) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(repo_root.to_string_lossy().into_owned());
        let notice = run_command(&mut app, &transport, input)
            .unwrap_or_else(|error| panic!("{input} errored: {error}"))
            .expect("notice");
        assert_eq!(&notice, expected_notice, "{input}");

        let argv = std::fs::read_to_string(&args_path)
            .expect("argv capture")
            .lines()
            .map(str::to_string)
            .collect::<Vec<_>>();
        assert_eq!(argv.first().map(String::as_str), Some("run"), "{input}");
        if *allows_project_write {
            assert!(
                argv.windows(2).any(|pair| {
                    pair[0] == "--write-root" && same_existing_path(&pair[1], &repo_root)
                }),
                "{input} argv: {argv:?}; expected writable project root {}",
                repo_root.display()
            );
            assert!(
                !argv.windows(2).any(|pair| {
                    pair[0] == "--read-only-root" && same_existing_path(&pair[1], &repo_root)
                }),
                "{input} argv: {argv:?}; accepted candidate must not retain a conflicting read-only root"
            );
        } else {
            assert!(
                argv.windows(2).any(|pair| {
                    pair[0] == "--read-only-root" && same_existing_path(&pair[1], &repo_root)
                }),
                "{input} argv: {argv:?}; expected project root {}",
                repo_root.display()
            );
        }
        assert!(
            argv.windows(2).any(|pair| {
                pair[0] == "--read-only-root" && same_existing_path(&pair[1], &pipeline_root)
            }),
            "{input} argv: {argv:?}; expected pipeline root {}",
            pipeline_root.display()
        );
        let separator = argv
            .iter()
            .position(|arg| arg == "--")
            .unwrap_or_else(|| panic!("{input} missing separator: {argv:?}"));
        assert!(
            argv.get(separator.saturating_sub(1))
                .map(|arg| arg.ends_with(pipeline_suffix))
                .unwrap_or(false),
            "{input} argv: {argv:?}"
        );
        let expected = expected_tail
            .iter()
            .map(|arg| arg.to_string())
            .collect::<Vec<_>>();
        assert_eq!(
            argv.get((separator + 1)..).unwrap_or(&[]),
            expected.as_slice(),
            "{input}"
        );

        if *input == "/context" {
            let captured_input: Value =
                serde_json::from_str(&std::fs::read_to_string(&input_path).expect("input capture"))
                    .expect("pipeline input json");
            assert!(captured_input["compact_text"].is_string());
            assert!(captured_input["readiness_json"].is_string());
        }
    }
}

#[cfg(unix)]
#[test]
fn slash_import_pack_uses_shared_harnpack_flow() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let project_root = temp.path().join("project");
    std::fs::create_dir_all(&project_root).expect("project dir");
    std::fs::write(project_root.join("fixture.harnpack"), "pack").expect("pack");
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_HOME"]);
    let (fake_harn, args_path) = fake_import_pack_harn_script(temp.path());
    guard.set("BURIN_HARN_BINARY", &fake_harn);
    guard.set("BURIN_HOME", temp.path().join("burin-home"));

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project_root.to_string_lossy().into_owned());
    let notice = run_command(
        &mut app,
        &transport,
        "/import-pack fixture.harnpack --remember-unsigned",
    )
    .expect("import-pack")
    .expect("notice");
    let receipt = project_root.join(".burin/receipts/harnpack-demo-pack-1234567890ab.json");
    assert_eq!(
        notice,
        format!(
            "Imported harnpack demo-pack v1.0.0, workflow demo v3. Its steps were not run. Receipt saved to {}. Unsigned trust remembered for this bundle.",
            receipt.display()
        )
    );

    let captured_args = std::fs::read_to_string(args_path).expect("args");
    let calls = captured_args
        .split("---\n")
        .filter(|call| !call.is_empty())
        .map(|call| call.lines().collect::<Vec<_>>())
        .collect::<Vec<_>>();
    assert_eq!(calls.len(), 2);
    assert_eq!(&calls[0][..2], &["workflow", "preview"]);
    assert_eq!(&calls[1][..2], &["workflow", "run"]);
    assert_eq!(calls[0][2], "--bundle");
    assert_eq!(calls[1][2], "--bundle");
    let receipt_flag = calls[1]
        .iter()
        .position(|arg| *arg == "--receipt-out")
        .expect("workflow run receipt flag");
    assert_eq!(
        calls[1].get(receipt_flag + 1).copied(),
        Some(receipt.to_string_lossy().as_ref())
    );
    assert!(receipt.is_file());
    let trust: Value = serde_json::from_str(
        &std::fs::read_to_string(temp.path().join("burin-home/harnpack-trust.json"))
            .expect("trust"),
    )
    .expect("trust json");
    assert_eq!(trust["version"], json!(1));
    assert_eq!(trust["entries"].as_array().map(Vec::len), Some(1));
    assert_eq!(
        trust["entries"][0]["keyId"],
        json!("__unsigned__:demo-pack")
    );
    assert_eq!(trust["entries"][0]["allowUnsigned"], json!(true));
    assert_eq!(trust["entries"][0]["bundleId"], json!("demo-pack"));
}

#[test]
fn slash_env_profile_commands_are_native() {
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let fake_harn = fake_env_profile_doctor_harn(dir.path());
    guard.set("BURIN_HARN_BINARY", &fake_harn);
    guard.set("BURIN_PIPELINE_DIR", bundled_pipeline_dir());
    std::fs::write(
        dir.path().join("package.json"),
        r#"{"scripts":{"test":"vitest run","dev":"vite"}}"#,
    )
    .expect("package json");
    std::fs::write(dir.path().join("pnpm-lock.yaml"), "").expect("lockfile");

    // The env slash commands now DERIVE missing profiles through the shared
    // Harn implementation (`workspace/env.harn profile`), which spawns the
    // pinned harn binary — unavailable in unit tests. Seed a saved profile so
    // the load path serves it natively.
    std::fs::create_dir_all(dir.path().join(".burin")).expect("burin dir");
    std::fs::write(
        dir.path().join(".burin/environment-profile.json"),
        r#"{
  "schemaVersion": 1,
  "packageManagers": ["pnpm"],
  "runtimes": ["node"],
  "setupCommands": [],
  "testCommands": [],
  "serviceCommands": [
    {
      "id": "node-dev-root",
      "label": "Start Node dev server",
      "command": "pnpm dev",
      "workingDirectory": ".",
      "environment": {},
      "reason": "package.json declares a dev script."
    }
  ],
  "lockFiles": ["pnpm-lock.yaml"],
  "containerRequirements": [],
  "artifactPolicies": [],
  "concurrencyGuards": []
}"#,
    )
    .expect("saved profile");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let commands = run_command(&mut app, &transport, "/env commands service")
        .expect("env commands")
        .expect("notice");
    assert_eq!(
        commands,
        "Environment profile commands (1)\nService\n  node-dev-root - Start Node dev server\n    why: package.json declares a dev script.\n    cwd: .\n    cmd: pnpm dev\n    run: !pnpm dev\nsource: .burin/environment-profile.json"
    );

    let doctor = run_command(&mut app, &transport, "/env profile doctor")
        .expect("env profile doctor")
        .expect("notice");
    assert_eq!(
        doctor,
        "Environment profile doctor\nProfile: .burin/environment-profile.json (exists)\nSource: .burin/environment-profile.json\nCommands: setup 0 runnable / 0 total, test 0 runnable / 0 total, service 1 runnable / 1 total\nPolicies: 0 artifact(s), 0 concurrency guard(s)\nSchema: 1\nValidation: ok"
    );

    // Deriving (no saved profile) requires the harn pipeline; with the binary
    // returning a doctor payload it must fail loudly, not silently fall back to
    // a second native implementation.
    std::fs::remove_file(dir.path().join(".burin/environment-profile.json")).expect("rm profile");
    let derive_error = run_command(&mut app, &transport, "/env profile --write")
        .expect_err("derive with wrong harn payload must error");
    assert_eq!(
        derive_error,
        "derive environment profile: unexpected payload {\"report\":{\"profilePath\":\".burin/environment-profile.json\",\"profileExists\":true,\"source\":\".burin/environment-profile.json\",\"valid\":true,\"schemaVersion\":1,\"setupCommands\":{\"total\":0,\"runnable\":0},\"testCommands\":{\"total\":0,\"runnable\":0},\"serviceCommands\":{\"total\":1,\"runnable\":1},\"artifactPolicies\":0,\"concurrencyGuards\":0,\"issues\":[]}}"
    );
}

#[test]
fn slash_env_sync_commands_are_native() {
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    guard.set("BURIN_HARN_BINARY", "burin-test-harn-must-not-run");
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    std::fs::write(
        dir.path().join("package.json"),
        r#"{"scripts":{"test":"vitest run"}}"#,
    )
    .expect("package json");
    std::fs::write(dir.path().join("pnpm-lock.yaml"), "").expect("lockfile");
    // A saved profile is the manifest's input here, so this test measures the
    // native `/env sync` surface and nothing else. Without one the host derives
    // a profile through the harn `env` pipeline, and the rendered manifest then
    // depends on whether pipeline resolution happened to find a tree — which is
    // how this test used to read 12 paths on the strength of a resolver bug.
    // Deriving artifact-policy rows from a profile is
    // covered at its owning seam by
    // `worktree_sync_manifest::default_manifest_includes_profile_artifact_policies`.
    std::fs::create_dir_all(dir.path().join(".burin")).expect("dot burin");
    std::fs::write(
        dir.path().join(".burin/environment-profile.json"),
        r#"{
  "schemaVersion": 1,
  "setupCommands": [],
  "testCommands": [],
  "serviceCommands": [],
  "lockFiles": ["pnpm-lock.yaml"],
  "containerRequirements": [],
  "artifactPolicies": []
}"#,
    )
    .expect("saved profile");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let doctor = run_command(&mut app, &transport, "/env sync doctor")
        .expect("env sync doctor")
        .expect("notice");
    assert_eq!(
        doctor,
        format!(
            "Worktree sync doctor\nManifest: {} (not written)\nSource: detected project state\nEnabled: yes\nPaths: 12 enabled / 12 total, 0 skipped\nSchema: 1\nValidation: ok\nNext: run /env sync init or /env sync edit to save an editable manifest.",
            dir.path().join(".worktreesync.toml").display()
        )
    );
    assert!(!dir.path().join(".worktreesync.toml").exists());

    let shown = run_command(&mut app, &transport, "/env sync show")
        .expect("env sync show")
        .expect("notice");
    assert_eq!(
        shown,
        format!(
            "Worktree sync manifest: {} (not written)\nEnabled: yes\nPaths: 12 enabled / 12 total, 0 skipped\n  - settings: .burin/settings.json [copy; enabled]\n  - MCP config: .burin/mcp.json [copy; enabled]\n  - environment profile: .burin/environment-profile.json [copy; enabled]\n  - worktree lifecycle: .burin/worktree-lifecycle.toml [copy; enabled]\n  - lessons: .burin/lessons.md [copy; enabled]\n  - onboarding: .burin/onboarding [copy; enabled]\n  - commands: .burin/commands [copy; enabled]\n  - index: .burin/index [copy; enabled]\n  - fingerprint: .burin/fingerprint.md [copy; enabled]\n  - context digests: .burin/context-digests [copy; enabled]\n  - templates: .burin/templates [copy; enabled]\n  - Harn metadata: .harn/metadata [copy; enabled]",
            dir.path().join(".worktreesync.toml").display()
        )
    );
    // `show` is an inspect action on this surface too: it reports the default
    // this project WOULD get without materializing it (bc#7563).
    assert!(!dir.path().join(".worktreesync.toml").exists());

    // The write verb, so the positive direction stays pinned on this surface.
    run_command(&mut app, &transport, "/env sync init")
        .expect("env sync init")
        .expect("notice");
    assert!(dir.path().join(".worktreesync.toml").exists());

    let path = run_command(&mut app, &transport, "/env sync path")
        .expect("env sync path")
        .expect("notice");
    assert_eq!(
        path,
        format!(
            "Worktree sync manifest path: {}\nstatus: exists",
            dir.path().join(".worktreesync.toml").display()
        )
    );
}

#[cfg(unix)]
#[test]
fn slash_env_lifecycle_edit_round_trips_through_external_editor() {
    let _guard = EnvGuard::new(&[
        "EDITOR",
        "VISUAL",
        "BURIN_HARN_BINARY",
        "HARN_BINARY",
        "BURIN_PIPELINE_DIR",
    ]);
    std::env::set_var("BURIN_HARN_BINARY", "burin-test-harn-must-not-run");
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    std::fs::write(dir.path().join("package.json"), "{}").expect("package json");
    std::fs::write(dir.path().join("package-lock.json"), "{}").expect("lockfile");
    let editor = dir.path().join("editor.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &editor,
        r#"cat >> "$1" <<'EOF'

[[teardown_commands]]
id = "custom-clean"
label = "Clean Node cache"
enabled = true
command = "rm -rf node_modules"
working_directory = "."
timeout_seconds = 60
EOF
"#,
    );
    std::env::set_var("EDITOR", &editor);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/env lifecycle edit")
        .expect("env lifecycle edit")
        .expect("notice");

    let lifecycle_path = dir.path().join(".burin/worktree-lifecycle.toml");
    let receipts_path = dir.path().join(".burin/worktree-lifecycle-runs.jsonl");
    assert_eq!(
        notice,
        format!(
            "Edited worktree lifecycle plan: {}\nWorktree lifecycle doctor\nPlan: {} (exists)\nLifecycle: enabled=true, setup_on_create=true, teardown_on_remove=true\nSetup: 1 enabled / 1 total\nTeardown: 2 enabled / 2 total\nReceipts: {} (0 receipt(s))\nLatest setup: none\nLatest teardown: none\nValidation: ok",
            lifecycle_path.display(),
            lifecycle_path.display(),
            receipts_path.display()
        )
    );
    assert!(lifecycle_path.is_file());

    let shown = run_command(&mut app, &transport, "/env lifecycle show")
        .expect("env lifecycle show")
        .expect("notice");
    assert_eq!(
        shown,
        format!(
            "Worktree lifecycle: {}\nenabled=true, setup_on_create=true, teardown_on_remove=true\n\nSetup (1 command)\n  [enabled] Install Node dependencies - npm ci (cwd ., 900s)\n\nTeardown (2 commands)\n  [enabled] Remove node_modules - rm -rf -- node_modules (cwd ., 300s)\n  [enabled] Clean Node cache - rm -rf node_modules (cwd ., 60s)",
            lifecycle_path.display()
        )
    );
}

#[test]
fn slash_env_lifecycle_refresh_requires_force_for_authored_commands() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let root = dir.path();
    let plan = burin_tui_util::worktree_lifecycle::WorktreeLifecyclePlan {
        setup_commands: vec![
            burin_tui_util::worktree_lifecycle::WorktreeLifecycleCommand {
                id: "authored".to_string(),
                label: "Authored setup".to_string(),
                enabled: true,
                command: "./scripts/authored-setup.sh".to_string(),
                working_directory: ".".to_string(),
                environment: std::collections::BTreeMap::new(),
                timeout_seconds: 60,
                reason: None,
            },
        ],
        ..Default::default()
    };
    burin_tui_util::worktree_lifecycle::write_plan(
        root,
        &plan,
        burin_tui_util::worktree_lifecycle::PlanMutation::Materialize,
    )
    .expect("authored plan");
    let path = burin_tui_util::worktree_lifecycle::plan_path(root);
    let before = std::fs::read(&path).expect("authored bytes");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.to_string_lossy().into_owned());

    let error = run_command(&mut app, &transport, "/env lifecycle refresh")
        .expect_err("TUI refresh must fail closed");
    assert!(error.contains("--force"), "{error}");
    assert_eq!(std::fs::read(&path).expect("preserved bytes"), before);

    let notice = run_command(&mut app, &transport, "/env lifecycle refresh --force")
        .expect("forced refresh")
        .expect("notice");
    assert!(notice.starts_with("Replaced worktree lifecycle plan (--force):"));
    assert!(!std::fs::read_to_string(path)
        .expect("refreshed plan")
        .contains("authored-setup"));
}

#[cfg(unix)]
#[test]
fn slash_env_sync_edit_round_trips_through_external_editor() {
    let _guard = EnvGuard::new(&[
        "EDITOR",
        "VISUAL",
        "BURIN_HARN_BINARY",
        "HARN_BINARY",
        "BURIN_PIPELINE_DIR",
    ]);
    std::env::set_var("BURIN_HARN_BINARY", "burin-test-harn-must-not-run");
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let editor = dir.path().join("editor.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &editor,
        r#"cat > "$1" <<'EOF'
schema_version = 1
enabled = true

[[paths]]
path = ".burin/custom-state.json"
label = "custom state"
enabled = true
strategy = "copy"
delete_extraneous = false
reason = "Team-specific local state."
EOF
"#,
    );
    std::env::set_var("EDITOR", &editor);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/env sync edit")
        .expect("env sync edit")
        .expect("notice");

    let manifest_path = dir.path().join(".worktreesync.toml");
    assert_eq!(
        notice,
        format!(
            "Edited worktree sync manifest: {}\nWorktree sync doctor\nManifest: {} (exists)\nSource: .worktreesync.toml\nEnabled: yes\nPaths: 1 enabled / 1 total, 0 skipped\nSchema: 1\nValidation: ok",
            manifest_path.display(),
            manifest_path.display()
        )
    );
    assert!(manifest_path.is_file());

    let shown = run_command(&mut app, &transport, "/env sync show")
        .expect("env sync show")
        .expect("notice");
    assert_eq!(
        shown,
        format!(
            "Worktree sync manifest: {} (exists)\nEnabled: yes\nPaths: 1 enabled / 1 total, 0 skipped\n  - custom state: .burin/custom-state.json [copy; enabled]",
            manifest_path.display()
        )
    );
}

#[cfg(unix)]
#[test]
fn slash_env_profile_edit_round_trips_through_external_editor() {
    let _guard = EnvGuard::new(&[
        "EDITOR",
        "VISUAL",
        "BURIN_HARN_BINARY",
        "HARN_BINARY",
        "BURIN_PIPELINE_DIR",
    ]);
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let fake_harn = fake_env_profile_doctor_harn(dir.path());
    std::env::set_var("BURIN_HARN_BINARY", &fake_harn);
    std::env::set_var("BURIN_PIPELINE_DIR", bundled_pipeline_dir());
    let editor = dir.path().join("editor.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &editor,
        r#"cat > "$1" <<'EOF'
{
  "schemaVersion": 1,
  "packageManagers": [],
  "runtimes": [],
  "setupCommands": [],
  "testCommands": [],
  "serviceCommands": [
    {
      "id": "custom-service",
      "label": "Run stack",
      "command": "make stack",
      "workingDirectory": "ops",
      "environment": {},
      "reason": "Local stack command."
    }
  ],
  "lockFiles": [],
  "containerRequirements": [],
  "artifactPolicies": [],
  "concurrencyGuards": [],
  "mcpConfigPolicy": null
}
EOF
"#,
    );
    std::env::set_var("EDITOR", &editor);

    // Seed a saved profile so this test covers the editor round-trip; Harn still
    // owns the post-edit validation.
    std::fs::create_dir_all(dir.path().join(".burin")).expect("burin dir");
    std::fs::write(
        dir.path().join(".burin/environment-profile.json"),
        r#"{"schemaVersion":1,"packageManagers":[],"runtimes":[],"setupCommands":[],"testCommands":[],"serviceCommands":[],"lockFiles":[],"containerRequirements":[],"artifactPolicies":[],"concurrencyGuards":[]}"#,
    )
    .expect("saved profile");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/env profile edit")
        .expect("env profile edit")
        .expect("notice");

    let profile_path = dir.path().join(".burin/environment-profile.json");
    assert_eq!(
        notice,
        format!(
            "Edited environment profile: {}\nEnvironment profile doctor\nProfile: .burin/environment-profile.json (exists)\nSource: .burin/environment-profile.json\nCommands: setup 0 runnable / 0 total, test 0 runnable / 0 total, service 1 runnable / 1 total\nPolicies: 0 artifact(s), 0 concurrency guard(s)\nSchema: 1\nValidation: ok\n\nEnvironment profile commands (1)\nService\n  custom-service - Run stack\n    why: Local stack command.\n    cwd: ops\n    cmd: make stack\n    run: !cd ops && make stack",
            profile_path.display()
        )
    );

    let path_notice = run_command(&mut app, &transport, "/env profile path")
        .expect("env profile path")
        .expect("notice");
    assert_eq!(
        path_notice,
        format!(
            "Environment profile path: {}\nstatus: exists",
            profile_path.display()
        )
    );
}

#[cfg(unix)]
#[test]
fn slash_env_profile_doctor_renders_pipeline_report() {
    // Profile-doctor validation now lives once in the shared Harn pipeline
    // (`workspace/env.harn doctor`, backed by `lib/host/env-doctor.harn`); the
    // TUI slash command routes through it and renders the returned report.
    // Skip-guarded on the pinned harn binary + bundled pipelines being present.
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    let (binary, pipelines) = match pinned_harn_binary_and_pipelines() {
        Ok(resolved) => resolved,
        Err(reason) => {
            // Zero-skip campaign: emit the shared machine-readable skip marker so
            // CI fails the harn-linked lane on an unexpected skip rather than
            // reporting a false green. See `burin_tui_util::test_skip` and the
            // `Fail on unexpected test skips` gate in `.github/workflows/ci.yml`.
            // CI fetches the pinned binary, so neither reason fires there.
            burin_tui_util::test_skip::emit_test_skip(
                "slash_env_profile_doctor_renders_pipeline_report",
                reason,
            );
            return;
        }
    };
    guard.set("BURIN_HARN_BINARY", &binary);
    guard.set("BURIN_PIPELINE_DIR", &pipelines);

    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let burin_dir = dir.path().join(".burin");
    std::fs::create_dir_all(&burin_dir).expect("burin dir");
    // Parseable but incomplete: the shared validator flags the missing string
    // arrays and command shape.
    std::fs::write(
        burin_dir.join("environment-profile.json"),
        r#"{"schemaVersion":1,"serviceCommands":[{"command":"make stack"}]}"#,
    )
    .expect("profile");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/env profile doctor")
        .expect("env profile doctor")
        .expect("notice");

    assert_eq!(
        notice,
        format!(
            "Environment profile doctor\nProfile: {} (exists)\nSource: .burin/environment-profile.json\nCommands: setup 0 runnable / 0 total, test 0 runnable / 0 total, service 1 runnable / 1 total\nPolicies: 0 artifact(s), 0 concurrency guard(s)\nSchema: 1\nValidation: failed\n  - packageManagers must be an array.\n  - runtimes must be an array.\n  - conventionFiles must be an array.\n  - lockFiles must be an array.\n  - containerRequirements must be an array.\n  - setupCommands must be an array.\n  - testCommands must be an array.\n  - serviceCommands[0].id must be a non-empty string.\n  - serviceCommands[0].label must be a non-empty string.\n  - serviceCommands[0].workingDirectory must be a non-empty string.\n  - serviceCommands[0].reason must be a non-empty string.\n  - serviceCommands[0].environment must be an object.\n  - checkCommands must be an array.\n  - artifactPolicies must be an array.\n  - concurrencyGuards must be an array.",
            burin_dir
                .join("environment-profile.json")
                .canonicalize()
                .expect("canonical profile")
                .display()
        )
    );
}

#[cfg(unix)]
fn bundled_pipeline_dir() -> std::path::PathBuf {
    std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("..")
        .join("Sources/BurinCore/Resources/pipelines")
        .canonicalize()
        .expect("bundled pipeline dir")
}

#[cfg(unix)]
fn fake_env_profile_doctor_harn(dir: &std::path::Path) -> std::path::PathBuf {
    let envelope = json!({
        "schemaVersion": 1,
        "ok": true,
        "data": {
            "report": {
                "profilePath": ".burin/environment-profile.json",
                "profileExists": true,
                "source": ".burin/environment-profile.json",
                "valid": true,
                "schemaVersion": 1,
                "setupCommands": { "total": 0, "runnable": 0 },
                "testCommands": { "total": 0, "runnable": 0 },
                "serviceCommands": { "total": 1, "runnable": 1 },
                "artifactPolicies": 0,
                "concurrencyGuards": 0,
                "issues": [],
            },
        },
        "error": null,
        "warnings": [],
    })
    .to_string();
    let (fake_harn, _args_path, _input_path) = fake_harn_capture_script(dir, &envelope);
    fake_harn
}

#[cfg(unix)]
/// The pinned harn binary and bundled pipelines this test needs, or the reason
/// it cannot have them.
///
/// Discovery uses `harn_driver`; confirmation uses the install owner's released
/// artifact or exact source-revision proof. A candidate's development version
/// can differ from its nearest release tag, so version equality is insufficient.
fn pinned_harn_binary_and_pipelines(
) -> Result<(std::path::PathBuf, std::path::PathBuf), &'static str> {
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("..");
    let pipelines = repo_root.join("Sources/BurinCore/Resources/pipelines");
    if !pipelines.join("mode/auto.harn").exists() {
        return Err("pinned-harn-not-fetched");
    }
    let root = repo_root.to_string_lossy().into_owned();
    let Some(resolved) = burin_tui_util::harn_driver::resolve_harn_binary(&root) else {
        return Err("pinned-harn-not-fetched");
    };
    let confirmed = std::process::Command::new("bash")
        .args([
            "-c",
            "source \"$1/scripts/lib/harn-pin-status.sh\" && harn_pin_matches_launcher \"$1\" \"$2\"",
            "confirm-harn-pin",
        ])
        .arg(&repo_root)
        .arg(&resolved.path)
        .env("BURIN_HARN_ALLOW_VERSION_ONLY_RUNTIME", "0")
        .status()
        .is_ok_and(|status| status.success());
    if !confirmed {
        eprintln!(
            "harn artifact/source pin not confirmed: {}",
            resolved.path.display()
        );
        return Err("harn-pin-unconfirmed");
    }
    Ok((resolved.path, pipelines))
}
