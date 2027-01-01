use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use burin_tui_state::{AgentStatus, Overlay, ToolStatus};
use serde_json::{json, Value};

#[test]
fn startup_persistence_probe_sets_typed_failure_and_sticky_notice() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    std::fs::write(root.path().join(".burin"), b"path collision").expect("collision file");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.session_id = Some("session-persistence-failure".to_string());

    app.initialize_session_persistence();

    match &app.persistence_state {
        ConversationPersistenceState::Failed { stage, reason } => {
            assert_eq!(*stage, ConversationPersistenceFailureStage::StartupProbe);
            assert!(!reason.trim().is_empty());
        }
        state => panic!("expected typed persistence failure, got {state:?}"),
    }
    assert!(app
        .notice_text()
        .is_some_and(|notice| notice.contains("can't save conversations")));
    assert!(app
        .ui
        .notice()
        .is_some_and(|notice| matches!(notice.kind, burin_tui_state::NoticeKind::Sticky)));
}

/// The startup notice already names a linked folder, so this adds no second one.
#[cfg(unix)]
#[test]
fn a_linked_records_folder_raises_no_second_persistence_notice() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let (project, other) = (root.path().join("project"), root.path().join("other"));
    std::fs::create_dir(&project).expect("project");
    std::fs::create_dir(&other).expect("other folder");
    std::os::unix::fs::symlink(&other, project.join(".burin")).expect("link");
    let mut app = App::new_with_project_root(project.to_string_lossy().to_string());
    app.session_id = Some("session-linked-records".to_string());

    app.initialize_session_persistence();

    assert!(matches!(
        app.persistence_state,
        ConversationPersistenceState::Failed { .. }
    ));
    assert_eq!(app.notice_text(), None);
    assert_eq!(std::fs::read_dir(&other).expect("other folder").count(), 0);
}

#[test]
fn feedback_write_failure_sets_typed_failure_and_sticky_notice() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    std::fs::write(root.path().join(".burin"), b"path collision").expect("collision file");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.session_id = Some("session-feedback-failure".to_string());
    app.persistence_state = ConversationPersistenceState::Failed {
        stage: ConversationPersistenceFailureStage::TurnWrite,
        reason: "earlier conversation write failed".to_string(),
    };

    let error = app
        .record_feedback("note", "persistence should fail loud")
        .expect_err("feedback sidecar cannot be written through a file collision");
    assert!(!error.trim().is_empty());
    match &app.persistence_state {
        ConversationPersistenceState::Failed { stage, reason } => {
            assert_eq!(*stage, ConversationPersistenceFailureStage::FeedbackWrite);
            assert!(!reason.trim().is_empty());
        }
        state => panic!("expected typed feedback persistence failure, got {state:?}"),
    }
    assert!(app
        .notice_text()
        .is_some_and(|notice| notice.contains("Feedback not saved")));
    assert!(app
        .ui
        .notice()
        .is_some_and(|notice| matches!(notice.kind, burin_tui_state::NoticeKind::Sticky)));
}

#[test]
fn successful_feedback_write_does_not_clear_a_turn_write_failure() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.session_id = Some("session-distinct-persistence-channel".to_string());
    app.persistence_state = ConversationPersistenceState::Failed {
        stage: ConversationPersistenceFailureStage::TurnWrite,
        reason: "conversation write failed".to_string(),
    };

    app.record_feedback("note", "feedback channel remains writable")
        .expect("feedback write succeeds");

    assert!(matches!(
        app.persistence_state,
        ConversationPersistenceState::Failed {
            stage: ConversationPersistenceFailureStage::TurnWrite,
            ..
        }
    ));
}

#[test]
fn agent_message_chunk_streams_cumulative_text() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    // Cumulative chunks (each is the running total).
    assert!(!apply_render_event(&mut app, &chunk("Hel")));
    assert!(!apply_render_event(&mut app, &chunk("Hello")));
    assert!(!apply_render_event(&mut app, &chunk("Hello there")));
    assert!(app.timeline.is_streaming());
    let body = app.timeline.messages().last().unwrap().text.clone();
    assert_eq!(body, "Hello there");
    assert_eq!(app.runtime.status(), AgentStatus::Running);
}

#[test]
fn agent_message_chunk_preserves_runtime_classification() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    let text = r#"Show `look({ file: "Package.swift" })` as an example."#;
    assert!(!apply_render_event(&mut app, &chunk(text)));

    let body = app.timeline.messages().last().unwrap().text.clone();
    assert_eq!(body, text);
}

