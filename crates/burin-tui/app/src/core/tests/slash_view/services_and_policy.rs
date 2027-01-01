use super::*;

#[test]
fn slash_keys_refuses_inline_secret_set() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    let err = run_command(&mut app, &transport, "/keys set openai sk-test")
        .expect_err("inline secret refused");
    assert_eq!(
        err,
        concat!(
            "Usage: /keys [list|status|get <provider>|delete <provider>|set <provider> ",
            "[--from-env <ENV_VAR>]]. /keys set without --from-env opens hidden entry; ",
            "/keys get copies the stored secret to the clipboard. Inline secret values are refused."
        )
    );
}

#[test]
fn slash_portal_status_reports_health_and_pid_file() {
    let guard = EnvGuard::new(&["BURIN_HOME", "BURIN_PORTAL_URL", "BURIN_PORTAL_ROOT"]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    guard.set("BURIN_HOME", home.path());
    guard.set("BURIN_PORTAL_URL", "http://127.0.0.1:1");
    std::fs::write(home.path().join("portal.pid"), "999999\n").expect("pid");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    let status = run_command(&mut app, &transport, "/portal status")
        .expect("portal status")
        .expect("notice");
    assert_eq!(
        status,
        "Portal: stopped\nURL:    http://127.0.0.1:1\nPID:    999999"
    );
}

#[test]
fn slash_portal_open_reports_missing_source_tree_without_spawning() {
    let guard = EnvGuard::new(&["BURIN_HOME", "BURIN_PORTAL_URL", "BURIN_PORTAL_ROOT"]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    let missing_portal = crate::core::tests::canonical_tempdir().expect("portal");
    guard.set("BURIN_HOME", home.path());
    guard.set("BURIN_PORTAL_URL", "http://127.0.0.1:1");
    guard.set("BURIN_PORTAL_ROOT", missing_portal.path());

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    let notice = run_command(&mut app, &transport, "/portal open")
        .expect("portal open")
        .expect("notice");
    assert_eq!(
        notice,
        "Could not locate the portal source tree. Set BURIN_PORTAL_ROOT to the burin-portal directory."
    );
}

#[test]
fn slash_portal_stop_clears_stale_pid_file() {
    let guard = EnvGuard::new(&["BURIN_HOME", "BURIN_PORTAL_URL", "BURIN_PORTAL_ROOT"]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    guard.set("BURIN_HOME", home.path());
    let pid_path = home.path().join("portal.pid");
    std::fs::write(&pid_path, format!("{}\n", u32::MAX)).expect("pid");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    let notice = run_command(&mut app, &transport, "/portal stop")
        .expect("portal stop")
        .expect("notice");
    assert_eq!(notice, "Portal was not running.");
    assert!(!pid_path.exists());
}

#[cfg(unix)]
#[test]
fn slash_keys_set_reads_secret_from_env_without_argv_leak() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&[
        "BURIN_HARN_BINARY",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_SECRET_KEY",
    ]);
    let fake_harn = temp.path().join("fake-harn.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_harn,
        "printf 'unexpected harn invocation\\n' >&2\n\
         exit 42\n",
    );

    std::env::set_var("BURIN_HARN_BINARY", &fake_harn);
    std::env::set_var("BURIN_SKIP_KEYCHAIN", "1");
    std::env::set_var("BURIN_TEST_SECRET_KEY", "sk-super-secret");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(temp.path().to_string_lossy().into_owned());
    let notice = run_command(
        &mut app,
        &transport,
        "/keys set openai --from-env BURIN_TEST_SECRET_KEY",
    )
    .expect("keys set")
    .expect("notice");
    assert_eq!(notice, "Stored credential for openai");
}

#[test]
fn slash_keys_get_copies_secret_without_rendering_it() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&[
        "BURIN_CREDENTIAL_STORE_PATH",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_TEST_CLIPBOARD_OUTPUT",
        "BURIN_TEST_SECRET_KEY",
    ]);
    let copied_path = install_fake_clipboard(temp.path());
    std::env::set_var(
        "BURIN_CREDENTIAL_STORE_PATH",
        temp.path().join("credentials.json"),
    );
    let secret = "sk-\u{1b}[31msuper-secret";
    std::env::set_var("BURIN_TEST_SECRET_KEY", secret);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(temp.path().to_string_lossy().into_owned());
    run_command(
        &mut app,
        &transport,
        "/keys set openai --from-env BURIN_TEST_SECRET_KEY",
    )
    .expect("keys set")
    .expect("notice");

    let notice = run_command(&mut app, &transport, "/keys get openai")
        .expect("keys get")
        .expect("notice");
    assert_eq!(notice, "Copied credential for openai to clipboard (20 B).");
    let copied = std::fs::read_to_string(copied_path).expect("copied secret");
    assert_eq!(copied, secret);
}

