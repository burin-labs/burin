use super::*;

fn settings_responder(dir: &Path) -> (BurinHostResponder, PathBuf) {
    let path = dir.join("config.json");
    let config = HostConfig {
        user_config_path: Some(path.clone()),
        ..Default::default()
    };
    (
        BurinHostResponder::with_config(dir.to_path_buf(), config),
        path,
    )
}

fn refusal(r: &BurinHostResponder, args: Value) -> String {
    match r.respond(
        "host/call",
        &json!({ "name": "settings.set", "args": args }),
    ) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_INVALID_PARAMS);
            message
        }
        other => panic!("expected a refusal, got {other:?}"),
    }
}

/// The desktop app and this host both write config.json, and each knows keys
/// the other does not. A set must change its one leaf and carry every other
/// value over, including keys no registry row lists.
#[test]
fn settings_set_changes_one_leaf_and_keeps_every_other_key() {
    let dir = TempDir::new().unwrap();
    let (r, path) = settings_responder(dir.path());
    let original = json!({
        "notifications": {
            "enabled": false,
            "events": { "failed": false },
            "futureNotificationKey": { "nested": [1, "two", null] }
        },
        "modelSelection": { "provider": "anthropic", "modelId": "m", "preference": "user" },
        "someFutureBlock": { "flag": true, "weights": [0.25, 3] }
    });
    std::fs::write(&path, serde_json::to_string_pretty(&original).unwrap()).unwrap();

    assert_eq!(
        host_call(
            &r,
            "settings.set",
            json!({ "key": "notifications.enabled", "value": "true" }),
        ),
        json!({ "key": "notifications.enabled", "previous": false, "value": true })
    );

    let written: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
    let mut expected = original.clone();
    expected["notifications"]["enabled"] = json!(true);
    assert_eq!(written, expected);

    let listed = host_call(&r, "settings.list", json!({}));
    let row = listed["settings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["key"] == "notifications.enabled")
        .unwrap()
        .clone();
    assert_eq!(row["value"], json!(true));
    assert_eq!(row["agentCanChange"], json!(true));
}

#[test]
fn settings_set_refuses_unknown_keys_wrong_types_and_agent_authority() {
    let dir = TempDir::new().unwrap();
    let (r, path) = settings_responder(dir.path());
    let original = "{\n  \"tui\": {\n    \"mouse\": true\n  }\n}\n";
    std::fs::write(&path, original).unwrap();

    let unknown = refusal(&r, json!({ "key": "notifications.enable", "value": true }));
    assert!(
        unknown.contains("Closest: `notifications.enabled`"),
        "{unknown}"
    );

    let bare = refusal(&r, json!({ "key": "mouse", "value": false }));
    assert!(bare.contains("Closest: `tui.mouse`"), "{bare}");

    let wrong = refusal(&r, json!({ "key": "tui.mouse", "value": "sometimes" }));
    assert!(wrong.contains("true or false"), "{wrong}");

    let wrong_enum = refusal(&r, json!({ "key": "tui.statusLine", "value": "huge" }));
    assert!(
        wrong_enum.contains("`simplified`, `standard`"),
        "{wrong_enum}"
    );

    // Loosening its own approval rung or sandbox is the person's call.
    let authority = refusal(
        &r,
        json!({ "key": "tui.session.approvalRung", "value": "never" }),
    );
    assert!(authority.contains("only you can change it"), "{authority}");
    let sandbox = refusal(
        &r,
        json!({ "key": "tui.session.sandboxProfile", "value": "unrestricted" }),
    );
    assert!(sandbox.contains("only you can change it"), "{sandbox}");

    assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
}

/// Settings writes share the edit tier, so a repository file could ask for
/// one without a prompt. Keys that pick which model receives your content,
/// silence alerts, or skip a destructive-action confirmation stay yours, and
/// the refusal names the control that changes them.
#[test]
fn settings_set_refuses_model_choice_alert_silencing_and_confirmations() {
    let dir = TempDir::new().unwrap();
    let (r, path) = settings_responder(dir.path());
    let original = "{\n  \"signals\": {\n    \"mutedMonitors\": []\n  }\n}\n";
    std::fs::write(&path, original).unwrap();

    let muted = refusal(
        &r,
        json!({ "key": "signals.mutedMonitors", "value": "[\"github.open_pull_requests\"]" }),
    );
    assert!(muted.contains("only you can change it"), "{muted}");
    assert!(
        muted.contains("Edit ~/.burin/config.json yourself"),
        "{muted}"
    );

    let model = refusal(
        &r,
        json!({ "key": "notifications.summary.model", "value": "cheap-remote" }),
    );
    assert!(
        model.contains("Use `/notify`, Notifications settings."),
        "{model}"
    );

    for key in [
        "sessionTitles.model",
        "fileBlurbs.model",
        "signals.enabled",
        "signals.minimumSeverity",
        "signals.fallback",
        "rewind.confirmation",
    ] {
        let message = refusal(&r, json!({ "key": key, "value": "x" }));
        assert!(
            message.contains("only you can change it"),
            "{key}: {message}"
        );
    }

    assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
}

/// The typed readers decode these as u32/u64 and fall back for the whole
/// block when one value fails, so an out-of-domain write would silently reset
/// every sibling key. The write boundary holds each number to its registry
/// bounds and leaves the file untouched.
#[test]
fn settings_set_refuses_numbers_outside_the_registry_bounds() {
    let dir = TempDir::new().unwrap();
    let (r, path) = settings_responder(dir.path());
    let original = "{\n  \"signals\": {\n    \"dispatchIntervalSeconds\": 60,\n    \"mutedMonitors\": [\"github.open_pull_requests\"]\n  },\n  \"notifications\": {\n    \"minTurnSeconds\": 5\n  }\n}\n";
    std::fs::write(&path, original).unwrap();

    for value in [
        json!(-1),
        json!("-1"),
        json!(4_294_967_296_u64),
        json!("4294967296"),
        json!(0),
    ] {
        let message = refusal(
            &r,
            json!({ "key": "signals.dispatchIntervalSeconds", "value": value }),
        );
        assert!(
            message.contains("a whole number from 1 to 86400"),
            "{value}: {message}"
        );
    }
    let negative = refusal(
        &r,
        json!({ "key": "notifications.minTurnSeconds", "value": "-1" }),
    );
    assert!(negative.contains("from 0 to 86400"), "{negative}");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), original);

    assert_eq!(
        host_call(
            &r,
            "settings.set",
            json!({ "key": "signals.dispatchIntervalSeconds", "value": "86400" }),
        ),
        json!({ "key": "signals.dispatchIntervalSeconds", "previous": 60, "value": 86400 })
    );
}

