use burin_tui_util::{local_llama_server, localization, worktree_lifecycle};
use std::process::Command;

#[test]
fn localized_command_display_preserves_canonical_data() {
    if std::env::var_os("BURIN_DISPLAY_CHILD").is_some() {
        check_display();
        return;
    }
    let project = tempfile::tempdir().unwrap();
    let mut canonical_text = None;
    for language in [
        "en", "es", "fr", "de", "pt-BR", "it", "ja", "ko", "zh-Hans", "ru",
    ] {
        let home = tempfile::tempdir().unwrap();
        let canonical_output = home.path().join("canonical-plan.json");
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "localized_command_display_preserves_canonical_data",
                "--nocapture",
            ])
            .env("BURIN_DISPLAY_CHILD", language)
            .env("RUST_TEST_THREADS", "1")
            .env("BURIN_LOCALE", language)
            .env("BURIN_HOME", home.path())
            .env("BURIN_DISPLAY_CANONICAL_PROJECT", project.path())
            .env("BURIN_DISPLAY_CANONICAL_OUTPUT", &canonical_output)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{language}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains(
            "DISPLAY_REACHED judge=12 launcher=8 lifecycle=6 canonical_json=true counts=1,2"
        ));
        let text: String = serde_json::from_str(
            &burin_tui_durable_file::read_to_string(&canonical_output)
                .expect("child emitted a typed canonical plan record"),
        )
        .unwrap();
        assert!(text.contains("Worktree lifecycle:"));
        assert!(text.contains("enabled=true, setup_on_create=true, teardown_on_remove=true"));
        assert!(text.contains("RAW_LABEL {label}%"));
        if let Some(english) = &canonical_text {
            assert_eq!(
                &text, english,
                "{language}: full canonical text changed with locale"
            );
        } else {
            canonical_text = Some(text);
        }
    }
}