#[test]
fn slash_keys_set_without_from_env_uses_hidden_composer_entry() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    let guard = EnvGuard::new(&["BURIN_CREDENTIAL_STORE_PATH", "BURIN_SKIP_KEYCHAIN"]);
    guard.set(
        "BURIN_CREDENTIAL_STORE_PATH",
        temp.path().join("credentials.json"),
    );

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(temp.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/keys set openai")
        .expect("keys set")
        .expect("notice");
    assert_eq!(
        notice,
        "Enter credential for openai in the composer; input is hidden. Press Enter to store or Esc to cancel."
    );
    assert!(matches!(
        app.pending_credential_entry.as_ref().map(|pending| &pending.target),
        Some(PendingCredentialTarget::Provider { provider }) if provider == "openai"
    ));

    let secret = "sk-hidden-secret";
    app.composer.insert_str(secret);
    submit_prompt(&mut app, &transport).expect("submit hidden credential");
    assert!(app.pending_credential_entry.is_none());
    assert!(app.composer.is_empty());
    let stored_notice = app.notice_text().expect("stored notice");
    assert_eq!(stored_notice, "Stored credential for openai");

    let list = run_command(&mut app, &transport, "/keys list")
        .expect("keys list")
        .expect("notice");
    // The listing names where the key is stored before it names the key: this
    // fixture runs on the file fallback, and a user is entitled to know that.
    assert!(list.starts_with("Storage: "), "{list}");
    assert!(list.ends_with("\n  openai: set"), "{list}");
}

#[test]
fn slash_skill_lists_and_shows_resolved_skill_catalog() {
    let guard = EnvGuard::new(&["HOME", "USERPROFILE"]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    let project = crate::core::tests::canonical_tempdir().expect("project");
    let skill_dir = project
        .path()
        .join(".burin")
        .join("skills")
        .join("zz-test-skill");
    std::fs::create_dir_all(&skill_dir).expect("skill dir");
    std::fs::write(
        skill_dir.join("SKILL.md"),
        "---\ndescription: Project test skill.\n---\n\nRun $ARGUMENTS with the project test skill.",
    )
    .expect("skill");
    guard.set("HOME", home.path());
    guard.set("USERPROFILE", home.path());

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());

    let held = run_command(&mut app, &transport, "/skill list")
        .expect("skill list")
        .expect("notice");
    assert!(!held.contains("zz-test-skill"), "{held}");
    burin_tui_util::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
    let list = run_command(&mut app, &transport, "/skill list")
        .expect("skill list")
        .expect("notice");
    assert!(list.lines().any(|line| line
        == "Use /skill show <id-or-name> to inspect, /skill run <id-or-name> [args...] to invoke, or /skill create <name> to scaffold."));
    assert!(list
        .lines()
        .any(|line| line == "- burin-project:zz-test-skill: Project test skill."));

    let show = run_command(&mut app, &transport, "/skill show zz-test-skill")
        .expect("skill show")
        .expect("notice");
    assert_eq!(
        show,
        format!(
            concat!(
                "Skill: burin-project:zz-test-skill\n",
                "Source: burin-project\n",
                "Path: {}\n",
                "Summary: Project test skill.\n",
                "User-invocable: yes\n",
                "Model invocation: enabled\n\n",
                "---\ndescription: Project test skill.\n---\n\n",
                "Run $ARGUMENTS with the project test skill."
            ),
            skill_dir.join("SKILL.md").display()
        )
    );

    let run = run_command(
        &mut app,
        &transport,
        "/skill run zz-test-skill api carefully",
    )
    .expect("skill run")
    .expect("notice");
    assert_eq!(run, "Submitted skill `burin-project:zz-test-skill`.");
    let frame = req_rx.try_recv().expect("skill run prompt");
    assert_eq!(frame["method"], serde_json::json!("session/prompt"));
    let text = frame["params"]["prompt"][0]["text"]
        .as_str()
        .expect("prompt text");
    assert_eq!(
        text,
        format!(
            concat!(
                "## Loaded skill `zz-test-skill`\n\n",
                "Source: `burin-project:zz-test-skill`\n",
                "Path: `{}`\n\n",
                "Run api carefully with the project test skill.\n\n",
                "## Invocation arguments\n\napi carefully"
            ),
            skill_dir.join("SKILL.md").display()
        )
    );
}

#[test]
fn slash_skill_create_scaffolds_project_skill_and_rejects_collision() {
    let project = crate::core::tests::canonical_tempdir().expect("project");
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());

    let created = run_command(&mut app, &transport, "/skill create release-check")
        .expect("skill create")
        .expect("notice");
    let skill_file = project
        .path()
        .join(".agents")
        .join("skills")
        .join("release-check")
        .join("SKILL.md");
    let canonical_skill_file = skill_file.canonicalize().expect("canonical skill file");
    assert_eq!(
        created,
        format!(
            "Created skill scaffold at {}",
            canonical_skill_file.display()
        )
    );
    let body = std::fs::read_to_string(&skill_file).expect("skill scaffold");
    assert_eq!(
        body,
        concat!(
            "---\nname: release-check\n",
            "description: Describe when to use this skill.\n---\n\n",
            "# release-check\n\n",
            "Describe the workflow, constraints, and examples the agent should follow.\n"
        )
    );

    let collision =
        run_command(&mut app, &transport, "/skill create release-check").expect_err("collision");
    assert_eq!(
        collision,
        format!("Skill already exists at {}", canonical_skill_file.display())
    );
}

