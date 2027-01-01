use super::*;

#[cfg(unix)]
#[test]
fn slash_harn_skills_lists_canonical_corpus() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY"]);
    let fake = dir.path().join("harn");
    let capture = dir.path().join("args.txt");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake,
        &format!(
            "echo \"$@\" > {}\n\
             printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"skills\":[{{\"name\":\"harn-language\",\"short\":\"Language syntax.\"}}]}}}}'\n",
            capture.display()
        ),
    );
    std::env::set_var("BURIN_HARN_BINARY", &fake);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/harn-skills list")
        .expect("harn skill")
        .expect("notice");

    assert_eq!(
        notice,
        "Harn skills: 1 canonical skill(s).\n- harn-language: Language syntax.\nRun `/harn-skills get <name>` to show the full SKILL.md."
    );
    assert_eq!(
        std::fs::read_to_string(capture).expect("captured args"),
        "skill list --json\n"
    );
}

#[test]
fn slash_llama_server_status_uses_shared_local_server_helper() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&[
        "BURIN_AUTO_START_LLAMACPP",
        "BURIN_LLAMA_SERVER_LAUNCHER",
        "LLAMACPP_BASE_URL",
    ]);
    let launcher = dir.path().join("fake-llama.sh");
    std::fs::write(&launcher, "#!/bin/sh\nexit 0\n").expect("fake launcher");
    std::env::set_var("BURIN_LLAMA_SERVER_LAUNCHER", &launcher);
    std::env::set_var("LLAMACPP_BASE_URL", "http://127.0.0.1:1");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/llama-server status")
        .expect("llama-server status")
        .expect("notice");

    assert_eq!(
        notice,
        format!(
            "llama-server: not reachable\nURL: http://127.0.0.1:1\nLauncher: {}\nHeadless auto-start: disabled (BURIN_AUTO_START_LLAMACPP)\nActions: /llama-server start|stop|restart|status",
            launcher.display()
        )
    );
}

#[cfg(unix)]
#[test]
fn slash_llama_server_start_runs_configured_launcher() {
    let dir = crate::core::tests::canonical_tempdir().expect("temp dir");
    let _guard = EnvGuard::new(&["BURIN_LLAMA_SERVER_LAUNCHER"]);
    let launcher = dir.path().join("fake-llama.sh");
    let capture = dir.path().join("action.txt");
    burin_tui_util::test_exec::publish_shell_stub(
        &launcher,
        &format!(
            "echo \"$1\" > {}\necho '\\033[1;36m>>> ok\\033[0m'\n",
            capture.display()
        ),
    );
    std::env::set_var("BURIN_LLAMA_SERVER_LAUNCHER", &launcher);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    run_command(&mut app, &transport, "/llama-server start")
        .expect_err("a launcher in the folder waits for trust");
    assert!(!capture.exists());
    burin_tui_util::workspace_trust::declare_trusted_for_run(&app.project_root);
    let notice = run_command(&mut app, &transport, "/llama-server start")
        .expect("llama-server start")
        .expect("notice");

    assert_eq!(notice, "llama-server start completed.\n>>> ok");
    assert_eq!(
        std::fs::read_to_string(capture).expect("captured action"),
        "start\n"
    );
}

#[cfg(unix)]
#[test]
fn slash_ollama_status_uses_shared_local_ollama_helper() {
    let dir = executable_temp_dir();
    let _guard = EnvGuard::new(&["BURIN_OLLAMA_BINARY", "OLLAMA_HOST"]);
    let fake = dir.path().join("ollama");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake,
        "if [ \"$1\" = \"--version\" ]; then echo 'ollama version is 0.11.8'; fi\n",
    );
    std::env::set_var("BURIN_OLLAMA_BINARY", &fake);
    std::env::set_var("OLLAMA_HOST", "127.0.0.1:1");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/ollama status")
        .expect("ollama status")
        .expect("notice");

    assert_eq!(
        notice,
        format!(
            "Ollama: not reachable\nHost: 127.0.0.1:1\nCLI: {}\nVersion: ollama version is 0.11.8\nActions: /ollama list|ps|unload <model>|status\nStart Ollama with `ollama serve` if the app is not already running.",
            fake.display()
        )
    );
}

