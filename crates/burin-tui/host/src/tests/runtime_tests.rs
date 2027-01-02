//! `runtime.*` builtin tests: bundled pipeline resource reads, the per-turn
//! `pipeline_input` projection, and the result / resolved-flags /
//! feature-audit capture slots. Mirrors `runtime_builtins.rs` (#6591).

use burin_tui_protocol::{HostResponder, HostResponse, JSONRPC_INVALID_PARAMS};
use serde_json::{json, Map, Value};
use tempfile::TempDir;

use super::{host_call, responder, EnvGuard};
use crate::{BurinHostResponder, HostConfig};

/// #2238 regression: the bundled language catalog must be resolvable
/// through `runtime.read_resource` on this host. When it is not, the
/// pipeline's `language_catalog()` silently memoizes `[]` and
/// `ast_add_import` splices imports at line 1 above the file prologue
/// (`<?php`, Kotlin `package`), corrupting files.
#[test]
fn runtime_read_resource_serves_a_non_empty_language_catalog() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let result = host_call(
        &r,
        "runtime.read_resource",
        json!({ "path": "data/language-catalog.json" }),
    );
    assert_ne!(
        result.get("is_error").and_then(Value::as_bool),
        Some(true),
        "catalog read must not error; got {result}"
    );
    let content = result
        .get("content")
        .and_then(Value::as_str)
        .expect("catalog content must be a string");
    let entries: Vec<Value> =
        serde_json::from_str(content).expect("catalog must parse as a JSON array");
    assert!(
        !entries.is_empty(),
        "language catalog must resolve NON-empty through the headless host"
    );
    // Pin the exact field whose absence corrupted php-test t4: the php
    // entry's `use ` import prefix (and kotlin's `import `).
    let has_php_use_prefix = entries.iter().any(|entry| {
        entry.get("id").and_then(Value::as_str) == Some("php")
            && entry
                .get("import_prefixes")
                .or_else(|| entry.get("importPrefixes"))
                .and_then(Value::as_array)
                .is_some_and(|prefixes| prefixes.iter().any(|p| p.as_str() == Some("use ")))
    });
    assert!(
        has_php_use_prefix,
        "php catalog entry must carry the 'use ' import prefix"
    );
}

/// The repo-relative spelling the pipeline fallback chain probes must
/// normalize onto the same bundled resource.
#[test]
fn runtime_read_resource_accepts_repo_relative_resource_paths() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let result = host_call(
        &r,
        "runtime.read_resource",
        json!({ "path": "Sources/BurinCore/Resources/pipelines/data/language-catalog.json" }),
    );
    assert!(
        result
            .get("content")
            .and_then(Value::as_str)
            .is_some_and(|content| !content.is_empty()),
        "repo-relative path must resolve; got {result}"
    );
}

#[test]
fn runtime_read_resource_rejects_escapes_and_missing_paths() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    for path in ["", "../../Cargo.toml", "data/no-such-resource.json"] {
        let result = host_call(&r, "runtime.read_resource", json!({ "path": path }));
        assert_eq!(
            result.get("is_error").and_then(Value::as_bool),
            Some(true),
            "path {path:?} must report is_error; got {result}"
        );
        assert!(result.get("content").is_some_and(Value::is_null));
    }
}

#[test]
fn runtime_pipeline_input_defaults_to_false_and_task_round_trips() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    r.set_task("fix the bug");
    r.set_model("openai", "gpt-4.1", 123_000, Some("native"));
    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(input["task"], json!("fix the bug"));
    assert!(input["project_root"].is_string());
    assert_eq!(input["selected_provider"], json!("openai"));
    assert_eq!(input["selected_model"], json!("gpt-4.1"));
    assert_eq!(input["selected_tool_format"], json!("native"));
    assert_eq!(input["interactive_user_present"], json!(false));
    assert_eq!(input["question_ui_available"], json!(false));
    assert_eq!(input["selected_model_context_window"], json!(123_000));
    assert!(input.get("selected_reasoning_effort").is_none());
    assert_eq!(input["dry_run"], json!(false));
    // bc#5111 row 3: pipeline_input echoes exactly the derived host-unavailable
    // set (the dashboard_* family) so the pipeline drops it from the surface.
    let expected = crate::tool_surface::unavailable_dashboard_tools(&r.capabilities());
    assert!(expected.contains(&"dashboard_get_state".to_string()));
    assert_eq!(input["host_unavailable_tools"], json!(expected));
}