#[test]
fn slash_skills_toggles_automatic_skill_injection() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    let _status = run_command(&mut app, &transport, "/skills")
        .expect("skills status")
        .expect("notice");
    assert!(app.host_session_controls.project_skills_enabled());

    let _off = run_command(&mut app, &transport, "/skills off")
        .expect("skills off")
        .expect("notice");
    assert!(!app.host_session_controls.project_skills_enabled());

    let _on = run_command(&mut app, &transport, "/skills enable")
        .expect("skills on")
        .expect("notice");
    assert!(app.host_session_controls.project_skills_enabled());
}

#[test]
fn slash_skills_active_reports_runtime_skill_receipts() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_skills
        .activate("zsh-scripting", 2, Some("Detected zsh".into()));
    app.active_skills
        .scope_tools("zsh-scripting", vec!["run".into(), "edit".into()]);

    let active = run_command(&mut app, &transport, "/skills active")
        .expect("skills active")
        .expect("notice");

    assert_eq!(
        active,
        concat!(
            "Active runtime skills: 1.\n",
            "These are receipts from Harn session updates, not a fresh activation prediction.\n\n",
            "- zsh-scripting (iteration 2)\n",
            "  Reason: Detected zsh\n",
            "  Scoped tools: run, edit"
        )
    );
}

#[test]
fn slash_voice_reports_diagnostics_without_generic_fallback() {
    let _guard = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_TUI_VOICE_ENABLED",
        "OPENAI_API_KEY",
        "PATH",
        "Path",
        "PATHEXT",
    ]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    let project = crate::core::tests::canonical_tempdir().expect("project");
    let bin = crate::core::tests::canonical_tempdir().expect("bin");
    let fake_suffix = if cfg!(windows) { ".EXE" } else { "" };
    std::fs::write(bin.path().join(format!("ffmpeg{fake_suffix}")), "").expect("ffmpeg");
    std::fs::write(bin.path().join(format!("whisper-cli{fake_suffix}")), "").expect("whisper-cli");
    std::fs::write(
        home.path().join("config.json"),
        r#"{ "voice": { "backend": "whispercpp" } }"#,
    )
    .expect("config");
    std::env::set_var("BURIN_HOME", home.path());
    std::env::set_var("BURIN_TUI_CONFIG_DIR", home.path());
    std::env::set_var("BURIN_TUI_VOICE_ENABLED", "1");
    // Own the complete search path. Appending the runner's ambient PATH made
    // this deterministic fixture choose `arecord` on Linux hosts that happened
    // to install it, while developer Macs without it reported `ffmpeg`.
    std::env::set_var("PATH", bin.path());
    std::env::set_var("PATHEXT", ".EXE");
    std::env::remove_var("OPENAI_API_KEY");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(project.path().to_string_lossy());
    assert!(
        std::env::var("OPENAI_API_KEY").is_err(),
        "test setup must not rehydrate OPENAI_API_KEY from project/user dotenv"
    );
    let notice = run_command(&mut app, &transport, "/voice status")
        .expect("voice")
        .expect("notice");

    assert_eq!(
        notice,
        concat!(
            "/voice: backend preference = whispercpp\n",
            "/voice: recorder backend  = ffmpeg\n",
            "/voice: whisper.cpp on PATH = yes (whisper-cli)\n",
            "/voice: OPENAI_API_KEY set  = no"
        )
    );
}

#[cfg(unix)]
#[test]
fn slash_workflows_uses_shared_workflow_supervisor_runner() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    std::fs::write(temp.path().join("harn.toml"), "[project]\n").expect("harn.toml");
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_TEST_HARN_ARGS"]);
    let (fake_harn, args_path) = fake_workflow_harn_script(temp.path());
    guard.set("BURIN_HARN_BINARY", &fake_harn);
    guard.set("BURIN_TEST_HARN_ARGS", &args_path);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(temp.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/workflows list")
        .expect("workflows")
        .expect("notice");

    assert_eq!(
        notice,
        concat!(
            "Workflow supervisor: 1 scheduled, 1 active, 0 blocked, 1 recent run(s).\n",
            "Bindings: 1, DLQ: 0, stranded: 0\n",
            "Placement:\n",
            "- binding binding-1: loop=laptop, verify=cloud:fly, inference=cloud:fireworks\n",
            "- run run-1: loop=customer-node:acme, verify=cloud:fly\n",
            "- queue default: loop=customer-node:edge"
        )
    );

    let argv = std::fs::read_to_string(args_path).expect("captured argv");
    assert_eq!(
        argv,
        concat!(
            "orchestrator inspect --json --config harn.toml --state-dir .harn/orchestrator\n",
            "orchestrator dlq --json --list --config harn.toml --state-dir .harn/orchestrator\n",
            "orchestrator queue --config harn.toml --state-dir .harn/orchestrator ls --json\n"
        )
    );
}