#[cfg(unix)]
#[test]
fn slash_ollama_unload_stops_named_model() {
    let dir = executable_temp_dir();
    let _guard = EnvGuard::new(&["BURIN_OLLAMA_BINARY", "OLLAMA_HOST"]);
    let fake = dir.path().join("ollama");
    let capture = dir.path().join("args.txt");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake,
        &format!(
            "echo \"$@\" > '{}'\n\
             if [ \"$1\" = \"stop\" ]; then echo \"stopped $2\"; exit 0; fi\n\
             echo 'bad command' >&2\n\
             exit 7\n",
            capture.display()
        ),
    );
    std::env::set_var("BURIN_OLLAMA_BINARY", &fake);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/ollama unload devstral-small-2:24b")
        .expect("ollama unload")
        .expect("notice");

    assert_eq!(
        notice,
        "ollama unload completed.\nstopped devstral-small-2:24b"
    );
    assert_eq!(
        std::fs::read_to_string(capture).expect("captured args"),
        "stop devstral-small-2:24b\n"
    );
}

#[test]
fn slash_model_with_no_args_opens_picker_overlay() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    run_command(&mut app, &transport, "/model").expect("ok");
    assert_eq!(app.ui.overlay(), Overlay::ModelPicker);
    assert!(
        app.model_picker.is_some(),
        "model picker is seeded + interactive"
    );
    assert!(app.modal_active());
}

#[test]
fn slash_model_selector_uses_catalog_fixture_and_pins_selection() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [
                {
                    "id": "fixture",
                    "display_name": "Fixture Local",
                    "classification": "local",
                    "auth": { "required": false, "env": [] }
                }
            ],
            "models": [
                {
                    "id": "fixture-fast-2026",
                    "name": "Fixture Fast",
                    "provider": "fixture",
                    "context_window": 128000,
                    "tier": "small"
                }
            ],
            "aliases": [
                { "name": "fixture-fast", "model_id": "fixture-fast-2026", "provider": "fixture" }
            ]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let config_path = dir.path().join("config.json");
    app.settings_config_path = Some(config_path.clone());
    app.session_id = Some("sess-1".to_string());

    let result = run_command(&mut app, &transport, "/model fixture-fast").expect("ok");

    assert!(result.is_none());
    let frame = req_rx.try_recv().expect("model pin request");
    assert_eq!(frame["method"], json!("session/set_config_option"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["configId"], json!("model"));
    assert_eq!(frame["params"]["value"], json!("fixture:fixture-fast-2026"));
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    let thought = acknowledge_model_request(&mut app, &transport, &mut req_rx, &frame);
    assert_eq!(thought["params"]["value"], json!("@inherit"));
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert!(std::env::var("HARN_LLM_MODEL").is_err());
    assert_eq!(
        app.notice_text(),
        Some("Model selected: fixture-fast (fixture/fixture-fast-2026).")
    );
    // BUG 1: the switch must also publish the new model's context window into the
    // shared host controls so `runtime.pipeline_input` re-budgets compaction.
    let selection = app.host_session_controls.selected_model();
    assert_eq!(selection.provider, "fixture");
    assert_eq!(selection.model, "fixture-fast-2026");
    assert_eq!(selection.context_window, Some(128_000));
    assert_eq!(
        burin_tui_util::model_selection_config::load_from_path(&config_path),
        burin_tui_util::model_selection_config::ModelSelectionLoadResult::Value(
            burin_tui_util::model_selection_config::ModelSelectionConfig::explicit(
                "fixture",
                "fixture-fast-2026",
                None,
            )
            .unwrap()
        )
    );
}