#[test]
fn agent_message_chunk_preserves_normal_json_answers() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    let text = "Use this JSON: {\"ok\":true,\"next_step\":\"ship\"}";
    assert!(!apply_render_event(&mut app, &chunk(text)));
    let body = app.timeline.messages().last().unwrap().text.clone();
    assert_eq!(body, text);
}

#[test]
fn skill_lifecycle_updates_active_skill_store() {
    let mut app = App::new();

    apply_render_event(
        &mut app,
        &RenderEvent::SkillActivated {
            session_id: "s1".into(),
            name: "zsh-scripting".into(),
            iteration: 1,
            reason: Some("Detected zsh task".into()),
        },
    );
    apply_render_event(
        &mut app,
        &RenderEvent::SkillScopeTools {
            session_id: "s1".into(),
            name: "zsh-scripting".into(),
            allowed_tools: vec!["run".into(), "edit".into()],
        },
    );

    let skills = app.active_skills.items();
    assert_eq!(skills.len(), 1);
    assert_eq!(skills[0].name, "zsh-scripting");
    assert_eq!(skills[0].reason.as_deref(), Some("Detected zsh task"));
    assert_eq!(skills[0].allowed_tools, ["run", "edit"]);

    apply_render_event(
        &mut app,
        &RenderEvent::SkillDeactivated {
            session_id: "s1".into(),
            name: "zsh-scripting".into(),
            iteration: 2,
        },
    );
    assert!(app.active_skills.is_empty());
}

#[test]
fn skill_state_checkpoint_updates_skill_state_store() {
    let mut app = App::new();

    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "burin.skill_state.v1",
                    "kind": "skill_state",
                    "states": [
                        {
                            "name": "zsh-scripting",
                            "state": "shown",
                            "eligible": true,
                            "shown": true,
                            "omitted": false,
                            "loaded": false,
                            "reason": "Detected zsh"
                        },
                        {
                            "name": "python-scripting",
                            "state": "omitted",
                            "eligible": true,
                            "shown": false,
                            "omitted": true,
                            "loaded": false,
                            "omission_reason": "over card budget"
                        }
                    ]
                }
            }),
        ),
    );

    assert_eq!(app.skill_states.len(), 2);
    assert_eq!(app.skill_states[0].name, "python-scripting");
    assert_eq!(app.skill_states[0].state(), "omitted");
    assert_eq!(
        app.skill_states[0].omission_reason.as_deref(),
        Some("over card budget")
    );
    assert_eq!(app.skill_states[1].name, "zsh-scripting");
    assert_eq!(app.skill_states[1].state(), "shown");

    app.activate_skill(
        "zsh-scripting".into(),
        2,
        Some("load_skill returned".into()),
    );
    let zsh = app
        .skill_states
        .iter()
        .find(|state| state.name == "zsh-scripting")
        .expect("zsh state");
    assert!(zsh.loaded);
    assert!(zsh.shown);
    assert_eq!(zsh.reason.as_deref(), Some("Detected zsh"));
    assert_eq!(zsh.iteration, Some(2));
}

#[test]
fn stance_transition_renders_timeline_notice() {
    let mut app = App::new();

    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::StanceTransition {
            session_id: "s1".into(),
            phase: "armed".into(),
            escape_tool: "request_write_access".into(),
            allowed_tools: vec!["look".into(), "run".into()],
            justification: None,
            consent: None,
            reason: Some("Task classified as read-only.".into()),
        },
    ));
    let notice = latest_notice(&app);
    assert!(notice.contains("Read-only stance armed"), "{notice}");
    assert!(notice.contains("Allowed tools: look, run"), "{notice}");
    assert!(notice.contains("Task classified as read-only"), "{notice}");
}

#[test]
fn warning_pipeline_log_renders_redacted_timeline_notice() {
    let mut app = App::new();
    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::PipelineLog {
            session_id: "s1".into(),
            level: "warn".into(),
            message: "OPENAI_API_KEY=synthetic-secret-value".into(),
            fields: None,
        },
    ));
    let notice = latest_notice(&app);
    assert_eq!(notice, "[warn] OPENAI_API_KEY=[redacted]");
}