#[cfg(unix)]
#[test]
fn slash_inbox_uses_shared_workflow_supervisor_state() {
    let temp = crate::core::tests::canonical_tempdir().expect("temp dir");
    std::fs::write(temp.path().join("harn.toml"), "[project]\n").expect("harn.toml");
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_TEST_HARN_ARGS"]);
    let (fake_harn, args_path) = fake_workflow_harn_script_with(
        temp.path(),
        r#"{"bindings":[],"recent_dispatches":[{"event_id":"ok-1","trigger_id":"nightly","status":"ok"},{"event_id":"fail-1","trigger_id":"review","kind":"dispatch_failed","error":"approval timed out"},{"event_id":"run-1","trigger_id":"deploy","status":"running"}]}"#,
        r#"{"entries":[{"id":"dlq-1","event_id":"evt-dlq","binding_id":"github-pr","error":"rate limited"}]}"#,
        r#"{"dispatcher":{"stranded_envelopes":[{"event_id":"evt-stranded","trigger_id":"slack-review","received_at":"2026-06-01T12:00:00Z"}]},"worker_queues":[]}"#,
    );
    guard.set("BURIN_HARN_BINARY", &fake_harn);
    guard.set("BURIN_TEST_HARN_ARGS", &args_path);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(temp.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/inbox")
        .expect("inbox")
        .expect("notice");

    assert_eq!(
        notice,
        concat!(
            "Workflow inbox: 4 notification(s) (1 failed, 1 DLQ, 1 catch-up, 1 completed).\n",
            "- [dlq] Workflow event dead-lettered: github-pr (dlq-1)\n",
            "  rate limited\n",
            "- [catchup] Missed workflow trigger: slack-review (evt-stranded)\n",
            "  Received 2026-06-01T12:00:00Z.\n",
            "- [completed] Workflow completed: nightly (ok-1)\n",
            "- [failed] Workflow failed: review (fail-1)\n",
            "  approval timed out\n",
            "Use /workflow supervisor status <id>, /workflow supervisor replay <dlq-id>, ",
            "or /workflow supervisor catchup --apply for actions."
        )
    );

    let argv = std::fs::read_to_string(args_path).expect("captured argv");
    assert_eq!(
        argv,
        concat!(
            "orchestrator inspect --json --config harn.toml --state-dir .harn/orchestrator\n",
            "orchestrator dlq --json --list --config harn.toml --state-dir .harn/orchestrator\n",
            "orchestrator queue --config harn.toml --state-dir .harn/orchestrator ls --json\n"
        )
    );
}

#[test]
fn slash_accessibility_sets_mode_and_persists_config() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let home = crate::core::tests::canonical_tempdir().unwrap();
    let config_path = home.path().join("config.json");
    let mut app = App::new();
    app.settings_config_path = Some(config_path.clone());

    let on = run_command(&mut app, &transport, "/accessibility on")
        .expect("ok")
        .expect("notice");
    assert_eq!(app.accessibility_mode, AccessibilityMode::On);
    assert!(app.accessible);
    assert_eq!(
        on,
        format!(
            "Accessibility mode: on (currently on). Saved to {}.",
            config_path.display()
        )
    );
    assert_eq!(
        burin_tui_render::load_accessibility_config(Some(&config_path)),
        AccessibilityMode::On
    );

    let off = run_command(&mut app, &transport, "/accessibility off")
        .expect("ok")
        .expect("notice");
    assert_eq!(app.accessibility_mode, AccessibilityMode::Off);
    assert!(!app.accessible);
    assert_eq!(
        off,
        format!(
            "Accessibility mode: off (currently off). Saved to {}.",
            config_path.display()
        )
    );
    assert_eq!(
        burin_tui_render::load_accessibility_config(Some(&config_path)),
        AccessibilityMode::Off
    );

    let status = run_command(&mut app, &transport, "/accessibility")
        .expect("ok")
        .expect("notice");
    assert_eq!(status, "Accessibility mode: off (currently off).");
}

#[test]
fn slash_accessibility_keeps_committed_mode_when_persistence_fails() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let home = crate::core::tests::canonical_tempdir().unwrap();
    let config_path = home.path().join("config.json");
    std::fs::write(&config_path, "not json").unwrap();
    let mut app = App::new();
    app.settings_config_path = Some(config_path.clone());
    app.accessibility_mode = AccessibilityMode::Off;
    app.accessible = false;

    let notice = run_command(&mut app, &transport, "/accessibility on")
        .expect("command result")
        .expect("notice");

    assert_eq!(app.accessibility_mode, AccessibilityMode::Off);
    assert!(!app.accessible);
    assert_eq!(
        notice,
        format!(
            "Accessibility mode: off (currently off). Could not save accessibility config: config transaction ValidateRoot failed for {}: expected ident at line 1 column 2.",
            config_path.display()
        )
    );
    assert_eq!(std::fs::read_to_string(config_path).unwrap(), "not json");
}