#[test]
fn slash_model_effort_pins_catalog_level_and_auto_clears_it() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "schema_version": 5,
            "providers": [{
                "id": "fixture",
                "display_name": "Fixture Local",
                "classification": "local",
                "auth": { "required": false, "env": [] }
            }],
            "models": [{
                "id": "fixture-deep",
                "name": "Fixture Deep",
                "provider": "fixture",
                "context_window": 128000,
                "reasoning": { "effort_levels": ["low", "high", "max"] }
            }]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let config_path = dir.path().join("config.json");
    app.settings_config_path = Some(config_path.clone());
    app.session_id = Some("sess-1".to_string());
    app.host_session_controls
        .set_selected_model("fixture", "fixture-deep", 128_000, Some("json"));

    run_command(&mut app, &transport, "/model effort max").expect("pin max effort");
    let pin = req_rx.try_recv().expect("effort pin request");
    assert_eq!(pin["params"]["configId"], json!("thought_level"));
    assert_eq!(pin["params"]["value"], json!("max"));
    assert!(app
        .host_session_controls
        .selected_model()
        .reasoning_effort
        .is_empty());
    assert!(app.handle_model_config_response(&pin["id"]));
    let selected = app.host_session_controls.selected_model();
    assert_eq!(selected.reasoning_effort, "max");
    assert_eq!(selected.tool_format, "json");
    assert_eq!(selected.context_window, Some(128_000));
    let persisted = burin_tui_util::model_selection_config::load_from_path(&config_path);
    let burin_tui_util::model_selection_config::ModelSelectionLoadResult::Value(persisted) =
        persisted
    else {
        panic!("accepted effort should persist through the shared config seam");
    };
    assert_eq!(persisted.reasoning_effort.as_deref(), Some("max"));

    run_command(&mut app, &transport, "/model effort auto").expect("clear effort");
    let clear = req_rx.try_recv().expect("effort clear request");
    assert_eq!(clear["params"]["configId"], json!("thought_level"));
    assert_eq!(clear["params"]["value"], json!("@inherit"));
    assert_eq!(
        app.host_session_controls.selected_model().reasoning_effort,
        "max"
    );
    assert!(app.handle_model_config_response(&clear["id"]));
    assert!(app
        .host_session_controls
        .selected_model()
        .reasoning_effort
        .is_empty());
    let persisted = burin_tui_util::model_selection_config::load_from_path(&config_path);
    let burin_tui_util::model_selection_config::ModelSelectionLoadResult::Value(persisted) =
        persisted
    else {
        panic!("cleared effort should persist through the shared config seam");
    };
    assert_eq!(persisted.reasoning_effort, None);
    assert_eq!(
        app.notice_text(),
        Some("Thinking level for Fixture Deep: automatic.")
    );
}

#[test]
fn slash_model_effort_rejects_level_outside_active_model_contract() {
    let _guard = EnvGuard::new(&["BURIN_PROVIDER_CATALOG_PATH", "BURIN_PROVIDER_CATALOG"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "schema_version": 5,
            "providers": [{
                "id": "fixture",
                "display_name": "Fixture Local",
                "classification": "local",
                "auth": { "required": false, "env": [] }
            }],
            "models": [{
                "id": "fixture-fast",
                "name": "Fixture Fast",
                "provider": "fixture",
                "reasoning": { "effort_levels": ["low", "medium"] }
            }]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.host_session_controls
        .set_selected_model("fixture", "fixture-fast", 0, None);

    let error = run_command(&mut app, &transport, "/model effort max")
        .expect_err("unsupported effort rejected");
    assert_eq!(
        error,
        "Fixture Fast supports low, medium; use `/model effort auto` to inherit Harn policy."
    );
    assert!(req_rx.try_recv().is_err(), "no ACP request on rejection");
    assert!(app
        .host_session_controls
        .selected_model()
        .reasoning_effort
        .is_empty());
}

#[test]
fn rejected_model_response_does_not_mutate_local_state_or_send_effort() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [{
                "id": "fixture",
                "classification": "local",
                "auth": { "required": false, "env": [] }
            }],
            "models": [{ "id": "next", "provider": "fixture" }],
            "aliases": [{ "name": "next", "model_id": "next", "provider": "fixture" }]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.host_session_controls.set_selected_model_policy(
        "fixture",
        "old",
        64_000,
        None,
        Some("low"),
    );

    run_command(&mut app, &transport, "/model next").expect("queue model");
    let model = req_rx.try_recv().expect("model request");
    assert!(app.handle_model_config_error(&model["id"], "invalid_model"));

    assert!(
        req_rx.try_recv().is_err(),
        "no thought request after rejection"
    );
    let selected = app.host_session_controls.selected_model();
    assert_eq!(selected.model, "old");
    assert_eq!(selected.reasoning_effort, "low");
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert_eq!(
        app.notice_text(),
        Some("Could not change model to next: invalid_model")
    );
}

#[test]
fn rejected_thought_response_adopts_accepted_model_but_keeps_previous_effort() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [{
                "id": "fixture",
                "classification": "local",
                "auth": { "required": false, "env": [] }
            }],
            "models": [{ "id": "next", "provider": "fixture", "context_window": 128000 }],
            "aliases": [{ "name": "next", "model_id": "next", "provider": "fixture" }]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.host_session_controls.set_selected_model_policy(
        "fixture",
        "old",
        64_000,
        None,
        Some("low"),
    );

    run_command(&mut app, &transport, "/model next").expect("queue model");
    let model = req_rx.try_recv().expect("model request");
    assert!(app.handle_model_config_response(&model["id"]));
    app.request_queued_model_config_change(&transport)
        .expect("send effort detach");
    let thought = req_rx.try_recv().expect("thought request");
    assert_eq!(thought["params"]["value"], json!("@inherit"));
    assert!(app.handle_model_config_error(&thought["id"], "policy rejected"));

    let selected = app.host_session_controls.selected_model();
    assert_eq!(selected.model, "next");
    assert_eq!(selected.reasoning_effort, "low");
    assert_eq!(selected.context_window, Some(128_000));
    assert!(std::env::var("HARN_LLM_MODEL").is_err());
    assert_eq!(
        app.notice_text(),
        Some("Model changed to next, but its thinking level was not changed: policy rejected")
    );
}