/// A coded pipeline warning carries its code onto the timeline row and into
/// `/doctor`, which is what lets the renderer fold a run of them and still
/// point at the full list. The code is read from `fields.code`, so a warning
/// whose prose happens to start with a code but whose field is absent stays an
/// ordinary notice.
#[test]
fn coded_pipeline_log_tags_the_notice_and_reaches_doctor() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::PipelineLog {
            session_id: "s1".into(),
            level: "warn".into(),
            message: "HARN-CAP-008: connected host does not serve declared operation editor.open"
                .into(),
            fields: Some(json!({ "code": "HARN-CAP-008" })),
        },
    );
    apply_render_event(
        &mut app,
        &RenderEvent::PipelineLog {
            session_id: "s1".into(),
            level: "warn".into(),
            message: "HARN-CAP-008: prose only, no structured code".into(),
            fields: None,
        },
    );

    let codes: Vec<Option<String>> = app
        .timeline
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => Some(notice.code.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(codes, vec![Some("HARN-CAP-008".to_string()), None]);
    assert!(
        app.startup_diagnostics
            .iter()
            .any(|line| line.contains("editor.open")),
        "the folded line stays reachable from /doctor: {:?}",
        app.startup_diagnostics
    );
    assert!(
        !app.startup_diagnostics
            .iter()
            .any(|line| line.contains("prose only")),
        "an uncoded warning is not a diagnostic: {:?}",
        app.startup_diagnostics
    );
}

#[test]
fn write_access_transition_renders_escape_notice() {
    let mut app = App::new();

    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::StanceTransition {
            session_id: "s1".into(),
            phase: "write_access_granted".into(),
            escape_tool: "request_write_access".into(),
            allowed_tools: vec!["look".into(), "run".into(), "edit".into()],
            justification: Some("Need to patch the failing test.".into()),
            consent: Some("granted".into()),
            reason: None,
        },
    ));
    let notice = latest_notice(&app);
    assert!(
        notice.contains("Write access granted via request_write_access"),
        "{notice}"
    );
    assert!(
        notice.contains("Need to patch the failing test."),
        "{notice}"
    );
}

#[test]
fn error_for_active_prompt_sets_notice_and_finishes() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: json!(7),
            code: -32000,
            message: "Thrown: Error [tool_rejected]: bridged builtin 'evaluate_burin_user_reminder_rules' exceeds execution policy; declare an explicit capability/tool surface instead --> /Users/me/project/Sources/BurinCore/Resources/pipelines/lib/runtime/loop.harn:1822:46 | 1822 | let run = agent_loop(message, system_body, opts)".into(),
            data: None,
        },
    );
    assert!(terminal);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    assert_eq!(
        app.notice_text(),
        Some("Request blocked. Review settings or permissions.")
    );
    let transcript_notice = latest_notice(&app);
    assert!(transcript_notice.contains("configured policy"));
    assert!(transcript_notice.contains("settings or permissions"));
    assert!(!transcript_notice.contains("/restart-harn"));
    assert!(!transcript_notice.contains("tool_rejected"));
    assert!(!transcript_notice.contains("evaluate_burin_user_reminder_rules"));
    assert!(!transcript_notice.contains("/Users/"));
}

#[test]
fn host_bridge_unimplemented_error_is_sanitized_not_raw() {
    // A missing runtime tool needs a restart without exposing bridge internals.
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: json!(7),
            code: -32601,
            message: "error: Thrown: Runtime error: Host error (-32601): host bridge tool 'evaluate_burin_user_reminder_rules' is not implemented by BurinHostResponder\n --> /Users/me/project/Sources/BurinCore/Resources/pipelines/lib/runtime/agent-loop.harn:2536:46\n 2536 |       let effects = evaluate_burin_user_reminder_rules(ctx)\n      |                     ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^".into(),
            data: None,
        },
    );
    assert!(terminal);
    assert_eq!(
        app.notice_text(),
        Some("A required tool is unavailable. Restart the agent runtime.")
    );
    let transcript_notice = latest_notice(&app);
    assert!(transcript_notice.contains("required tool"));
    assert!(transcript_notice.contains("/restart-harn"));
    assert!(!transcript_notice.contains("-32601"));
    assert!(!transcript_notice.contains("BurinHostResponder"));
    assert!(!transcript_notice.contains("evaluate_burin_user_reminder_rules"));
    assert!(!transcript_notice.contains('^'));
    assert!(!transcript_notice.contains("/Users/"));
}

#[test]
fn turn_error_never_touches_composer_input() {
    // Structural guarantee: the composer is input-only. A turn error routes to
    // the transcript notice + status line ONLY; the user's in-progress draft is
    // left exactly as typed, and no error text is ever injected into the input.
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.composer.insert_str("my in-progress draft");
    let draft_before = app.composer.text();

    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: json!(7),
            code: -32601,
            message: "error: Thrown: Runtime error: Host error (-32601): host bridge tool 'evaluate_burin_user_reminder_rules' is not implemented by BurinHostResponder\n --> /Users/me/project/agent-loop.harn:2536:46\n      |       ^^^^".into(),
            data: None,
        },
    );
    assert!(terminal);

    // The draft is untouched, and the composer holds no error/notice text.
    assert_eq!(app.composer.text(), draft_before);
    let composer_text = app.composer.text();
    assert!(!composer_text.contains("Host error"));
    assert!(!composer_text.contains("-32601"));
    assert!(!composer_text.contains("stopped before replying"));
    assert!(!composer_text.contains('^'));

    // The error is present where it belongs: the transcript notice.
    assert!(latest_notice(&app).contains("required tool"));
}