#[test]
fn slash_overlay_commands_preserve_panel_identity() {
    let _fake_harn_temp = crate::core::tests::canonical_tempdir().expect("fake harn temp");
    let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_PIPELINE_DIR"]);
    #[cfg(unix)]
    {
        let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../..")
            .canonicalize()
            .expect("repo root");
        let (fake_harn, _args_path, _input_path) = fake_harn_capture_script(
            _fake_harn_temp.path(),
            r#"{"schemaVersion":1,"ok":true,"data":{"ok":true},"error":null,"warnings":[]}"#,
        );
        guard.set("BURIN_HARN_BINARY", &fake_harn);
        guard.set(
            "BURIN_PIPELINE_DIR",
            repo_root.join("Sources/BurinCore/Resources/pipelines"),
        );
    }

    let cases = [
        ("/timeline", Overlay::Timeline),
        ("/changelog", Overlay::Changelog),
        ("/stats", Overlay::Stats),
        ("/subagents", Overlay::Subagents),
        ("/channels", Overlay::Channels),
        ("/prompts", Overlay::Prompts),
        ("/skill-catalog", Overlay::SkillCatalog),
        ("/debug status", Overlay::Debug),
        ("/feedback", Overlay::FeedbackModal),
    ];
    let (transport, _req_rx) = ChannelTransport::for_test();
    for (command, overlay) in cases {
        let mut app = App::new();
        run_command(&mut app, &transport, command).expect("ok");
        assert_eq!(app.ui.overlay(), overlay, "command {command}");
        assert!(
            app.picker.is_none(),
            "command {command} should not reuse a picker"
        );
    }
}

#[test]
fn slash_picker_overlay_commands_keep_picker_state_distinct() {
    let cases = [
        ("/model", Overlay::ModelPicker),
        ("/sessions", Overlay::SessionsPicker),
    ];
    let (transport, _req_rx) = ChannelTransport::for_test();
    for (command, overlay) in cases {
        let mut app = App::new();
        run_command(&mut app, &transport, command).expect("ok");
        assert_eq!(app.ui.overlay(), overlay, "command {command}");
        assert!(
            app.picker.is_some() || app.model_picker.is_some(),
            "command {command} should seed an interactive picker"
        );
    }
}

#[test]
fn slash_status_commands_remain_notice_backed_without_overlay() {
    let _guard = EnvGuard::new(&["BURIN_HOME", "BURIN_PORTAL_URL", "BURIN_SKIP_KEYCHAIN"]);
    std::env::set_var("BURIN_SKIP_KEYCHAIN", "1");
    let home = crate::core::tests::canonical_tempdir().expect("home");
    std::env::set_var("BURIN_HOME", home.path());
    std::env::set_var("BURIN_PORTAL_URL", "http://127.0.0.1:1");
    let cases = [(
        "/portal status",
        "Portal: stopped\nURL:    http://127.0.0.1:1",
    )];
    let (transport, _req_rx) = ChannelTransport::for_test();

    for (command, expected_notice) in cases {
        let mut app = App::new();
        let notice = run_command(&mut app, &transport, command)
            .expect("status command")
            .expect("notice");
        assert_eq!(app.ui.overlay(), Overlay::None, "command {command}");
        assert_eq!(notice, expected_notice, "command {command}");
    }
}

#[test]
fn slash_clear_empties_transcript_and_tool_calls() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.timeline.append_message(MessageRole::User, "hi");
    app.timeline.begin_tool_call("t1", "read");
    run_command(&mut app, &transport, "/clear").expect("ok");
    assert_eq!(app.timeline.message_count(), 0);
    assert!(app.timeline.tool_calls().next().is_none());
    assert!(app.timeline.iter().any(|item| {
        matches!(
            &item.kind,
            TimelineKind::Notice(notice) if notice.text == "Conversation cleared."
        )
    }));
}

#[test]
fn slash_quit_sets_should_quit() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    run_command(&mut app, &transport, "/quit").expect("ok");
    assert!(app.should_quit);
}