#[test]
fn slash_model_switch_publishes_new_context_window_to_host_controls() {
    // BUG 1 regression: switching from a large-window model to a smaller one must
    // re-publish the smaller window (effective = runtime cap when present) so the
    // next turn's auto-compaction is budgeted against it, not a stale value.
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [
                { "id": "fixture", "classification": "local", "auth": { "required": false, "env": [] } }
            ],
            "models": [
                { "id": "big-256k", "provider": "fixture", "context_window": 262144 },
                {
                    "id": "small-128k",
                    "provider": "fixture",
                    "context_window": 262144,
                    "runtime_context_window": 128000
                }
            ],
            "aliases": [
                { "name": "big", "model_id": "big-256k", "provider": "fixture" },
                { "name": "small", "model_id": "small-128k", "provider": "fixture" }
            ]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());

    run_command(&mut app, &transport, "/model big").expect("ok");
    let big = req_rx.try_recv().expect("big model request");
    acknowledge_model_request(&mut app, &transport, &mut req_rx, &big);
    assert_eq!(
        app.host_session_controls.selected_model().context_window,
        Some(262_144)
    );
    app.runtime
        .set_context_token_breakdown(burin_tui_state::ContextTokenBreakdown {
            provider: "fixture".to_string(),
            model: "big-256k".to_string(),
            call_id: "before-switch".to_string(),
            iteration: 1,
            tool_format: "native".to_string(),
            segments: vec![],
            input_tokens: 40_000,
            output_budget_tokens: 10_000,
            context_tokens: 50_000,
            message_count: 1,
            native_tool_count: 0,
            provider_tool_count: 0,
        });
    assert!(app.view().context_headroom.is_some());

    run_command(&mut app, &transport, "/model small").expect("ok");
    let small = req_rx.try_recv().expect("small model request");
    acknowledge_model_request(&mut app, &transport, &mut req_rx, &small);
    let selection = app.host_session_controls.selected_model();
    assert_eq!(selection.model, "small-128k");
    // Effective window prefers the runtime cap over the advertised window.
    assert_eq!(selection.context_window, Some(128_000));
    assert!(
        app.runtime.context_token_breakdown().is_none() && app.view().context_headroom.is_none(),
        "switching models must retire the previous model's measured context"
    );
}

#[test]
fn slash_model_queues_while_a_turn_is_active() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(7);

    let notice = run_command(&mut app, &transport, "/model fixture-fast")
        .expect("mid-turn model switch queues")
        .expect("queue notice");
    assert_eq!(notice, "Queued /model to run after this turn.");
    assert!(
        req_rx.try_recv().is_err(),
        "a mid-turn model switch must not pin the Harn session"
    );

    let notice = run_command(&mut app, &transport, "/model")
        .expect("newer mid-turn model command queues")
        .expect("replacement notice");
    assert_eq!(
        notice,
        "Queued /model to run after this turn. Replaced queued /model."
    );
    assert_eq!(app.ui.overlay(), Overlay::None);
}