#[test]
fn engine_exited_surfaces_notice() {
    let mut app = App::new();
    app.active_prompt_id = Some(1);
    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::EngineExited {
            reason: Some("panic".into()),
        },
    );
    assert!(terminal);
    assert_eq!(
        app.notice_text(),
        Some("Agent runtime stopped. Restart it and resend.")
    );
    assert!(latest_notice(&app).contains("/restart-harn"));
    assert!(!latest_notice(&app).contains("panic"));
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
}

#[test]
fn plan_keeps_running() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::Plan {
            session_id: "s1".into(),
            plan: json!({}),
            document: None,
        },
    );
    assert_eq!(app.runtime.status(), AgentStatus::Running);
}

#[test]
fn host_request_event_is_inert_to_state() {
    // HostRequest is answered by the loop on the wire, not by the state
    // mapper — so applying it as state is a no-op.
    let mut app = App::new();
    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::HostRequest {
            id: json!(3),
            method: "host/capabilities".into(),
            params: json!({}),
        },
    );
    assert!(!terminal);
    assert!(app.timeline.is_empty());
}

// ---- key → action mapping ----

#[test]
fn prompt_and_skill_overlays_prepare_catalog_data() {
    let mut app = App::new();

    app.open_overlay(Overlay::Prompts);
    assert!(app.picker.is_none());
    assert!(
        app.overlay_data
            .prompts
            .rows
            .iter()
            .any(|row| row.title == "mode/plan-system.harn.prompt"),
        "prompt rows: {:?}",
        app.overlay_data.prompts.rows
    );

    app.open_overlay(Overlay::SkillCatalog);
    assert!(app.picker.is_none());
    assert!(
        app.overlay_data
            .skills
            .rows
            .iter()
            .any(|row| row.title.starts_with("burin:")),
        "skill rows: {:?}",
        app.overlay_data.skills.rows
    );
}

#[test]
fn matrix_supported_tui_slash_commands_do_not_hit_not_wired_fallback() {
    let _fake_harn_temp = crate::core::tests::canonical_tempdir().expect("fake harn temp");
    let _guard = EnvGuard::new(&[
        "BURIN_CREDENTIAL_STORE_PATH",
        "BURIN_HOME",
        "BURIN_HARN_BINARY",
        "BURIN_PORTAL_ROOT",
        "BURIN_PORTAL_URL",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_BINARY",
        "BURIN_PIPELINE_DIR",
        "HOME",
        "USERPROFILE",
    ]);
    // This matrix intentionally dispatches every supported slash command,
    // including `/keys`. Its contract is wiring coverage, not
    // access to the developer's real credential store.
    std::env::set_var("BURIN_SKIP_KEYCHAIN", "1");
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
        std::env::set_var("BURIN_HARN_BINARY", &fake_harn);
        std::env::set_var(
            "BURIN_PIPELINE_DIR",
            repo_root.join("Sources/BurinCore/Resources/pipelines"),
        );
    }

    let matrix: Value = serde_json::from_str(include_str!(
        "../../../../../../spec/cross-surface-feature-matrix.json"
    ))
    .expect("matrix parses");
    let rows = matrix
        .get("slash_commands")
        .and_then(Value::as_array)
        .expect("matrix slash_commands array");

    let mut failures = Vec::new();
    for row in rows {
        let Some(command) = row.get("name").and_then(Value::as_str) else {
            continue;
        };
        let status = row
            .get("tui")
            .and_then(|cell| cell.get("status"))
            .and_then(Value::as_str);
        if status != Some("supported") {
            continue;
        }

        let dir = crate::core::tests::canonical_tempdir().unwrap();
        prepare_matrix_command_environment(dir.path());
        std::env::set_var("HOME", dir.path());
        std::env::set_var("USERPROFILE", dir.path());
        let (transport, _req_rx) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
        app.session_id = Some("matrix-guard-session".into());

        let input = representative_ready_command_input(command);
        let fallback = match run_command(&mut app, &transport, &input) {
            Ok(Some(notice)) if notice.contains("not yet wired in the Rust TUI") => Some(notice),
            Err(error) if error.contains("not yet wired in the Rust TUI") => Some(error),
            _ => None,
        };
        if let Some(message) = fallback {
            failures.push(format!("{command} via `{input}`: {message}"));
        }
    }

    assert!(
        failures.is_empty(),
        "cross-surface matrix marks these TUI slash commands supported, but \
         they still hit the generic fallback:\n{}",
        failures.join("\n")
    );
}