#[test]
fn pipeline_input_projects_monotonic_project_config_seq() {
    // bc#5379: a watcher-driven bump must change what pipeline_input echoes.
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let controls = r.session_controls();

    // Absent any bump the token is 0 (headless / no-watcher behavior).
    let start = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(start["project_config_seq"], json!(0));

    // Each instruction-file change bumps the token; the next turn sees it.
    controls.bump_project_config_seq();
    let after_one = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(after_one["project_config_seq"], json!(1));

    controls.bump_project_config_seq();
    controls.bump_project_config_seq();
    let after_three = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(after_three["project_config_seq"], json!(3));
}

#[test]
fn model_switch_through_shared_controls_republishes_context_window() {
    // BUG 1 regression: the interactive `/model` path holds only the shared
    // `HostSessionControls` handle (not the responder). A switch through that
    // handle must update what `runtime.pipeline_input` echoes — Harn budgets
    // auto-compaction from `selected_model_context_window`, so a stale window
    // after a 256K->128K downshift risks transcript overflow on the next turn.
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let controls = r.session_controls();

    // Startup seeds a large-window model.
    controls.set_selected_model("anthropic", "big-256k", 262_144, Some("native"));
    let before = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(before["selected_provider"], json!("anthropic"));
    assert_eq!(before["selected_model"], json!("big-256k"));
    assert_eq!(before["selected_model_context_window"], json!(262_144));

    // Interactive switch to a smaller-window model via the shared handle.
    controls.set_selected_model("openai", "small-128k", 128_000, Some("json"));
    let after = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(after["selected_provider"], json!("openai"));
    assert_eq!(after["selected_model"], json!("small-128k"));
    assert_eq!(after["selected_tool_format"], json!("json"));
    assert_eq!(after["selected_model_context_window"], json!(128_000));
}

#[test]
fn connected_service_change_republishes_next_turn_without_restarting_host() {
    let dir = TempDir::new().unwrap();
    let env = EnvGuard::new(&["BURIN_HOME"]);
    env.set("BURIN_HOME", dir.path());
    burin_tui_util::connected_services::set_enabled(
        burin_tui_util::connected_services::ConnectedService::parse("duffel").unwrap(),
        true,
    )
    .unwrap();
    let config = HostConfig {
        pipeline_input_overlay: Map::from_iter([(
            "connected_services".to_string(),
            json!({"enabled": ["duffel"]}),
        )]),
        ..Default::default()
    };
    let responder = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    let before = host_call(&responder, "runtime.pipeline_input", json!({}));
    assert_eq!(before["connected_services"]["enabled"], json!(["duffel"]));

    burin_tui_util::connected_services::set_enabled(
        burin_tui_util::connected_services::ConnectedService::parse("google_workspace").unwrap(),
        true,
    )
    .unwrap();
    let after = host_call(&responder, "runtime.pipeline_input", json!({}));
    assert_eq!(
        after["connected_services"]["enabled"],
        json!(["duffel", "google_workspace"])
    );
}