#[test]
fn slash_model_selector_uses_catalog_variant_and_pins_selection() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    write_provider_catalog(
        dir.path(),
        json!({
            "providers": [
                {
                    "id": "llamacpp",
                    "display_name": "llama.cpp",
                    "classification": "local",
                    "auth": { "required": false, "env": [] }
                }
            ],
            "models": [
                {
                    "id": "qwen3.6-35b-a3b-ud-q4-k-xl",
                    "name": "Qwen3.6 35B GGUF",
                    "provider": "llamacpp",
                    "context_window": 1000000,
                    "runtime_context_window": 80000,
                    "tier": "frontier"
                }
            ],
            "aliases": [
                { "name": "local-qwen3.6", "model_id": "qwen3.6-35b-a3b-ud-q4-k-xl", "provider": "llamacpp" }
            ],
            "variants": [
                {
                    "id": "local",
                    "label": "Local",
                    "description": "Best local/offline model route in the checked-in catalog.",
                    "model_id": "qwen3.6-35b-a3b-ud-q4-k-xl",
                    "provider": "llamacpp",
                    "source": "alias:local-qwen3.6"
                }
            ]
        }),
    );

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());

    let result = run_command(&mut app, &transport, "/model local").expect("ok");

    assert!(result.is_none());
    let frame = req_rx.try_recv().expect("model pin request");
    assert_eq!(frame["method"], json!("session/set_config_option"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["configId"], json!("model"));
    assert_eq!(
        frame["params"]["value"],
        json!("llamacpp:qwen3.6-35b-a3b-ud-q4-k-xl")
    );
    let thought = acknowledge_model_request(&mut app, &transport, &mut req_rx, &frame);
    assert_eq!(thought["params"]["value"], json!("@inherit"));
    let selected = app.host_session_controls.selected_model();
    assert_eq!(selected.provider, "llamacpp");
    assert_eq!(selected.model, "qwen3.6-35b-a3b-ud-q4-k-xl");
    assert!(std::env::var("HARN_LLM_PROVIDER").is_err());
    assert!(std::env::var("HARN_LLM_MODEL").is_err());
    assert_eq!(
        app.notice_text(),
        Some("Model selected: local (llamacpp/qwen3.6-35b-a3b-ud-q4-k-xl).")
    );
}

#[test]
fn slash_model_list_opens_catalog_picker() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();

    run_command(&mut app, &transport, "/model list").expect("ok");

    assert_eq!(app.ui.overlay(), Overlay::ModelPicker);
    assert!(app.model_picker.is_some());
}

#[test]
fn slash_mcp_opens_picker_and_requests_harn_catalog() {
    let _guard = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let config_dir = dir.path().join("home-burin");
    std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::fs::create_dir_all(&config_dir).unwrap();
    std::fs::write(
        config_dir.join("mcp.json"),
        r#"{"items":[{"server":"github","kind":"tool","name":"create_issue","enabled":false}]}"#,
    )
    .unwrap();

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    assert!(run_command(&mut app, &transport, "/mcp")
        .expect("ok")
        .is_none());
    assert_eq!(app.notice_text(), Some("Loading MCP catalog from harn."));
    assert!(app.timeline.iter().any(|item| {
        matches!(
            &item.kind,
            TimelineKind::Notice(notice) if notice.text == "Loading MCP catalog from harn."
        )
    }));
    assert_eq!(app.ui.overlay(), Overlay::McpPicker);
    assert!(app.picker.is_some());
    assert_eq!(app.pending_mcp_catalog_request_id, Some(1));

    let frame = req_rx.try_recv().expect("mcp/catalog request");
    assert_eq!(frame["method"], json!("mcp/catalog"));
    assert_eq!(
        frame["params"]["allowlist"]["items"][0]["server"],
        json!("github")
    );
    assert_eq!(
        frame["params"]["advertised"]["github"][0]["name"],
        json!("create_issue")
    );
}

#[test]
fn slash_mcp_auth_resolves_configured_server_url() {
    let _guard = EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_MCP_CLIENT_SECRET_STORE_PATH",
        "HARN_SECRET_NAMESPACE",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let config_dir = dir.path().join("home-burin");
    let secret_store = dir.path().join("secrets.json");
    std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::env::set_var("BURIN_MCP_CLIENT_SECRET_STORE_PATH", &secret_store);
    std::env::set_var("HARN_SECRET_NAMESPACE", "harn/test-project");
    std::fs::create_dir_all(&config_dir).unwrap();
    std::fs::write(
        config_dir.join("mcp.json"),
        r#"{"mcpServers":{"docs":{"transport":"streamable-http","url":"https://docs.example/mcp","auth":{"client_id":"docs-client","client_secret_id":"mcp/docs-client-secret","scopes":"read:docs"}}}}"#,
    )
    .unwrap();
    McpClientSecretStore::new(dir.path())
        .set_client_secret("mcp/docs-client-secret", "super-secret")
        .unwrap();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    run_command(&mut app, &transport, "/mcp auth docs").expect("ok");

    let request = req_rx.try_recv().expect("mcp/authorize request");
    assert_eq!(request["method"], json!("mcp/authorize"));
    assert_eq!(request["params"]["url"], json!("https://docs.example/mcp"));
    assert_eq!(request["params"]["clientId"], json!("docs-client"));
    assert_eq!(request["params"]["clientSecret"], json!("super-secret"));
    assert_eq!(request["params"]["scope"], json!("read:docs"));
}