#[test]
fn iteration_end_adopts_harn_run_ledger_for_the_hud() {
    let mut app = App::new();
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    app.project_root = dir.path().to_string_lossy().into_owned();
    let usage_path = burin_tui_util::usage_store::project_usage_store_path(&app.project_root);
    // Harn reports the run's cumulative provider ledger.
    apply_render_event(
        &mut app,
        &agent_event(
            "iteration_end",
            json!({ "iterationInfo": {
                "provider": "openrouter",
                "model": "qwen",
                "run_usage": {
                    "provider_call_count": 1, "input_tokens": 1200, "output_tokens": 300,
                    "cache_read_tokens": 40, "cache_write_tokens": 10,
                    "cost_usd": 0.25, "known_cost_usd": 0.25
                }
            } }),
        ),
    );
    assert!((app.runtime.total_cost_usd() - 0.25).abs() < 1e-9);
    assert_eq!(app.runtime.total_tokens(), 1500);

    // A later iteration reports the larger cumulative ledger.
    apply_render_event(
        &mut app,
        &agent_event(
            "iteration_end",
            json!({ "iterationInfo": {
                "provider": "openrouter",
                "model": "qwen",
                "run_usage": {
                    "provider_call_count": 2, "input_tokens": 3200, "output_tokens": 800,
                    "cache_read_tokens": 95, "cache_write_tokens": 28,
                    "cost_usd": 0.40, "known_cost_usd": 0.40
                }
            } }),
        ),
    );
    assert!((app.runtime.total_cost_usd() - 0.40).abs() < 1e-9);
    assert_eq!(app.runtime.total_tokens(), 4000);
    assert_eq!(app.runtime.usage().llm_calls, 2);

    let records = burin_tui_util::usage_store::read_records(usage_path).expect("usage records");
    assert_eq!(records.len(), 2);
    assert_eq!(records[0].input_tokens, Some(1200));
    assert_eq!(records[0].output_tokens, Some(300));
    assert_eq!(records[0].cache_read_tokens, Some(40));
    assert_eq!(records[0].cache_write_tokens, Some(10));
    assert!((records[0].known_cost_usd - 0.25).abs() < 1e-9);
    assert_eq!(records[0].cost_usd, None);
    assert_eq!(records[1].input_tokens, Some(2000));
    assert_eq!(records[1].output_tokens, Some(500));
    assert_eq!(records[1].cache_read_tokens, Some(55));
    assert_eq!(records[1].cache_write_tokens, Some(18));
    assert!((records[1].known_cost_usd - 0.15).abs() < 1e-9);
    assert_eq!(records[1].cost_usd, None);
}

#[test]
fn escalation_receipt_surfaces_tui_notice() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "burin.escalation_receipt.v1",
                    "verify_failures_before": 3,
                    "to_model": { "provider": "anthropic", "model": "claude-opus-4-8" },
                    "cost": { "actual_cost_usd": 0.04, "dollars_saved_usd": 0.67 }
                }
            }),
        ),
    );
    let notice = app.notice_text().expect("escalation notice");
    assert!(notice.contains("anthropic/claude-opus-4-8"), "{notice}");
    assert!(notice.contains("3 failed verify runs"), "{notice}");
    assert!(notice.contains("$0.6700"), "{notice}");
}

#[test]
fn loop_stuck_surfaces_advisory_notice_without_acting() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &agent_event(
            "loop_stuck",
            json!({
                "message": "same replace_range retried 4 times",
                "pattern": "repeated_edit"
            }),
        ),
    );
    let notice = app.notice_text().expect("loop_stuck notice");
    assert!(notice.contains("Possible loop detected"), "{notice}");
    assert!(notice.contains("repeated_edit"), "{notice}");
    assert!(
        notice.contains("same replace_range retried 4 times"),
        "{notice}"
    );
    // Advisory only: no approval modal, no spend mutation, status untouched.
    assert!(app.approval.is_none());
    assert_eq!(app.runtime.total_cost_usd(), 0.0);
}