/// `/report` seeds the form from its arguments; a refused save keeps the form
/// open, and Esc leaves without writing a report.
#[test]
fn slash_report_refuses_locally_and_cancels_without_saving() {
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    guard.set("BURIN_HOME", home.path());
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let mut key = |app: &mut App, code: KeyCode| {
        let action = resolve_key(app, &mut resolver, press(code));
        apply_action(app, &transport, action).expect("key applies");
    };

    run_command(&mut app, &transport, "/report the diff view froze").expect("ok");
    assert_eq!(app.ui.overlay(), Overlay::SupportReport);
    assert_eq!(
        app.overlay_data.support_report.message,
        "the diff view froze"
    );

    key(&mut app, KeyCode::Tab);
    for c in "nope".chars() {
        key(&mut app, KeyCode::Char(c));
    }
    key(&mut app, KeyCode::Enter);
    assert_eq!(app.ui.overlay(), Overlay::SupportReport);
    assert_eq!(
        app.overlay_data.support_report.error.as_deref(),
        Some("Enter a valid reply email, or leave it blank.")
    );

    key(&mut app, KeyCode::Esc);
    assert_eq!(app.ui.overlay(), Overlay::None);
    assert!(!home.path().join("support-reports").exists());
}

/// Enter on a valid `/report` form writes the envelope under the Burin home
/// and tells the person where it is; nothing leaves the machine.
#[test]
fn slash_report_saves_the_report_locally_and_names_the_path() {
    let guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().expect("home");
    guard.set("BURIN_HOME", home.path());
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    run_command(&mut app, &transport, "/report the diff view froze").expect("ok");
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Enter));
    apply_action(&mut app, &transport, action).expect("key applies");

    assert_eq!(app.ui.overlay(), Overlay::None);
    let saved: Vec<_> = std::fs::read_dir(home.path().join("support-reports"))
        .expect("reports dir")
        .map(|entry| entry.expect("entry").path())
        .collect();
    assert_eq!(saved.len(), 1, "{saved:?}");
    let report = std::fs::read_to_string(&saved[0]).expect("report");
    assert!(report.contains("the diff view froze"), "{report}");
    let notice = app.notice_text().expect("notice");
    assert!(notice.contains(&saved[0].display().to_string()), "{notice}");
}

#[test]
fn slash_feedback_without_args_opens_feedback_overlay() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());

    assert!(run_command(&mut app, &transport, "/feedback")
        .expect("ok")
        .is_none());

    assert_eq!(app.ui.overlay(), Overlay::FeedbackModal);
    assert_eq!(
        app.overlay_data.feedback.session_id.as_deref(),
        Some("sess-1")
    );
    assert_eq!(
        app.overlay_data.feedback.path.as_ref().expect("path"),
        &dir.path()
            .join(".burin")
            .join("conversations")
            .join("sess-1.feedback.jsonl")
    );
}

#[test]
fn slash_feedback_and_ratings_append_portal_compatible_jsonl() {
    // This test verifies the persisted JSONL schema with two rapid entries;
    // relax the wall-clock feedback rate limit so the second write is not
    // blocked. EnvGuard serializes against other env-mutating tests.
    let guard = EnvGuard::new(&["BURIN_FEEDBACK_MIN_INTERVAL_SECS"]);
    guard.set("BURIN_FEEDBACK_MIN_INTERVAL_SECS", "0");
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());

    let note = run_command(&mut app, &transport, "/feedback note useful")
        .expect("ok")
        .expect("notice");
    let good = run_command(&mut app, &transport, "/good looks right")
        .expect("ok")
        .expect("notice");

    let path = dir
        .path()
        .join(".burin")
        .join("conversations")
        .join("sess-1.feedback.jsonl");
    let raw = std::fs::read_to_string(path).expect("feedback file");
    let entries = raw
        .lines()
        .map(|line| serde_json::from_str::<Value>(line).expect("json line"))
        .collect::<Vec<_>>();

    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0]["source"], json!("tui"));
    assert_eq!(entries[0]["kind"], json!("note"));
    assert_eq!(entries[0]["text"], json!("note useful"));
    assert_eq!(entries[1]["kind"], json!("good"));
    assert_eq!(entries[1]["text"], json!("looks right"));

    // bc#8754: each note leaves a numbered, timed row with its text, read off
    // the entry that was actually written.
    let minute = |entry: &Value| entry["ts"].as_str().expect("ts")[11..16].to_string();
    assert_eq!(
        note,
        format!(
            "Feedback 1 recorded at {} UTC: note useful",
            minute(&entries[0])
        )
    );
    assert_eq!(
        good,
        format!(
            "Feedback 2 (good) recorded at {} UTC: looks right",
            minute(&entries[1])
        )
    );
    let rows: Vec<String> = app
        .timeline
        .items()
        .iter()
        .filter_map(|item| match &item.kind {
            TimelineKind::Notice(notice) => Some(notice.text.clone()),
            _ => None,
        })
        .collect();
    assert!(
        rows.contains(&note),
        "the transcript carries note 1: {rows:?}"
    );
    assert!(
        rows.contains(&good),
        "the transcript carries note 2: {rows:?}"
    );
}

