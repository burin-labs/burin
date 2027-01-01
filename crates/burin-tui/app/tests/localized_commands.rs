use std::process::Command;

use burin_tui_app::commands::AppCommandContext;
use burin_tui_app::core::{App, PendingCredentialTarget};
use burin_tui_commands::{dispatch::dispatch_with_flags, parse::parse};
use burin_tui_engine::ChannelTransport;
use burin_tui_state::AgentMode;
use burin_tui_util::feature_flags::{FeatureFlags, LaunchSurface};
use burin_tui_util::localization::{locale, Locale};

mod common;

#[test]
fn localized_commands_preserve_dispatch_and_user_data() {
    if std::env::var_os("BURIN_LOCALIZED_COMMANDS_CHILD").is_some() {
        localized_commands_child();
        return;
    }
    for (identifier, expected) in [
        ("en", "En"),
        ("es", "Es"),
        ("fr", "Fr"),
        ("de", "De"),
        ("pt-BR", "PtBr"),
        ("it", "It"),
        ("ja", "Ja"),
        ("ko", "Ko"),
        ("zh-Hans", "ZhHans"),
        ("ru", "Ru"),
    ] {
        let root = tempfile::tempdir().unwrap();
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "localized_commands_preserve_dispatch_and_user_data",
                "--nocapture",
            ])
            .env("BURIN_LOCALE", identifier)
            .env("BURIN_HOME", root.path().join("home"))
            .env("XDG_CONFIG_HOME", root.path().join("xdg"))
            .env("BURIN_LOCALIZED_COMMANDS_CHILD", expected)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{identifier}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(String::from_utf8_lossy(&output.stdout)
            .contains("LOCALIZED_COMMANDS_REACHED commands=13 metadata=true feedback=true checkpoint=true raw_data=true counts=4 discard_zero=true"));
    }
}