#[test]
fn loop_stuck_terminal_handoff_notice_does_not_claim_advisory() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &agent_event(
            "loop_stuck",
            json!({
                "action": "handoff",
                "terminal": true,
                "message": "same verify failure persisted",
                "pattern": "no_progress_terminator"
            }),
        ),
    );
    let notice = app.notice_text().expect("loop_stuck notice");
    assert!(notice.contains("Stuck repair handoff"), "{notice}");
    assert!(notice.contains("no_progress_terminator"), "{notice}");
    assert!(notice.contains("run stopped"), "{notice}");
    assert!(!notice.contains("not stopped"), "{notice}");
}

#[test]
fn unknown_agent_event_kind_is_inert() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &agent_event("tool_call_audit", json!({ "toolName": "read" })),
    );
    assert!(app.approval.is_none());
    assert_eq!(app.runtime.total_cost_usd(), 0.0);
}

#[test]
fn non_natural_agent_terminal_surfaces_human_notice_not_raw_code() {
    // F3: a non-natural terminal must leave the user with a plain-language
    // explanation, never a silent stop or the raw machine `kind`.
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": { "kind": "policy_no_progress" }
                }
            }),
        ),
    );
    let notice = app.notice_text().expect("terminal notice");
    assert!(notice.contains("not making progress"), "{notice}");
    assert!(!notice.contains("policy_no_progress"), "{notice}");
    assert!(!notice.contains("agent_terminal"), "{notice}");
}

/// bc#5347: the stop notice's cause clause is read off the turn the user just
/// watched, so it cannot contradict what actually happened on screen.
#[test]
fn agent_terminal_notice_reports_this_turns_tool_calls_not_a_fixed_story() {
    let no_progress = &agent_event(
        "typed_checkpoint",
        json!({
            "checkpoint": {
                "schema": "harn.agent_terminal.v1",
                "terminal": { "kind": "policy_no_progress" }
            }
        }),
    );

    // Every call parsed and ran: the notice must say so, not blame parsing.
    let mut clean = App::new();
    apply_render_event(
        &mut clean,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: "read".into(),
            raw_input: None,
        },
    );
    apply_render_event(
        &mut clean,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: Some("read".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
    );
    apply_render_event(&mut clean, no_progress);
    let notice = clean.notice_text().expect("terminal notice");
    assert!(notice.contains("ran normally"), "{notice}");
    assert!(!notice.contains("could not be read"), "{notice}");

    // A denied call is named as a denial, not as a parse failure.
    let mut denied = App::new();
    apply_render_event(
        &mut denied,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: Some("bash".into()),
            status: "failed".into(),
            raw_input: None,
            raw_output: None,
            error_category: Some("permission_denied".into()),
            mutation_status: None,
        },
    );
    apply_render_event(&mut denied, no_progress);
    let notice = denied.notice_text().expect("terminal notice");
    assert!(
        notice.contains("denied by the current permission policy"),
        "{notice}"
    );
}

/// A stop the permission policy caused must not be reported as a crash.
///
/// The checkpoint below is the one a founder dogfood session produced on
/// 2026-08-31 in an untrusted worktree: two denied writes ended the turn, and
/// the humanizer keyed on `kind` alone rendered it "internal reason: runtime
/// error". That reading sends a user to a bug report; the truth sends them to
/// /trust. The class outranks the kind.
#[test]
fn tool_policy_terminal_names_the_policy_not_a_runtime_error() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let trust_ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &trust_ledger);

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": {
                        "kind": "runtime_error",
                        "reason": "repeated_non_retryable_denial",
                        "terminalClass": "tool_policy_rejected",
                        "message": "The same non-retryable tool denial occurred twice consecutively."
                    }
                }
            }),
        ),
    );
    let notice = app.notice_text().expect("terminal notice");
    assert!(
        notice.contains("denied by the permission policy"),
        "the stop must be named a policy decision: {notice}"
    );
    assert!(
        !notice.contains("runtime error"),
        "a policy stop must never read as a crash: {notice}"
    );
    assert!(
        notice.contains("/trust"),
        "an untrusted workspace is the denial's cause, so the remedy belongs here: {notice}"
    );
}

/// The trust hint is read off the policy in force, not pattern-matched out of
/// the checkpoint — which never names a rule. In a trusted workspace the same
/// checkpoint must point at the rule list instead of at /trust.
#[test]
fn tool_policy_terminal_in_a_trusted_workspace_points_at_the_rules() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let trust_ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &trust_ledger);

    let root = dir.path().to_string_lossy().into_owned();
    burin_tui_permissions::run_trust(&root, &burin_tui_permissions::ActionArgs::default())
        .expect("trust the workspace");

    let mut app = App::new_with_project_root(root);
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": {
                        "kind": "runtime_error",
                        "terminalClass": "tool_policy_rejected"
                    }
                }
            }),
        ),
    );
    let notice = app.notice_text().expect("terminal notice");
    assert!(
        notice.contains("denied by the permission policy"),
        "{notice}"
    );
    assert!(
        !notice.contains("/trust"),
        "a trusted workspace must not be told to trust itself: {notice}"
    );
    assert!(notice.contains("/permissions list"), "{notice}");
}