#[test]
fn slash_mcp_add_http_stores_env_secret_by_reference() {
    let _guard = EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_MCP_CLIENT_SECRET_STORE_PATH",
        "HARN_SECRET_NAMESPACE",
        "BURIN_TEST_MCP_SECRET",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let config_dir = dir.path().join("home-burin");
    let secret_store = dir.path().join("secrets.json");
    std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::env::set_var("BURIN_MCP_CLIENT_SECRET_STORE_PATH", &secret_store);
    std::env::set_var("HARN_SECRET_NAMESPACE", "harn/test-project");
    std::env::set_var("BURIN_TEST_MCP_SECRET", "super-secret");

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let notice = run_command(
        &mut app,
        &transport,
        "/mcp add-http docs https://docs.example/mcp --advanced --client-id docs-client --client-secret-env BURIN_TEST_MCP_SECRET --scope read:docs",
    )
    .expect("add http")
    .expect("notice");

    assert_eq!(
        notice,
        format!(
            "Added MCP HTTP server docs in {}; stored OAuth client secret as mcp/docs-client-secret.",
            config_dir.join("mcp.json").display()
        )
    );
    let saved: Value =
        serde_json::from_str(&std::fs::read_to_string(config_dir.join("mcp.json")).unwrap())
            .unwrap();
    assert_eq!(saved["mcpServers"]["docs"]["transport"], json!("http"));
    assert_eq!(
        saved["mcpServers"]["docs"]["url"],
        json!("https://docs.example/mcp")
    );
    assert_eq!(
        saved["mcpServers"]["docs"]["auth"]["client_id"],
        json!("docs-client")
    );
    assert_eq!(
        saved["mcpServers"]["docs"]["auth"]["client_secret_id"],
        json!("mcp/docs-client-secret")
    );
    assert_eq!(
        saved["mcpServers"]["docs"]["auth"]["scopes"],
        json!("read:docs")
    );
    assert!(saved["mcpServers"]["docs"]["auth"]
        .get("clientSecret")
        .is_none());
    assert_eq!(
        McpClientSecretStore::new(dir.path())
            .get_client_secret("mcp/docs-client-secret")
            .expect("stored secret"),
        Some("super-secret".to_string())
    );
    let request = req_rx.try_recv().expect("mcp/catalog request");
    assert_eq!(request["method"], json!("mcp/catalog"));
}

#[test]
fn slash_mcp_add_http_hidden_entry_stores_secret_by_reference() {
    let _guard = EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_MCP_CLIENT_SECRET_STORE_PATH",
        "HARN_SECRET_NAMESPACE",
    ]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let config_dir = dir.path().join("home-burin");
    let secret_store = dir.path().join("secrets.json");
    std::env::set_var("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::env::set_var("BURIN_MCP_CLIENT_SECRET_STORE_PATH", &secret_store);
    std::env::set_var("HARN_SECRET_NAMESPACE", "harn/test-project");

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let notice = run_command(
        &mut app,
        &transport,
        "/mcp add-http docs https://docs.example/mcp --client-id docs-client --client-secret",
    )
    .expect("add http")
    .expect("notice");
    assert_eq!(
        notice,
        "Enter OAuth client secret for docs in the composer; input is hidden. Press Enter to store as mcp/docs-client-secret or Esc to cancel."
    );
    assert!(matches!(
        app.pending_credential_entry.as_ref().map(|pending| &pending.target),
        Some(PendingCredentialTarget::McpClientSecret { server })
            if server.name == "docs"
                && server.client_secret_id.as_deref() == Some("mcp/docs-client-secret")
    ));

    let secret = "hidden-super-secret";
    app.composer.insert_str(secret);
    submit_prompt(&mut app, &transport).expect("submit hidden MCP secret");

    assert!(app.pending_credential_entry.is_none());
    assert!(app.composer.is_empty());
    let stored_notice = app.notice_text().expect("stored notice");
    assert_eq!(
        stored_notice,
        format!(
            "Added MCP HTTP server docs in {}; stored OAuth client secret as mcp/docs-client-secret.",
            config_dir.join("mcp.json").display()
        )
    );
    let saved: Value =
        serde_json::from_str(&std::fs::read_to_string(config_dir.join("mcp.json")).unwrap())
            .unwrap();
    assert_eq!(
        saved["mcpServers"]["docs"]["auth"]["client_secret_id"],
        json!("mcp/docs-client-secret")
    );
    assert_eq!(
        McpClientSecretStore::new(dir.path())
            .get_client_secret("mcp/docs-client-secret")
            .expect("stored secret"),
        Some(secret.to_string())
    );
    let request = req_rx.try_recv().expect("mcp/catalog request");
    assert_eq!(request["method"], json!("mcp/catalog"));
}