#[test]
fn slash_permissions_adds_lists_and_explains_shared_policy_rules() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let user_policy = dir.path().join("user-permission-policy.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_PERMISSION_POLICY_USER_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_PERMISSION_POLICY_USER_PATH", &user_policy);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let added = run_command(
        &mut app,
        &transport,
        "/permissions add allow --id allow-read-src --tool read --path src/** --reason trusted",
    )
    .expect("add")
    .expect("notice");
    assert_eq!(added, "Added user permission rule allow-read-src.");
    assert!(user_policy.exists(), "user policy should be written");

    let listed = run_command(&mut app, &transport, "/permissions list --layer user")
        .expect("list")
        .expect("notice");
    assert_eq!(
        listed,
        "allow-read-src: allow tool=read, path=src/** - trusted"
    );

    let explained = run_command(
        &mut app,
        &transport,
        "/permissions explain --tool read --path src/main.rs --side-effect read_only",
    )
    .expect("explain")
    .expect("notice");
    // The explicit user rule outranks the mode default. The diagnostic still
    // names the gates it cannot run rather than predicting a live tool result.
    let mut lines = explained.lines();
    assert_eq!(lines.next(), Some("Permission decision: allow - trusted"));
    let coverage = lines.next().expect("gate coverage line");
    assert!(
        coverage.starts_with("Checked here: approval_policy.")
            && coverage.contains("does not speak for them"),
        "{coverage}"
    );
    assert_eq!(lines.next(), None);
}

/// bc#6540, through the real Harn evaluator: a request assembled from flags
/// carries no side effect, so every side-effect matched rule in the effective
/// policy — here the built-in untrusted-workspace deny — cannot match, and the
/// answer this prints is not the one a real tool call gets. Before this, the
/// only output was the bare `allow` line, with nothing saying a rule had been
/// skipped.
///
/// The second half is the control that stops the warning from being
/// unconditional: supply the side effect and the blind spot is gone. That it
/// also flips the decision to `deny` is the disagreement the ticket reported.
#[test]
fn slash_permissions_explain_names_the_rules_it_could_not_evaluate() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let user_policy = dir.path().join("user-permission-policy.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_PERMISSION_POLICY_USER_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_PERMISSION_POLICY_USER_PATH", &user_policy);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    run_command(
        &mut app,
        &transport,
        "/permissions add allow --id allow-notes --tool notes_write --reason edits-here",
    )
    .expect("add")
    .expect("notice");

    // `notes_write` stands for a tool Burin does not declare (an MCP tool), so
    // the request carries no side effect.
    let blind = run_command(
        &mut app,
        &transport,
        "/permissions explain --tool notes_write --path a.txt",
    )
    .expect("explain")
    .expect("notice");
    // The explicit user rule wins, but the missing side effect prevents
    // evaluation of the workspace guard. Supplying it below must expose the deny.
    assert_eq!(
        blind,
        "Permission decision (incomplete): allow - edits-here\n\
         This request carries no side effect, so 3 rules that match on one were not evaluated:\n  \
         workspace-untrusted-read-only  deny  \
         side_effect=workspace_write|process_exec|network_read|network|desktop_control — Workspace is \
         untrusted; trust this folder before writes, commands, network access, or desktop \
         control.\n  \
         mode-auto-edit-workspace-edits  allow side_effect=read_only|workspace_write — Approval \
         mode reads and edits this workspace without asking.\n  \
         mode-auto-edit-side-effects  ask   side_effect=process_exec|network_read|network|desktop_control — \
         Approval mode edits this workspace without asking, and asks before commands, network \
         access, and desktop control.\n\
         A real tool call carries its declared side effect, so the answer above can differ from \
         what runs. Re-run with --side-effect \
         <desktop_control|network|network_read|process_exec|read_only|workspace_write> to include these rules.\n\
         Checked here: approval_policy. A live call is also screened by command_policy, \
         published_history, destructive_command, credential_exfil, egress_policy, \
         sandbox, which this command cannot run, so the decision above does not speak for them."
    );

    let complete = run_command(
        &mut app,
        &transport,
        "/permissions explain --tool notes_write --path a.txt --side-effect workspace_write",
    )
    .expect("explain")
    .expect("notice");
    let untrusted_deny = "Permission decision: deny - Workspace is untrusted; trust this folder \
         before writes, commands, network access, or desktop control.";
    assert_eq!(complete, untrusted_deny);

    // A Burin tool carries the side effect it declares, as its live call does,
    // so `edit` with no flag is already the complete answer (bc#9380).
    let declared = run_command(
        &mut app,
        &transport,
        "/permissions explain --tool edit --path a.txt",
    )
    .expect("explain")
    .expect("notice");
    assert_eq!(declared, untrusted_deny);
}