/// bc#10615: the privacy setting refused a model route, Harn folded that into
/// the permission-policy class, and the person was told a tool call was
/// denied and sent to `/permissions`. The typed refusal on `iteration_end`
/// decides the words. Frames are the ones a live OpenRouter route produced.
#[test]
fn a_privacy_refused_model_request_names_the_privacy_setting() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    apply_render_event(
        &mut app,
        &agent_event(
            "iteration_end",
            json!({
                "iterationInfo": {
                    "provider": "openrouter",
                    "model": "openai/gpt-5.6-sol",
                    "provider_error": {
                        "category": "egress_blocked",
                        "reason": "policy_denied",
                        "code": "inference_boundary.training_unknown",
                        "rule": "inference_boundary.training_unknown",
                        "provider": "openrouter",
                        "model": "openai/gpt-5.6-sol",
                        "retryable": false
                    }
                }
            }),
        ),
    );
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": {
                        "kind": "runtime_error",
                        "reason": "policy_blocked",
                        "terminalClass": "tool_policy_rejected",
                        "message": "inference_boundary.training_unknown: no verified no-training fact for openrouter/openai/gpt-5.6-sol"
                    }
                }
            }),
        ),
    );
    let notice = app.notice_text().expect("terminal notice");
    assert!(
        notice
            .contains("privacy setting does not allow requests to `openrouter/openai/gpt-5.6-sol`"),
        "{notice}"
    );
    assert!(
        notice.contains("/model") && notice.contains("/settings"),
        "{notice}"
    );
    assert!(!notice.contains("permission policy"), "{notice}");
}

/// The turn's stop explanation must survive the frame that settles the turn.
///
/// Harn sends the terminal checkpoint and then a `Response` for the same prompt.
/// The response marks the turn Completed and raises the turn-end convergence
/// verdict, which is an ordinary transient notice — and a transient notice
/// replaces a sticky one in the status bar. So the honest "denied by the
/// permission policy" line the checkpoint just raised was overwritten a
/// millisecond later by "1 file changed, not verified", and the user was left
/// with a status line that never mentions why the agent stopped.
#[test]
fn a_settling_response_does_not_overwrite_the_policy_stop_explanation() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let trust_ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &trust_ledger);

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.active_prompt_id = Some(7);
    // An edit landed before the denial, so the turn has a convergence verdict to
    // report. Without one the overwrite cannot happen and the test would pass
    // vacuously.
    super::stage_review_diff(&mut app, "t1", "src/lib.rs");
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": {
                        "kind": "runtime_error",
                        "reason": "repeated_non_retryable_denial",
                        "terminalClass": "tool_policy_rejected",
                        "message": "The same non-retryable tool denial occurred twice consecutively."
                    }
                }
            }),
        ),
    );
    assert!(
        app.notice_text()
            .is_some_and(|notice| notice.contains("denied by the permission policy")),
        "the checkpoint must raise the policy stop first"
    );

    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({}),
        },
    );

    let notice = app
        .notice_text()
        .expect("the stop explanation must survive");
    assert!(
        notice.contains("denied by the permission policy"),
        "the settling response must not replace why the agent stopped: {notice}"
    );
    // The convergence verdict is not discarded — it is still written to the
    // transcript, it just no longer evicts the stop from the status bar.
    assert!(
        app.timeline.items().iter().any(|item| matches!(
            &item.kind,
            burin_tui_state::TimelineKind::Notice(notice)
                if notice.text.contains("not verified")
        )),
        "the convergence verdict must still reach the transcript"
    );
}

/// A turn that stopped normally still gets its convergence verdict in the
/// status bar. The guard above suppresses the status-bar copy only for a turn
/// that ended on a terminal stop, so this pins that it is not unconditional.
#[test]
fn an_ordinary_completed_turn_still_shows_the_convergence_verdict() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    super::stage_review_diff(&mut app, "t1", "src/lib.rs");
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: json!(7),
            result: json!({}),
        },
    );
    let notice = app.notice_text().expect("convergence notice");
    assert!(notice.contains("not verified"), "{notice}");
}