fn localized_commands_child() {
    assert_eq!(
        format!("{:?}", locale()),
        std::env::var("BURIN_LOCALIZED_COMMANDS_CHILD").unwrap()
    );
    let _git = burin_tui_util::test_env::isolated_git();
    let root = tempfile::tempdir().unwrap();
    common::init_seed_repo(root.path());
    burin_tui_util::workspace_trust::declare_trusted_for_run(&root.path().to_string_lossy());
    let flags_path = root.path().join("flags.local.json");
    let enabled: serde_json::Map<String, serde_json::Value> = LaunchSurface::ALL
        .iter()
        .map(|surface| (surface.flag_key().to_owned(), true.into()))
        .collect();
    std::fs::write(&flags_path, serde_json::to_vec(&enabled).unwrap()).unwrap();
    let flags = FeatureFlags::with_paths(root.path().join("absent-cache"), flags_path);
    let (transport, _requests) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    assert!(App::discarded_queued_prompts_notice(0).is_none());
    for dropped in [1, 2, 5, 21] {
        let notice = App::discarded_queued_prompts_notice(dropped).expect("discard notice reached");
        let expected = if locale() == Locale::Ru {
            format!(" Удалено сообщений из очереди: {dropped}.")
        } else {
            burin_tui_util::localization::translate(" Queued messages discarded: {dropped}.")
                .replace("{dropped}", &dropped.to_string())
        };
        assert_eq!(notice, expected);
    }
    let mut execute = |command: &str| {
        let parsed = parse(command).expect("real slash-command parser reached");
        dispatch_with_flags(
            &mut AppCommandContext::new(&mut app, &transport),
            &parsed,
            &flags,
        )
    };

    let theme = execute("/theme dark").unwrap().unwrap();
    assert!(theme.contains("dark"));
    let mode = execute("/mode plan").unwrap().unwrap();
    assert!(mode.contains("plan"));
    let mcp = execute("/mcp add-http").unwrap_err();
    assert!(mcp.contains("/mcp add-http"));
    assert!(mcp.contains("<server>"));
    assert!(mcp.contains("--client-id"));
    let mcp_help = execute("/mcp invalid-localization-action")
        .unwrap()
        .unwrap();
    assert!(mcp_help.contains("/mcp presets"));
    assert!(mcp_help.contains("--project"));
    if locale() == Locale::Es {
        assert!(mcp_help.contains("un servidor conocido de /mcp presets"));
        assert!(!mcp_help.contains("a well-known server"));
    }
    let created = execute("/checkpoint create").unwrap().unwrap();
    let saved = burin_tui_util::git_checkpoint::list_checkpoints(root.path()).unwrap();
    let id = &saved
        .checkpoints
        .first()
        .expect("real Git checkpoint was created")
        .id;
    assert!(created.contains(id));
    std::fs::write(root.path().join("src/foo.txt"), "CHANGED\n").unwrap();
    let checkpoints = execute("/checkpoint list").unwrap().unwrap();
    let command = checkpoints
        .lines()
        .find_map(|line| {
            line.find("/checkpoint revert ")
                .map(|start| line[start..].trim().to_owned())
        })
        .expect("listed checkpoint must offer an executable revert command");
    assert_eq!(command, format!("/checkpoint revert {id}"));
    let parsed = parse(&command).unwrap();
    assert_eq!(parsed.name, "/checkpoint");
    assert_eq!(parsed.args, ["revert", id.as_str()]);
    let preview = execute(&command).unwrap().unwrap();
    assert!(preview.contains(&format!("/checkpoint revert {id} confirm")));
    assert!(preview.contains("src/foo.txt"));
    assert_eq!(
        std::fs::read_to_string(root.path().join("src/foo.txt")).unwrap(),
        "CHANGED\n",
        "preview must not restore files before confirmation"
    );
    let copy = execute("/copy tool raw-id_unchanged-42").unwrap_err();
    assert!(copy.contains("raw-id_unchanged-42"));
    let unknown = execute("/unknown-localization-command").unwrap_err();
    assert!(unknown.contains("/unknown-localization-command"));
    let approval_help = execute("/approve invalid-localization-rung").unwrap_err();
    assert!(approval_help.contains("/permissions add --command 'git *' --action allow"));
    if locale() == Locale::Es {
        assert!(approval_help.contains("use * como comodín"));
        assert!(!approval_help.contains("use * as a wildcard"));
        assert!(!approval_help.contains("अनुमति"));
    }
    let feedback_dir =
        burin_tui_util::session_catalog::conversations_dir(root.path().to_str().unwrap());
    std::fs::create_dir_all(&feedback_dir).unwrap();
    std::fs::write(feedback_dir.join("raw-session-42.feedback.jsonl"), "{}\n").unwrap();
    let feedback = execute("/analyze-feedback raw-session-42")
        .unwrap()
        .unwrap();
    assert!(feedback.contains("raw-session-42.feedback.jsonl"));
    assert!(feedback.contains("events.sqlite"));
    assert!(feedback.contains(&burin_tui_util::localized_format!("exists, {} bytes", 3)));
    assert!(feedback.contains(burin_tui_util::localization::translate("missing")));
    let feedback_usage = execute("/analyze-feedback --bad").unwrap_err();
    assert!(feedback_usage.contains("/analyze-feedback [session-id]"));
    let entry = execute("/keys set openai").unwrap().unwrap();
    assert!(entry.contains("openai"));
    assert_eq!(app.theme, "dark");
    assert_eq!(app.runtime.mode(), AgentMode::Plan);
    assert!(matches!(
        app.pending_credential_entry.as_ref().map(|entry| &entry.target),
        Some(PendingCredentialTarget::Provider { provider }) if provider == "openai"
    ));
    assert!(app.composer.text().is_empty());

    let connector: burin_tui_util::connectors::ConnectorStatus =
        serde_json::from_value(serde_json::json!({
            "id": "raw_connector-42", "status": "missing_scopes", "missing_scopes": ["raw:scope-42"]
        }))
        .unwrap();
    assert_eq!(connector.status.wire_name(), Some("missing_scopes"));
    assert!(connector.detail().contains("raw:scope-42"));
    let outcome = burin_tui_util::local_agent_attach::AttachOutcome {
        summary: serde_json::json!({"base_url":"https://raw.invalid", "protocol_version":"raw-protocol-42", "counts":{"sessions":7}, "health":{"status":"raw_health"}}),
        submission: None,
    };
    let attach = burin_tui_util::local_agent_attach::format_attach_notice(&outcome, false);
    assert!(attach.contains("raw-protocol-42"));
    assert!(attach.contains("raw_health"));
    assert!(attach.contains(": 7"));
    assert!(!attach.contains(": 0"));
    let raw_attach = burin_tui_util::local_agent_attach::format_attach_notice(&outcome, true);
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&raw_attach).unwrap()["counts"]["sessions"],
        7
    );

    if locale() == Locale::En {
        assert_eq!(theme, "Theme set to dark.");
    } else {
        assert_ne!(theme, "Theme set to dark.");
        assert_ne!(mode, "Mode set to plan.");
        assert!(!connector.detail().starts_with("Missing scopes:"));
        assert!(!attach.starts_with("Attached to "));
        if matches!(locale(), Locale::Ja | Locale::Ko | Locale::ZhHans) {
            assert!(!attach.contains("Sessions: 7"));
        }
        assert!(!feedback.contains("exists, 3 bytes"));
        assert!(!feedback_usage.starts_with("Usage:"));
    }
    println!("LOCALIZED_COMMANDS_REACHED commands=13 metadata=true feedback=true checkpoint=true raw_data=true counts=4 discard_zero=true");
}