#[cfg(unix)]
#[test]
fn installed_unhealthy_service_reaches_pipeline_as_recovery_not_a_tool() {
    use std::os::unix::fs::PermissionsExt;

    let dir = TempDir::new().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let binary = dir.path().join("fake-harn.sh");
    let report = r#"{"schemaVersion":1,"ok":true,"data":{"schema_version":1,"connectors":[{"id":"duffel","installed":true,"usable":false,"status":"missing_auth","reason":"private diagnostic","missing_secrets":["duffel/token"],"service":{"name":"Duffel","description":"Flights"},"recovery":{"missing_auth":"Finish Duffel setup."}}]}}"#;
    std::fs::write(&binary, format!("#!/bin/sh\nprintf '%s\\n' '{report}'\n")).unwrap();
    std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755)).unwrap();
    let env = EnvGuard::new(&["BURIN_HARN_BINARY", "BURIN_HOME"]);
    env.set("BURIN_HARN_BINARY", &binary);
    env.set("BURIN_HOME", dir.path());

    let config = HostConfig::default().with_connected_services(dir.path().to_str().unwrap());
    let responder = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    let delivered = host_call(&responder, "runtime.pipeline_input", json!({}));
    let services = &delivered["connected_services"];
    assert_eq!(services["enabled"], json!([]));
    assert_eq!(services["services"], json!({}));
    assert_eq!(
        services["unavailable"],
        json!([{
            "id": "duffel", "name": "Duffel", "status": "unknown",
            "recovery": "Run /services to check this service's status."
        }])
    );
    let projected = services.to_string();
    assert!(!projected.contains("duffel/token"));
    assert!(!projected.contains("private diagnostic"));

    burin_tui_util::connected_services::set_enabled(
        burin_tui_util::connected_services::ConnectedService::parse("google_workspace").unwrap(),
        true,
    )
    .unwrap();
    let refreshed = host_call(&responder, "runtime.pipeline_input", json!({}));
    assert_eq!(
        refreshed["connected_services"]["enabled"],
        json!(["google_workspace"])
    );
    assert_eq!(
        refreshed["connected_services"]["unavailable"], services["unavailable"],
        "live service changes must not erase recovery guidance"
    );
    assert_eq!(
        refreshed["connected_services"]["services"],
        services["services"]
    );
}

#[test]
fn explicit_reasoning_effort_is_projected_but_auto_remains_absent() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let controls = r.session_controls();

    controls.set_selected_model_policy(
        "fixture",
        "deep-model",
        128_000,
        Some("json"),
        Some("high"),
    );
    let explicit = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(explicit["selected_reasoning_effort"], json!("high"));

    controls.set_selected_model("fixture", "auto-model", 64_000, Some("json"));
    let automatic = host_call(&r, "runtime.pipeline_input", json!({}));
    assert!(automatic.get("selected_reasoning_effort").is_none());
}

#[test]
fn off_catalog_model_omits_unknown_context_window() {
    // An off-catalog route has no measured window. Omitting the field preserves
    // that fact while Harn independently applies its fallback compaction band.
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    r.set_model("llamacpp", "llama-3.1-8b-instruct", None, None);
    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(input["selected_provider"], "llamacpp");
    assert_eq!(input["selected_model"], "llama-3.1-8b-instruct");
    assert!(input.get("selected_model_context_window").is_none());
}