#[test]
fn natural_agent_terminal_is_inert() {
    // A natural completion is not a failure; it must not raise a notice.
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &agent_event(
            "typed_checkpoint",
            json!({
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": { "kind": "natural" }
                }
            }),
        ),
    );
    assert!(app.notice_text().is_none());
}

#[test]
fn iteration_start_labels_the_pre_first_token_wait() {
    // An iteration can still be preparing locally, so do not claim that the
    // model is running or waiting for capacity before dispatch is observed.
    let mut app = App::new();
    app.runtime.mark_running(None);
    apply_render_event(
        &mut app,
        &agent_event("iteration_start", json!({ "iteration": 1 })),
    );
    let header = app
        .runtime
        .running_header(std::time::Instant::now())
        .expect("running header");
    assert_eq!(header.phase.as_deref(), Some("Preparing response"));
}

/// The live shape behind "…to finish:The command has completed…": Harn's
/// cumulative text for the second model call extends the first with no
/// separator. The new iteration opens a new segment, so the reply reads as its
/// own paragraph and the earlier one loses its caret.
#[test]
fn a_new_model_call_starts_a_new_text_segment() {
    let mut app = App::new();
    app.runtime.mark_running(None);
    apply_render_event(&mut app, &chunk("Now I'll wait for the command to finish:"));
    apply_render_event(
        &mut app,
        &agent_event("iteration_start", json!({ "iteration": 2 })),
    );
    apply_render_event(
        &mut app,
        &chunk("Now I'll wait for the command to finish:The last line was step 6."),
    );
    let segments: Vec<(String, bool)> = app
        .timeline
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Message(message)
                if message.role == burin_tui_state::MessageRole::Assistant =>
            {
                Some((message.text.clone(), message.streaming))
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        segments,
        vec![
            (
                "Now I'll wait for the command to finish:".to_string(),
                false
            ),
            ("The last line was step 6.".to_string(), true),
        ]
    );
}

#[test]
fn slash_command_ok_notice_defaults_to_transient() {
    // The default `set_ui_notice(Some(..))` path — used by every slash-command
    // `Ok(Some(msg))` confirmation — produces an auto-clearing transient notice.
    let mut app = App::new();
    app.set_ui_notice(Some("Notifications enabled".to_string()));
    assert_eq!(app.notice_text(), Some("Notifications enabled"));
    assert!(
        app.has_active_transient_notice(),
        "confirmations must be transient so they auto-fade"
    );
}

#[test]
fn error_notice_is_sticky() {
    // Errors/warnings route through the sticky setter and never auto-clear.
    let mut app = App::new();
    app.set_ui_notice_sticky(Some("MCP auth error: nope".to_string()));
    assert_eq!(app.notice_text(), Some("MCP auth error: nope"));
    assert!(
        !app.has_active_transient_notice(),
        "errors must be sticky so they persist until replaced"
    );
    // The on-input sweep leaves a sticky error in place.
    assert!(!app.clear_transient_notice_on_input());
    assert_eq!(app.notice_text(), Some("MCP auth error: nope"));
}

/// §B (burin#2244): the streaming announcement spelling `tool-call_<hex>` and
/// the executed spelling `call_<hex>` are the SAME call. The interactive
/// timeline must key both under the shared deduped id
/// (`session_core::tool_call_dedup_key`) so ONE entry is promoted to completed,
/// instead of leaving a stuck pending `tool-`-prefixed twin. Before this fix the
/// interactive fold keyed by the RAW id and produced two timeline entries.
#[test]
fn tool_call_dual_id_spellings_collapse_to_one_timeline_entry() {
    let mut app = App::new();
    // Provider transport announces the streaming call under the `tool-` prefix.
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "tool-call_a1b2".into(),
            tool_name: "edit".into(),
            raw_input: None,
        },
    );
    // The executed lifecycle rides the bare provider id (same hex).
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "call_a1b2".into(),
            tool_name: None,
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(json!({ "summary": "Edited a.rs" })),
            error_category: None,
            mutation_status: None,
        },
    );

    assert_eq!(
        app.timeline.tool_calls().count(),
        1,
        "one executed call under two id spellings is one timeline entry"
    );
    let entry = app
        .timeline
        .tool_call("call_a1b2")
        .expect("entry keyed under the deduped id");
    assert_eq!(entry.name, "edit", "the announcement's name survives");
    assert_eq!(entry.status, ToolStatus::Ok, "the entry reached completion");
    assert!(
        app.timeline.tool_call("tool-call_a1b2").is_none(),
        "no stuck `tool-`-prefixed twin remains"
    );
}