fn check_display() {
    assert_eq!(
        localization::locale(),
        localization::Locale::from_identifier(&std::env::var("BURIN_DISPLAY_CHILD").unwrap())
    );
    let root = tempfile::tempdir().unwrap();
    for reachable in [false, true] {
        for launcher_exists in [false, true] {
            for auto_start_enabled in [false, true] {
                let status = local_llama_server::LlamaServerStatus {
                    reachable,
                    launcher_exists,
                    auto_start_enabled,
                    base_url: "http://raw.invalid:42/{endpoint}%".into(),
                    launcher_path: root.path().join("raw-{launcher}%"),
                };
                let rendered = local_llama_server::render_status(&status);
                assert!(rendered.contains(localization::translate(if reachable {
                    "llama-server: reachable"
                } else {
                    "llama-server: not reachable"
                })));
                let path = status.launcher_path.display();
                let launcher = if launcher_exists {
                    burin_tui_util::localized_format!("Launcher: {path}", path = path)
                } else {
                    burin_tui_util::localized_format!("Launcher: {path} (missing)", path = path)
                };
                assert!(rendered.contains(&launcher));
                assert!(rendered.contains("http://raw.invalid:42/{endpoint}%"));
                assert!(rendered.contains("BURIN_AUTO_START_LLAMACPP"));
            }
        }
    }
    let mut plan = worktree_lifecycle::WorktreeLifecyclePlan::default();
    plan.setup_commands
        .push(worktree_lifecycle::WorktreeLifecycleCommand {
            id: "raw-id".into(),
            label: "RAW_LABEL {label}%".into(),
            enabled: true,
            command: "echo RAW_COMMAND {arg}%".into(),
            working_directory: ".".into(),
            environment: Default::default(),
            timeout_seconds: 42,
            reason: None,
        });
    worktree_lifecycle::write_plan(
        root.path(),
        &plan,
        worktree_lifecycle::PlanMutation::Materialize,
    )
    .unwrap();
    let display =
        worktree_lifecycle::run_worktree_lifecycle_command(root.path(), &strings(&["show"]))
            .unwrap();
    assert!(display.contains(&burin_tui_util::localized_format!(
        "{title} ({} command)",
        1,
        title = localization::translate("Setup")
    )));
    assert!(display.contains(&burin_tui_util::localized_format!(
        "  [enabled] {label} - {command} (cwd {directory}, {timeout}s)",
        label = "RAW_LABEL {label}%",
        command = "echo RAW_COMMAND {arg}%",
        directory = ".",
        timeout = 42
    )));
    assert!(display.contains(localization::translate("  none")));
    assert!(display.contains(&burin_tui_util::localized_format!(
        "{title} ({} commands)",
        0,
        title = localization::translate("Teardown")
    )));
    let json =
        worktree_lifecycle::run_worktree_lifecycle_command_value(root.path(), &strings(&["show"]))
            .unwrap();
    assert_eq!(json["kind"], "env.lifecycle");
    assert_eq!(json["plan"], serde_json::to_value(&plan).unwrap());
    let canonical = json["text"].as_str().unwrap();
    assert!(canonical.contains("Setup (1 command(s))"));
    assert!(canonical.contains("  [on] RAW_LABEL {label}% - echo RAW_COMMAND {arg}% (cwd ., 42s)"));
    assert!(canonical.contains("Teardown (0 command(s))\n  none"));
    assert_eq!(worktree_lifecycle::load_plan(root.path()).unwrap(), plan);

    let mut two_commands = plan.clone();
    let mut second = plan.setup_commands[0].clone();
    second.id = "raw-id-2".into();
    second.label = "RAW_SECOND {label}%".into();
    second.command = "echo RAW_SECOND {arg}%".into();
    two_commands.setup_commands.push(second);
    worktree_lifecycle::write_plan(
        root.path(),
        &two_commands,
        worktree_lifecycle::PlanMutation::Materialize,
    )
    .unwrap();
    let plural_display =
        worktree_lifecycle::run_worktree_lifecycle_command(root.path(), &strings(&["show"]))
            .unwrap();
    assert!(plural_display.contains(&burin_tui_util::localized_format!(
        "{title} ({} commands)",
        2,
        title = localization::translate("Setup")
    )));
    assert!(plural_display.contains("RAW_SECOND {label}% - echo RAW_SECOND {arg}%"));
    let plural_json =
        worktree_lifecycle::run_worktree_lifecycle_command_value(root.path(), &strings(&["show"]))
            .unwrap();
    assert_eq!(
        plural_json["plan"],
        serde_json::to_value(&two_commands).unwrap()
    );
    let plural_canonical = plural_json["text"].as_str().unwrap();
    assert!(plural_canonical.contains("Setup (2 command(s))"));
    assert!(plural_canonical.contains("  [on] RAW_SECOND {label}% - echo RAW_SECOND {arg}%"));
    assert_eq!(
        worktree_lifecycle::load_plan(root.path()).unwrap(),
        two_commands
    );
    let canonical_root =
        std::path::PathBuf::from(std::env::var_os("BURIN_DISPLAY_CANONICAL_PROJECT").unwrap());
    worktree_lifecycle::write_plan(
        &canonical_root,
        &plan,
        worktree_lifecycle::PlanMutation::Materialize,
    )
    .unwrap();
    let canonical = worktree_lifecycle::run_worktree_lifecycle_command_value(
        &canonical_root,
        &strings(&["show"]),
    )
    .unwrap();
    assert_eq!(canonical["kind"], "env.lifecycle");
    assert_eq!(canonical["action"], "show");
    assert_eq!(canonical["plan"], serde_json::to_value(&plan).unwrap());
    let canonical_output =
        std::path::PathBuf::from(std::env::var_os("BURIN_DISPLAY_CANONICAL_OUTPUT").unwrap());
    burin_tui_durable_file::replace_private_json(&canonical_output, &canonical["text"]).unwrap();
    let fresh = tempfile::tempdir().unwrap();
    let path = worktree_lifecycle::plan_path(fresh.path());
    let created =
        worktree_lifecycle::run_worktree_lifecycle_command(fresh.path(), &strings(&["init"]))
            .unwrap();
    assert!(created.starts_with(&burin_tui_util::localized_format!(
        "Worktree lifecycle plan created: {path}\n\n{plan}",
        path = path.display(),
        plan = ""
    )));
    let existing =
        worktree_lifecycle::run_worktree_lifecycle_command(fresh.path(), &strings(&["init"]))
            .unwrap();
    assert!(existing.starts_with(&burin_tui_util::localized_format!(
        "Worktree lifecycle plan already exists: {path}\n\n{plan}",
        path = path.display(),
        plan = ""
    )));
    let refreshed =
        worktree_lifecycle::run_worktree_lifecycle_command(fresh.path(), &strings(&["refresh"]))
            .unwrap();
    assert!(refreshed.starts_with(&burin_tui_util::localized_format!(
        "Refreshed worktree lifecycle plan: {path}\n\n{plan}",
        path = path.display(),
        plan = ""
    )));
    let replaced = worktree_lifecycle::run_worktree_lifecycle_command(
        fresh.path(),
        &strings(&["refresh", "--force"]),
    )
    .unwrap();
    assert!(replaced.starts_with(&burin_tui_util::localized_format!(
        "Replaced worktree lifecycle plan (--force): {path}\n\n{plan}",
        path = path.display(),
        plan = ""
    )));
    let empty = burin_tui_util::connectors::spawn_setup_process(root.path().to_str().unwrap(), &[])
        .err()
        .unwrap();
    assert_eq!(
        empty,
        localization::translate("This service does not provide an interactive setup flow.")
    );
    let unsafe_command = burin_tui_util::connectors::spawn_setup_process(
        root.path().to_str().unwrap(),
        &strings(&["raw-command", "{raw}%"]),
    )
    .err()
    .unwrap();
    assert_eq!(
        unsafe_command,
        localization::translate("The service returned an unsafe setup command.")
    );
    assert!(
        local_llama_server::unreachable_message("RAW_URL", "RAW_MODEL")
            .starts_with("A connection probe to llama-server at RAW_URL failed")
    );
    println!("DISPLAY_REACHED judge=12 launcher=8 lifecycle=6 canonical_json=true counts=1,2");
}

fn strings(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| value.to_string()).collect()
}