/// A running turn asks this before it lifts the limits it started with.
#[test]
fn a_turn_learns_that_its_own_folder_was_trusted() {
    let dir = tempfile::tempdir().unwrap();
    let env = EnvGuard::new(&["BURIN_WORKSPACE_TRUST_PATH", "BURIN_TESTING"]);
    env.set("BURIN_TESTING", "1");
    env.set("BURIN_WORKSPACE_TRUST_PATH", dir.path().join("trust.json"));
    let project = dir.path().join("project");
    let other = dir.path().join("other");
    std::fs::create_dir(&project).unwrap();
    std::fs::create_dir(&other).unwrap();
    let host = BurinHostResponder::new(project.clone());
    let trusted = |root: &Path| {
        let call = json!({ "name": "session.workspace_trusted", "args": { "root": root } });
        match host.respond("host/call", &call) {
            HostResponse::Ok(value) => value,
            other => panic!("the host must answer, got {other:?}"),
        }
    };
    assert_eq!(trusted(&project), json!(false));
    for folder in [&project, &other] {
        burin_tui_util::workspace_trust::record_workspace_trust(
            &folder.to_string_lossy(),
            burin_tui_util::workspace_trust::TrustDecision::Trust,
            "2026-12-31T00:00:00Z",
        )
        .unwrap();
    }
    assert_eq!(trusted(&project), json!(true));
    assert_eq!(
        trusted(&other),
        json!(false),
        "not the folder of this session"
    );
}