#[test]
fn runtime_pipeline_input_includes_overlay_without_overriding_core_fields() {
    let dir = TempDir::new().unwrap();
    // `user_state_root` resolves from BURIN_HOME, then HOME/USERPROFILE. Other
    // tests in this binary remove those process-wide under `ENV_LOCK`, and this
    // test used to not take that lock, so it raced them: the responder built the
    // payload while HOME still existed, the assertion re-resolved the root after
    // a concurrent `EnvGuard` had unset it, and the two disagreed. It failed on a
    // self-hosted runner first because more cores mean more interleaving, not
    // because the host behaves differently there.
    //
    // The host handles the overlay in two steps -- unconditionally `remove` the
    // caller's `user_state_root`, then `insert` the real one only if it resolves
    // -- so each step needs its own deterministic case. This test pins
    // BURIN_HOME and covers the `insert`; the unresolved case that covers the
    // `remove` is the sibling test below. Collapsing them into one ambient
    // `if let` was what made this racy AND left the `remove` unguarded.
    let home = TempDir::new().unwrap();
    let env = EnvGuard::new(&["BURIN_HOME", "HOME", "USERPROFILE"]);
    env.set("BURIN_HOME", home.path());
    let config = HostConfig {
        pipeline_input_overlay: Map::from_iter([
            ("task".to_string(), json!("overlay task")),
            ("user_state_root".to_string(), json!("/caller/spoofed")),
            ("request_model_compaction".to_string(), json!(true)),
            (
                "auto_compact".to_string(),
                json!({"token_threshold": 12000, "keep_last": 4}),
            ),
        ]),
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    r.set_task("fix the bug");
    r.set_model("openai", "gpt-4.1", 123_000, Some("native"));

    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(input["task"], json!("fix the bug"));
    let expected = burin_tui_util::paths::burin_user_state_root()
        .expect("BURIN_HOME is pinned above, so the state root always resolves");
    assert_eq!(input["user_state_root"], json!(expected.to_string_lossy()));
    // The point of the test: a caller-supplied overlay cannot spoof a core field.
    assert_ne!(input["user_state_root"], json!("/caller/spoofed"));
    assert_eq!(input["selected_model"], json!("gpt-4.1"));
    assert_eq!(input["selected_tool_format"], json!("native"));
    assert_eq!(input["request_model_compaction"], json!(true));
    assert_eq!(input["auto_compact"]["token_threshold"], json!(12000));
    assert_eq!(input["auto_compact"]["keep_last"], json!(4));
}

/// Covers the `payload.remove("user_state_root")` step specifically.
///
/// When no home is resolvable the host inserts nothing, so `remove` is the only
/// thing standing between a caller-supplied overlay and a spoofed state-root
/// path reaching the pipeline. On Unix `home_dir()` falls back to the passwd
/// entry, so clearing the variables resolves a home there; only Windows can
/// make the root unresolvable this way.
#[cfg(not(unix))]
#[test]
fn runtime_pipeline_input_drops_overlay_user_state_root_when_home_is_unresolved() {
    let dir = TempDir::new().unwrap();
    let _env = EnvGuard::new(&["BURIN_HOME", "HOME", "USERPROFILE"]);
    assert!(
        burin_tui_util::paths::burin_user_state_root().is_none(),
        "precondition: with BURIN_HOME/HOME/USERPROFILE cleared the state root \
         must not resolve, otherwise this test cannot exercise `remove`"
    );

    let config = HostConfig {
        pipeline_input_overlay: Map::from_iter([(
            "user_state_root".to_string(),
            json!("/caller/spoofed"),
        )]),
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    r.set_task("fix the bug");

    let input = host_call(&r, "runtime.pipeline_input", json!({}));
    assert!(
        input.get("user_state_root").is_none(),
        "the caller's overlay value survived into the pipeline input: {:?}",
        input.get("user_state_root")
    );
}

#[test]
fn runtime_pipeline_input_uses_dry_run_config() {
    let dir = TempDir::new().unwrap();
    let config = HostConfig {
        dry_run: true,
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    assert_eq!(
        host_call(&r, "runtime.pipeline_input", json!({}))["dry_run"],
        json!(true)
    );
}

#[test]
fn runtime_set_result_is_captured() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let ack = host_call(&r, "runtime.set_result", json!({ "text": "done" }));
    assert_eq!(ack, json!(true));
    assert_eq!(r.peek_result(), Some(json!("done")));
    assert_eq!(r.peek_result(), Some(json!("done")));
    assert_eq!(r.take_result(), Some(json!("done")));
    assert_eq!(r.peek_result(), None);
    assert_eq!(r.take_result(), None);
}

#[test]
fn runtime_set_resolved_flags_is_captured() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    assert_eq!(r.resolved_flags(), None);
    let ack = host_call(
        &r,
        "runtime.set_resolved_flags",
        json!({ "flags": { "agent.post_edit_verify_loop": "on", "agent.smart_timeout": "off" } }),
    );
    assert_eq!(ack, json!(true));
    assert_eq!(
        r.resolved_flags(),
        Some(json!({ "agent.post_edit_verify_loop": "on", "agent.smart_timeout": "off" }))
    );
    // Cloned, not taken: a second read still sees the snapshot.
    assert_eq!(
        r.resolved_flags(),
        Some(json!({ "agent.post_edit_verify_loop": "on", "agent.smart_timeout": "off" }))
    );
}

#[test]
fn runtime_set_resolved_flags_rejects_non_object_payload() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    match r.respond(
        "host/call",
        &json!({ "name": "runtime.set_resolved_flags", "args": { "flags": "on" } }),
    ) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_INVALID_PARAMS);
            assert!(message.contains("flags"), "message: {message}");
        }
        other => panic!("expected invalid params error, got {other:?}"),
    }
    assert_eq!(r.resolved_flags(), None);
}