/// bc#6486: the untrusted-workspace denial tells the user to trust the folder,
/// so the interactive surface has to be able to. `/permissions` dispatches to
/// the same action table as `burin headless permissions`, and this asserts that
/// rather than assuming it — a `trust` action reachable only from the CLI would
/// leave a TUI user reading an instruction they cannot follow.
#[test]
fn slash_permissions_trust_lifts_the_untrusted_workspace_guard() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let trust_ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &trust_ledger);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let before = run_command(&mut app, &transport, "/permissions list")
        .expect("list")
        .expect("notice");
    assert!(
        before.contains("Workspace is untrusted"),
        "a fresh folder must start untrusted, or this test proves nothing: {before}"
    );

    run_command(&mut app, &transport, "/permissions trust").expect("trust");

    let after = run_command(&mut app, &transport, "/permissions list")
        .expect("list")
        .expect("notice");
    assert!(
        !after.contains("Workspace is untrusted"),
        "trusting the folder must clear the guard: {after}"
    );

    run_command(&mut app, &transport, "/permissions trust --revoke").expect("revoke");

    let revoked = run_command(&mut app, &transport, "/permissions list")
        .expect("list")
        .expect("notice");
    assert!(
        revoked.contains("Workspace is untrusted"),
        "revoking must put the guard back: {revoked}"
    );
}

/// The denial an untrusted workspace produces tells the user to "trust this
/// folder" and names no way to do it. `/permissions trust` existed, but nothing
/// in the denial, the stop, or the command list pointed at it. `/trust` is that
/// mechanism said in the words the denial uses.
///
/// The notices are asserted whole, and against the rebuilt effective policy on
/// each side, so a `/trust` that wrote the ledger without changing the decision
/// the agent runs under would fail here rather than report success.
#[test]
fn slash_trust_grants_and_revokes_workspace_trust_in_plain_words() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let trust_ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &trust_ledger);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let root = dir.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(root.clone());

    let status = run_command(&mut app, &transport, "/trust status")
        .expect("status")
        .expect("notice");
    assert_eq!(
        status,
        format!(
            "{root} is read-only. Until you trust it, Burin can read and search it, but doesn't map the project, run anything from it or take instructions from it. Its .env, model settings and skills are not used. Run /trust to change that."
        ),
        "a fresh folder must start untrusted, or the grant below proves nothing"
    );

    let granted = run_command(&mut app, &transport, "/trust")
        .expect("trust")
        .expect("notice");
    assert_eq!(
        granted,
        format!("{root} is trusted — the agent can edit files and run commands here.")
    );
    let listed = run_command(&mut app, &transport, "/permissions list")
        .expect("list")
        .expect("notice");
    assert!(
        !listed.contains("Workspace is untrusted"),
        "/trust must clear the guard in the effective policy, not only in its own report: {listed}"
    );

    let revoked = run_command(&mut app, &transport, "/trust revoke")
        .expect("revoke")
        .expect("notice");
    assert!(revoked.contains("is read-only"), "{revoked}");

    let usage = run_command(&mut app, &transport, "/trust sideways").expect_err("bad action");
    assert_eq!(
        usage,
        "/trust does not take sideways. Usage: /trust [status|revoke|forget]"
    );
}

#[test]
fn slash_approvals_lists_and_revokes_shared_policy_rules() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let user_policy = dir.path().join("user-permission-policy.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_PERMISSION_POLICY_USER_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_PERMISSION_POLICY_USER_PATH", &user_policy);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    run_command(
        &mut app,
        &transport,
        "/permissions add allow --id allow-run-test --tool run --command \"cargo test\"",
    )
    .expect("add");

    let _listed = run_command(&mut app, &transport, "/approvals list")
        .expect("list")
        .expect("notice");
    let policy: Value = serde_json::from_str(
        &std::fs::read_to_string(&user_policy).expect("saved user permission policy"),
    )
    .expect("permission policy json");
    assert_eq!(policy["rules"][0]["id"], "allow-run-test");
    assert_eq!(policy["rules"][0]["action"], "allow");
    assert_eq!(policy["rules"][0]["match"]["tool"], "run");
    assert_eq!(policy["rules"][0]["match"]["command"], "cargo test");

    let revoked = run_command(&mut app, &transport, "/approvals revoke allow-run-test")
        .expect("revoke")
        .expect("notice");
    // The app reports the canonical project root (macOS temp dirs live under /private).
    let workspace_policy = dir
        .path()
        .canonicalize()
        .unwrap()
        .join(".burin/permission-policy.json");
    assert_eq!(
        revoked,
        format!(
            concat!(
                "Revoked allow-run-test (user). Next matching tool call will prompt again.\n",
                "No remembered approvals.\n",
                "Workspace policy: {}\n",
                "User policy:      {}\n",
                "(delete a file or run /approvals revoke <id> to clear remembered approvals)"
            ),
            workspace_policy.display(),
            user_policy.display()
        )
    );

    let listed_after = run_command(&mut app, &transport, "/approvals list")
        .expect("list")
        .expect("notice");
    assert_eq!(
        listed_after,
        format!(
            concat!(
                "No remembered approvals.\n",
                "Workspace policy: {}\n",
                "User policy:      {}\n",
                "(delete a file or run /approvals revoke <id> to clear remembered approvals)"
            ),
            workspace_policy.display(),
            user_policy.display()
        )
    );
}