#[test]
fn slash_mcp_add_http_rejects_inline_secret_value() {
    let _guard = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    std::env::set_var("BURIN_TUI_CONFIG_DIR", dir.path().join("home-burin"));

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    let error = run_command(
        &mut app,
        &transport,
        "/mcp add-http docs https://docs.example/mcp --client-id docs-client --client-secret super-secret",
    )
    .expect_err("inline secret rejected");

    assert_eq!(
        error,
        "Inline MCP client secrets are refused; use --client-secret-env or --client-secret for hidden entry."
    );
    assert!(app.pending_credential_entry.is_none());
}

#[test]
fn slash_apply_mode_sends_harn_fs_mode() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());

    let notice = run_command(&mut app, &transport, "/apply-mode staged")
        .expect("apply-mode staged")
        .expect("notice");
    assert_eq!(
        notice,
        "Requested filesystem apply mode: staged. Harn will report staged-write counts as they change."
    );
    let frame = req_rx.try_recv().expect("fs mode request");
    assert_eq!(frame["method"], json!("session/fs_mode"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["mode"], json!("staged"));
    assert_eq!(app.fs_apply_mode, FsApplyMode::Staged);

    let notice = run_command(&mut app, &transport, "/apply-mode live")
        .expect("apply-mode live")
        .expect("notice");
    assert_eq!(
        notice,
        "Requested filesystem apply mode: live. Harn will report staged-write counts as they change."
    );
    let frame = req_rx.try_recv().expect("fs mode request");
    assert_eq!(frame["method"], json!("session/fs_mode"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["mode"], json!("immediate"));
    assert_eq!(app.fs_apply_mode, FsApplyMode::Live);

    let error = run_command(&mut app, &transport, "/apply-mode later").expect_err("bad mode");
    assert_eq!(error, "Unknown apply mode 'later'. Use live | staged.");
}

#[test]
fn slash_apply_commits_harn_staged_writes() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());
    app.fs_apply_mode = FsApplyMode::Staged;

    let notice = run_command(&mut app, &transport, "/apply")
        .expect("apply")
        .expect("notice");
    assert_eq!(notice, "Requested commit of all staged writes.");
    let frame = req_rx.try_recv().expect("commit request");
    assert_eq!(frame["method"], json!("session/fs_commit_staged"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["paths"].as_array().expect("paths").len(), 0);

    let notice = run_command(&mut app, &transport, "/apply src/main.rs README.md")
        .expect("apply paths")
        .expect("notice");
    assert_eq!(notice, "Requested commit of 2 staged path(s).");
    let frame = req_rx.try_recv().expect("commit request");
    assert_eq!(frame["method"], json!("session/fs_commit_staged"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(
        frame["params"]["paths"],
        json!(["src/main.rs", "README.md"])
    );

    run_command(&mut app, &transport, "/apply --all")
        .expect("apply all")
        .expect("notice");
    let frame = req_rx.try_recv().expect("commit request");
    assert_eq!(frame["method"], json!("session/fs_commit_staged"));
    assert_eq!(frame["params"]["paths"], json!([]));

    run_command(&mut app, &transport, "/apply all")
        .expect("apply path named all")
        .expect("notice");
    let frame = req_rx.try_recv().expect("commit request");
    assert_eq!(frame["method"], json!("session/fs_commit_staged"));
    assert_eq!(frame["params"]["paths"], json!(["all"]));
}

#[test]
fn slash_apply_approves_and_executes_exact_canonical_revision() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-plan".into());
    // A canonical plan takes precedence over the historical staged-write
    // shorthand; `/apply --all` remains explicit for filesystem staging.
    app.fs_apply_mode = FsApplyMode::Staged;
    app.runtime.set_mode(AgentMode::Plan);
    app.active_prompt_id = Some(41);

    apply_render_event(
        &mut app,
        &RenderEvent::Plan {
            session_id: "sess-plan".into(),
            plan: json!([]),
            document: Some(
                serde_json::from_str::<serde_json::Value>(include_str!(
                    "../../../../../protocol/tests/fixtures/session_update_plan_extension.json"
                ))
                .expect("fixture")[0]["params"]["update"]["harnPlanDocument"]
                    .clone(),
            ),
        },
    );
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(41),
            result: json!({}),
        },
    );

    let notice = run_command(&mut app, &transport, "/apply")
        .expect("apply latest plan")
        .expect("notice");
    assert_eq!(
        notice,
        "Approving plan plan_document_835c9eaf0b1e at canonical revision plan_revision_51300d55da384fde."
    );

    let approve_frame = req_rx.try_recv().expect("approval request");
    assert_eq!(
        approve_frame["method"],
        json!("session/plan_document/mutate")
    );
    assert_eq!(approve_frame["params"]["sessionId"], json!("sess-plan"));
    assert_eq!(
        approve_frame["params"]["expectedRevisionId"],
        json!("plan_revision_51300d55da384fde")
    );
    assert_eq!(approve_frame["params"]["mutation"]["kind"], "approve");

    let approved_document = app
        .plan_workspace
        .as_ref()
        .expect("workspace")
        .document
        .clone();
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: approve_frame["id"].clone(),
            result: json!({"planDocument": approved_document}),
        },
    );
    app.request_queued_plan_execution(&transport)
        .expect("execute approved revision");
    assert_eq!(app.runtime.mode(), AgentMode::Agent);

    let mode_frame = req_rx.try_recv().expect("mode request");
    assert_eq!(mode_frame["method"], json!("session/set_mode"));
    let prompt_frame = req_rx.try_recv().expect("prompt request");
    assert_eq!(prompt_frame["method"], json!("session/prompt"));
    assert_eq!(prompt_frame["params"]["sessionId"], json!("sess-plan"));
    let prompt = prompt_frame["params"]["prompt"][0]["text"]
        .as_str()
        .expect("prompt text");
    assert_eq!(
        prompt,
        concat!(
            "Execute collaborative plan document plan_document_835c9eaf0b1e at canonical revision ",
            "plan_revision_51300d55da384fde exactly as approved. Treat this revision as the source ",
            "of truth, preserve its task order, and run its verification before finishing. If the ",
            "canonical revision changes, stop and report the conflict instead of silently executing ",
            "another revision.\n\nCanonical Markdown:\n# Plan\n\nShip plan events.\n\n## Steps\n",
            "- [completed] Emit plan event.\n- [pending] Verify fixtures.\n\n## Verification commands\n",
            "- cargo test -p harn-serve acp\n\nApproval: unrequested"
        )
    );
}