#[test]
fn runtime_set_feature_audit_is_captured() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    assert_eq!(r.feature_audit(), None);
    let source = json!({
        "schema": "burin.feature_audit.v1",
        "records": [{ "flag": "agent.peer_coordination", "resolved_value": "off" }],
        "expected": { "peer_coordination": true },
    });
    let ack = host_call(&r, "runtime.set_feature_audit", json!({ "source": source }));
    assert_eq!(ack, json!(true));
    assert_eq!(r.feature_audit(), Some(source.clone()));
    // Cloned, not taken: a second read still sees the snapshot.
    assert_eq!(r.feature_audit(), Some(source));
}

#[test]
fn runtime_set_feature_audit_rejects_non_object_payload() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    match r.respond(
        "host/call",
        &json!({ "name": "runtime.set_feature_audit", "args": { "source": "nope" } }),
    ) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_INVALID_PARAMS);
            assert!(message.contains("source"), "message: {message}");
        }
        other => panic!("expected invalid params error, got {other:?}"),
    }
    assert_eq!(r.feature_audit(), None);
}

#[test]
fn runtime_set_result_rejects_noncanonical_params() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    match r.respond(
        "host/call",
        &json!({ "name": "runtime.set_result", "args": { "result": "done" } }),
    ) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_INVALID_PARAMS);
            assert!(message.contains("text"), "message: {message}");
        }
        other => panic!("expected invalid params error, got {other:?}"),
    }
    assert_eq!(r.take_result(), None);
}

/// The host holds the rule as well as the model's tool list.
#[test]
fn workers_change_hands_only_in_agent_mode() {
    let dir = TempDir::new().unwrap();
    let mut config = HostConfig::default();
    config.workers.pool_ceiling_usd = Some(1.0);
    config.workers.root = Some(dir.path().join("workers"));
    let headless = |input: Value| {
        let mut config = config.clone();
        config.pipeline_input_overlay = input.as_object().cloned().expect("input");
        BurinHostResponder::with_config(dir.path().to_path_buf(), config)
    };
    let r = headless(json!({}));
    let refusal_by = |r: &BurinHostResponder, name: &str| match r
        .respond("host/call", &json!({ "name": name, "args": {} }))
    {
        HostResponse::Err { message, .. } => message,
        other => panic!("expected a refusal of {name}, got {other:?}"),
    };
    let refusal = |name: &str| refusal_by(&r, name);
    for (input, refused) in [
        (json!({"selected_mode": "plan"}), true),
        (json!({"selected_mode": "agent", "plan_only": true}), true),
        (json!({"chat_mode": "ask"}), true),
        (json!({"selected_mode": "", "plan_only": false}), false),
        (json!({"selected_mode": " Agent "}), false),
    ] {
        let message = refusal_by(&headless(input.clone()), "workers.start");
        assert_eq!(
            message.contains("Agent mode"),
            refused,
            "{input}: {message}"
        );
    }
    for mode in ["ask", "plan", "architect"] {
        r.session_controls()
            .set_turn_prompt("Go on.", None, Some(mode));
        for name in [
            "workers.start",
            "workers.steer",
            "workers.answer",
            "workers.merge",
        ] {
            let message = refusal(name);
            assert!(
                message.contains("only") && message.contains("Agent mode"),
                "{mode} {name}: {message}"
            );
        }
        let listed = host_call(&r, "workers.list", json!({}));
        assert_eq!(listed["workers"], json!([]), "{mode}");
    }
    for mode in [Some("agent"), None] {
        r.session_controls().set_turn_prompt("Go on.", None, mode);
        let message = refusal("workers.start");
        assert!(message.contains("task"), "{mode:?}: {message}");
    }
}
