use burin_tui_app::{commands::AppCommandContext, core::App};
use burin_tui_commands::{dispatch::dispatch_with_flags, parse::parse};
use burin_tui_engine::ChannelTransport;
use burin_tui_external_actions::{Ledger, RecordRequest};
use burin_tui_util::{
    feature_flags::{FeatureFlags, LaunchSurface},
    localization, worktree_lifecycle,
};
use serde_json::json;
use std::process::Command;

#[test]
fn localized_residual_display_reaches_real_dispatch() {
    if std::env::var_os("BURIN_RESIDUAL_DISPATCH_CHILD").is_some() {
        check_dispatch();
        return;
    }
    for language in [
        "en", "es", "fr", "de", "pt-BR", "it", "ja", "ko", "zh-Hans", "ru",
    ] {
        let home = tempfile::tempdir().unwrap();
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "localized_residual_display_reaches_real_dispatch",
                "--nocapture",
            ])
            .env("BURIN_RESIDUAL_DISPATCH_CHILD", language)
            .env("BURIN_LOCALE", language)
            .env("BURIN_HOME", home.path().join("home"))
            .env("XDG_CONFIG_HOME", home.path().join("xdg"))
            .env("LLAMACPP_BASE_URL", "http://127.0.0.1:1")
            .env("BURIN_PORTAL_URL", "http://127.0.0.1:1")
            .env(
                "BURIN_LLAMA_SERVER_LAUNCHER",
                home.path().join("RAW_{launcher}%"),
            )
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{language}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout).contains(
            "RESIDUAL_DISPATCH_REACHED commands=7 activity_variants=4 raw_data=true language=true"
        ));
    }
}

fn check_dispatch() {
    assert_eq!(
        localization::locale(),
        localization::Locale::from_identifier(
            &std::env::var("BURIN_RESIDUAL_DISPATCH_CHILD").unwrap()
        )
    );
    let root = tempfile::tempdir().unwrap();
    let mut plan = worktree_lifecycle::WorktreeLifecyclePlan::default();
    plan.setup_commands
        .push(worktree_lifecycle::WorktreeLifecycleCommand {
            id: "raw-command-id".into(),
            label: "RAW_LABEL {label}%".into(),
            enabled: false,
            command: "echo RAW_ARG {argument}%".into(),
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
    let ledger = Ledger::open(localization_home().join("external-actions.sqlite")).unwrap();
    for (index, (attempted, adapter)) in [
        (true, Some("RAW_ADAPTER {adapter}%")),
        (false, Some("RAW_ADAPTER {adapter}%")),
        (true, None),
        (false, None),
    ]
    .into_iter()
    .enumerate()
    {
        let request: RecordRequest = serde_json::from_value(json!({"activity": {
            "schema": "harn.external_action_activity.v1", "kind": "external_action",
            "id": format!("raw-activity-{index}"), "action_id": format!("raw-action-{index}"),
            "intent_fingerprint": format!("sha256:{index}"), "provider": "raw-provider",
            "capability": "raw.capability", "operation": "raw.operation", "environment": "test",
            "summary": "RAW_SUMMARY {summary}%", "status": "confirmed", "updated_at_ms": index + 1,
            "requester": {"actor": {"kind": "user", "id": "raw-person"}},
            "policy_evaluations": [], "dispatch": {"attempted": attempted, "adapter_id": adapter},
            "reconciliation": {"attempted": attempted, "status": "not_needed"}
        }}))
        .unwrap();
        ledger.record(&request.activity).unwrap();
    }
    let before = serde_json::to_value(ledger.list(20).unwrap()).unwrap();
    let flags_path = root.path().join("flags.json");
    let enabled: serde_json::Map<String, serde_json::Value> = LaunchSurface::ALL
        .iter()
        .map(|surface| (surface.flag_key().to_owned(), true.into()))
        .collect();
    std::fs::write(&flags_path, serde_json::to_vec(&enabled).unwrap()).unwrap();
    let flags = FeatureFlags::with_paths(root.path().join("absent-cache"), flags_path);
    let (transport, _requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    let mut execute = |command: &str| {
        dispatch_with_flags(
            &mut AppCommandContext::new(&mut app, &transport),
            &parse(command).unwrap(),
            &flags,
        )
    };
    let language = execute("/language ru").unwrap().unwrap();
    assert!(language.contains("ru"));
    assert_eq!(
        burin_tui_util::session_config::load()
            .conversation_language
            .as_deref(),
        Some("ru")
    );
    let launcher = execute("/llama-server status").unwrap().unwrap();
    assert!(launcher.contains(localization::translate("llama-server: not reachable")));
    assert!(launcher.contains("RAW_{launcher}%"));
    let portal = execute("/portal status").unwrap().unwrap();
    assert!(portal.contains(localization::translate("Portal: stopped")));
    assert!(portal.contains("http://127.0.0.1:1"));
    let lifecycle = execute("/env lifecycle show").unwrap().unwrap();
    assert!(lifecycle.contains(&burin_tui_util::localized_format!(
        "  [disabled] {label} - {command} (cwd {directory}, {timeout}s)",
        label = "RAW_LABEL {label}%",
        command = "echo RAW_ARG {argument}%",
        directory = ".",
        timeout = 42
    )));
    let activity = execute("/activity").unwrap().unwrap();
    for expected in [
        burin_tui_util::localized_format!(
            "  Dispatch: attempted via {adapter}",
            adapter = "RAW_ADAPTER {adapter}%"
        ),
        burin_tui_util::localized_format!(
            "  Dispatch: not attempted via {adapter}",
            adapter = "RAW_ADAPTER {adapter}%"
        ),
        localization::translate("  Dispatch: attempted").to_string(),
        localization::translate("  Dispatch: not attempted").to_string(),
        burin_tui_util::localized_format!(
            "  Reconciliation: {status} (attempted)",
            status = "not_needed"
        ),
        burin_tui_util::localized_format!(
            "  Reconciliation: {status} (not needed)",
            status = "not_needed"
        ),
    ] {
        assert!(activity.lines().any(|line| line == expected));
    }
    assert!(activity.contains("RAW_SUMMARY {summary}%"));
    assert_eq!(
        serde_json::to_value(ledger.list(20).unwrap()).unwrap(),
        before
    );
    assert_eq!(worktree_lifecycle::load_plan(root.path()).unwrap(), plan);
    println!(
        "RESIDUAL_DISPATCH_REACHED commands=7 activity_variants=4 raw_data=true language=true"
    );
}

fn localization_home() -> std::path::PathBuf {
    burin_tui_util::paths::burin_home().unwrap()
}