#[test]
fn slash_apply_reports_missing_canonical_plan() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-plan".into());

    let notice = run_command(&mut app, &transport, "/apply")
        .expect("apply without plan")
        .expect("notice");
    assert_eq!(
        notice,
        "No canonical plan document to apply. Run /plan first."
    );
    assert!(
        req_rx.try_recv().is_err(),
        "missing latest plan should not send ACP requests"
    );
}

#[test]
fn slash_discard_staged_discards_harn_staged_writes() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".into());

    let notice = run_command(&mut app, &transport, "/discard-staged")
        .expect("discard")
        .expect("notice");
    assert_eq!(notice, "Requested discard of all staged writes.");
    let frame = req_rx.try_recv().expect("discard request");
    assert_eq!(frame["method"], json!("session/fs_discard_staged"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(frame["params"]["paths"].as_array().expect("paths").len(), 0);

    let notice = run_command(
        &mut app,
        &transport,
        "/discard-staged src/main.rs README.md",
    )
    .expect("discard paths")
    .expect("notice");
    assert_eq!(notice, "Requested discard of 2 staged path(s).");
    let frame = req_rx.try_recv().expect("discard request");
    assert_eq!(frame["method"], json!("session/fs_discard_staged"));
    assert_eq!(frame["params"]["sessionId"], json!("sess-1"));
    assert_eq!(
        frame["params"]["paths"],
        json!(["src/main.rs", "README.md"])
    );

    run_command(&mut app, &transport, "/discard-staged --all")
        .expect("discard all")
        .expect("notice");
    let frame = req_rx.try_recv().expect("discard request");
    assert_eq!(frame["method"], json!("session/fs_discard_staged"));
    assert_eq!(frame["params"]["paths"], json!([]));

    let error =
        run_command(&mut app, &transport, "/discard-staged --bogus").expect_err("bad option");
    assert_eq!(
        error,
        "Unknown /discard-staged option '--bogus'. Use /discard-staged [--all|<path> ...]."
    );
}
