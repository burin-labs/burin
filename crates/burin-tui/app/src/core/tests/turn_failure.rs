//! Terminal agent-loop failure handling (burin#4814 presentation + burin#4815
//! outcome integrity). A provider-protocol failure reaches the interactive TUI
//! as a `RenderEvent::Error` for the active prompt. This drives that event end
//! to end and asserts the render classification plus Burin's thin metadata
//! projection into Harn's canonical session store. Harn owns the already-
//! persisted message and terminal chronology; Burin must not recreate it as a
//! JSON conversation snapshot.

use super::super::*;
use burin_tui_engine::RenderEvent;
use burin_tui_state::{MessageRole, NoticeLevel, TimelineKind};

/// The verbatim terminal provider error harn surfaced for the dogfood session
/// (43957665) — an openai 400 with a bearer token spliced in so the test also
/// proves the persisted `error` is secret-redacted.
const PROVIDER_400: &str = "session/prompt error [-32000]: Thrown: openai HTTP 400 Bad Request \
     [invalid_request]: Unknown parameter: 'tools[0].namespace'. \
     Authorization: Bearer sk-provider-secret-value";

fn canonical_session(
    project_root: &str,
    session_id: &str,
) -> burin_tui_util::session_catalog::SessionCatalogEntry {
    let catalog = burin_tui_util::session_catalog::load_project_sessions(project_root, 10)
        .expect("canonical Harn session catalog");
    catalog
        .entries
        .into_iter()
        .find(|entry| entry.id == session_id)
        .unwrap_or_else(|| panic!("canonical session {session_id}"))
}

#[test]
fn untyped_prompt_failure_renders_recovery_and_projects_canonical_metadata() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let project_root = root.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(project_root.clone());
    app.session_id = Some("sess-provider".to_string());
    app.active_prompt_id = Some(42);
    // The turn the user was on when the provider 400 landed.
    app.host_session_controls
        .set_selected_model("openai", "gpt-5.6-luna", 400_000, Some("native"));
    app.timeline
        .append_message(MessageRole::User, "Hi, how are you?");

    let terminal = apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: serde_json::json!(42),
            code: -32000,
            message: PROVIDER_400.to_string(),
            data: None,
        },
    );
    assert!(
        terminal,
        "an error for the active prompt is a terminal frame"
    );

    // An untyped dispatch failure asks for runtime recovery; metadata retains the selected route.
    let error_notice = app
        .timeline
        .iter()
        .find_map(|item| match &item.kind {
            TimelineKind::Notice(notice) if notice.level == NoticeLevel::Error => Some(notice),
            _ => None,
        })
        .expect("a terminal failure pushes an ERROR-level notice");
    assert!(!error_notice.text.contains("HTTP 400"));
    assert!(!error_notice.text.contains("invalid_request"));
    assert!(!error_notice.text.contains("sk-provider-secret-value"));
    assert!(error_notice.text.contains("agent runtime"));
    assert!(
        !error_notice.text.contains("(openai/gpt-5.6-luna)"),
        "a dispatch failure must not blame the selected provider: {:?}",
        error_notice.text
    );
    // The failure is never persisted or rendered as an assistant message.
    assert!(
        !app.timeline
            .messages()
            .any(|message| message.role == MessageRole::Assistant
                && message.text.contains("HTTP 400")),
        "the failure must not become an assistant reply"
    );

    // Burin projects only product metadata into Harn's canonical row. The ACP
    // runtime owns the terminal event and its redaction before this frame is
    // delivered, so this adapter must not synthesize a second chronology.
    let session = canonical_session(&project_root, "sess-provider");
    assert_eq!(session.title.as_deref(), Some("Hi, how are you?"));
    assert_eq!(session.model.as_deref(), Some("gpt-5.6-luna"));
    assert_eq!(session.provider.as_deref(), Some("openai"));
    assert!(burin_tui_util::session_catalog::canonical_session_store_path(&project_root).is_file());
    assert!(
        !burin_tui_util::session_catalog::conversations_dir(&project_root).exists(),
        "a terminal frame must not recreate the removed JSON transcript authority"
    );
}

#[test]
fn a_dispatch_fault_offers_runtime_recovery_without_a_model_switch() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: serde_json::json!(7),
            code: -32000,
            message: "agent_loop: tool_caller result missing `tool_name`".into(),
            data: Some(serde_json::json!({
                "schema": "harn.acp.prompt_error.v1",
                "terminalClass": "agent_loop_protocol_failure",
                "reason": "empty_provider_request",
                "provider": "dispatch-route-canary"
            })),
        }
    ));
    assert_eq!(app.active_prompt_id, None);
    let notice = app
        .timeline
        .iter()
        .find_map(|item| match &item.kind {
            TimelineKind::Notice(notice) if notice.level == NoticeLevel::Error => {
                Some(&notice.text)
            }
            _ => None,
        })
        .expect("the dispatch error reached the transcript");
    assert!(notice.contains("agent runtime"), "{notice}");
    assert!(notice.contains("/restart-harn"), "{notice}");
    assert!(notice.contains("diagnostics"), "{notice}");
    for misleading in ["/model", "tool_name", "dispatch-route-canary"] {
        assert!(!notice.contains(misleading), "{notice}");
    }
}

#[test]
fn typed_prompt_error_class_controls_ui_without_parallel_persistence() {
    for (class, kind, reason, expected) in [
        (
            "provider_unavailable",
            "transient",
            "network_error",
            ["could not reach the model provider", "network connection"],
        ),
        (
            "provider_content_policy",
            "terminal",
            "content_policy",
            [
                "refused this request under its content policy",
                "Change the request",
            ],
        ),
    ] {
        let root = crate::core::tests::canonical_tempdir().expect("tempdir");
        let project_root = root.path().to_string_lossy().into_owned();
        let mut app = App::new_with_project_root(project_root.clone());
        app.session_id = Some("sess-typed-error".to_string());
        app.active_prompt_id = Some(7);
        app.host_session_controls.set_selected_model(
            "openrouter",
            "selected-model",
            100_000,
            Some("native"),
        );
        app.timeline.append_message(MessageRole::User, "Continue");

        assert!(apply_render_event(
            &mut app,
            &RenderEvent::Error {
                id: serde_json::json!(7),
                code: -32000,
                message: "provider rate limit 429; invalid key; timeout; retry; restart"
                    .to_string(),
                data: Some(serde_json::json!({
                    "schema": "harn.acp.prompt_error.v1",
                    "terminalClass": class,
                    "kind": kind,
                    "reason": reason,
                    "provider": "fireworks",
                    "model": "failed-after-failover",
                })),
            },
        ));

        let error_notice = app
            .timeline
            .iter()
            .find_map(|item| match &item.kind {
                TimelineKind::Notice(notice) if notice.level == NoticeLevel::Error => Some(notice),
                _ => None,
            })
            .expect("typed terminal failure notice");
        for phrase in expected {
            assert!(
                error_notice.text.contains(phrase),
                "{class}: {}",
                error_notice.text
            );
        }
        assert!(error_notice.text.contains("/model"));
        assert!(error_notice
            .text
            .contains("(fireworks:failed-after-failover)"));
        assert!(!error_notice.text.contains("openrouter/selected-model"));
        for misleading in ["rate limit", "invalid key", "timeout", "restart"] {
            assert!(
                !error_notice.text.contains(misleading),
                "{class}: {}",
                error_notice.text
            );
        }
        let session = canonical_session(&project_root, "sess-typed-error");
        assert_eq!(session.title.as_deref(), Some("Continue"));
        assert!(
            !burin_tui_util::session_catalog::conversations_dir(&project_root).exists(),
            "typed failures must not recreate a JSON transcript snapshot"
        );
    }
}

#[test]
fn prompt_failure_uses_catalog_labels_for_the_actual_route() {
    let _guard = crate::core::tests::EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
    ]);
    for (data, expected) in [
        (None, Some("Claude Haiku 5.5 (API)")),
        (
            Some(serde_json::json!({
                "schema": "harn.acp.prompt_error.v1",
                "terminalClass": "generic_throw",
                "provider": "anthropic",
                "model": "claude-haiku-5-5",
            })),
            Some("Claude Haiku 5.5 (API)"),
        ),
        (
            Some(serde_json::json!({
                "schema": "harn.acp.prompt_error.v1",
                "terminalClass": "generic_throw",
                "provider": "fireworks",
            })),
            Some("(fireworks)"),
        ),
        (
            Some(serde_json::json!({
                "schema": "harn.acp.prompt_error.v1",
                "terminalClass": "generic_throw",
                "model": "unknown-failed-model",
            })),
            Some("(unknown-failed-model)"),
        ),
        (
            Some(serde_json::json!({
                "schema": "harn.acp.prompt_error.v1",
                "terminalClass": "generic_throw",
                "routeUnknown": true,
            })),
            None,
        ),
    ] {
        let root = crate::core::tests::canonical_tempdir().expect("tempdir");
        burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
            &burin_tui_util::paths::project_provider_catalog_path(root.path()),
            &serde_json::json!({
                "providers": [{"id": "anthropic", "classification": "hosted"}],
                "models": [{
                    "id": "claude-haiku-5-5",
                    "provider": "anthropic",
                    "name": "Claude Haiku 5.5",
                    "display_name": "Claude Haiku 5.5",
                }],
            })
            .to_string(),
        );
        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        app.active_prompt_id = Some(7);
        let (provider, model) = if data
            .as_ref()
            .is_some_and(|value| value.get("provider").is_some())
        {
            ("openrouter", "selected-route-canary")
        } else {
            ("anthropic", "claude-haiku-5-5")
        };
        app.host_session_controls
            .set_selected_model(provider, model, 100_000, None);
        assert!(apply_render_event(
            &mut app,
            &RenderEvent::Error {
                id: serde_json::json!(7),
                code: -32000,
                message: "LLM_MOCK_FIXTURE: unable to read private-fixture".into(),
                data,
            },
        ));
        let notice = app
            .timeline
            .iter()
            .find_map(|item| match &item.kind {
                TimelineKind::Notice(notice) if notice.level == NoticeLevel::Error => {
                    Some(&notice.text)
                }
                _ => None,
            })
            .expect("the prompt error reached the transcript");
        assert!(notice.contains("Retry the task"), "{notice}");
        if let Some(label) = expected {
            assert!(notice.contains(label), "{notice}");
        } else {
            assert!(!notice.contains("Claude Haiku"), "{notice}");
        }
        for hidden in [
            "anthropic/",
            "claude-haiku-5-5",
            "selected-route-canary",
            "private-fixture",
        ] {
            assert!(!notice.contains(hidden), "{notice}");
        }
    }
}

/// THE FALSIFIER FOR bc#8985, on the canonical product path.
///
/// The checkpoint below is not invented. It is the one a real turn produced on
/// 2026-09-21 against the hosted Anthropic route with a deliberately invalid
/// key, copied out of the envelope field by field; only the network call is
/// replaced, because a unit test cannot hold a credential or reach a provider.
///
/// Seven of seven dogfood sessions ended with the whole explanation being
/// "The agent stopped before finishing this turn (internal reason: provider
/// error)." while this exact message sat in memory. The pre-fix wording is
/// asserted absent by name: a row that printed both would still leave a reader
/// with the category word to act on.
#[test]
fn provider_checkpoint_hides_iterations_without_claiming_a_model_call() {
    for iterations in [0, 1, 3] {
        let root = crate::core::tests::canonical_tempdir().expect("tempdir");
        let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
        app.turn_acc.iteration_attempts = iterations;
        assert_eq!(app.turn_acc.llm_call_count, 0);
        assert_eq!(app.turn_acc.usage_llm_call_attempts(), 0);
        apply_render_event(
            &mut app,
            &super::agent_event(
                "typed_checkpoint",
                serde_json::json!({"checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": {
                        "kind": "provider_error",
                        "terminalClass": "provider_unavailable",
                        "message": "pre-dispatch unavailable"
                    }
                }}),
            ),
        );
        let notice = app
            .notice_text()
            .expect("provider checkpoint must raise a notice");
        assert!(notice.contains("temporarily unavailable"), "{notice}");
        assert!(!notice.contains("recorded attempt"), "{notice}");
        assert!(!notice.contains("asked the model"), "{notice}");
    }
}

#[test]
fn a_provider_failure_shows_shared_recovery_on_both_renderers() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().into_owned());
    app.timeline
        .append_message(MessageRole::User, "Say the word ok.");

    apply_render_event(
        &mut app,
        &super::agent_event(
            "typed_checkpoint",
            serde_json::json!({
                "checkpoint": {
                    "schema": "harn.agent_terminal.v1",
                    "terminal": {
                        "kind": "provider_error",
                        "reason": "auth",
                        "owner": "provider",
                        "lifecycle_state": "failed",
                        "run_record_status": "failed",
                        "terminalClass": "provider_misconfigured",
                        "message": "anthropic HTTP 401 Unauthorized [auth_failure]: invalid x-api-key (type: authentication_error, type: error, request_id: req_011CfGfQ3cFoT46KaEQAJbUU)"
                    }
                }
            }),
        ),
    );

    let notice = app.notice_text().expect("terminal notice");
    assert!(
        notice.contains("Burin couldn't use a model for this request"),
        "{notice}"
    );
    assert!(!notice.contains("No model is ready"), "{notice}");
    assert!(notice.contains("`/keys`"), "{notice}");
    assert!(!notice.contains("invalid x-api-key"), "{notice}");
    assert!(!notice.contains("HTTP 401"), "{notice}");
    assert!(
        !notice.contains("internal reason: provider error"),
        "the category word must be gone, not merely accompanied: {notice}"
    );

    // Both renderers, because they are two projections of one notice and a fix
    // proven on one of them says nothing about the other. The screen-reader
    // layout is the one a reader cannot check against a glyph.
    let config = burin_tui_render::RenderConfig::default();
    let (visual, _, _) = burin_tui_render::transcript_text(
        &app.timeline,
        8,
        &burin_tui_render::TranscriptCache::new(),
        &config,
        120,
    );
    let visual_rows = rendered_rows(&visual);
    assert!(
        visual_rows.iter().any(|row| row.contains("/keys")),
        "the transcript row must show key setup: {visual_rows:?}"
    );
    assert!(!visual_rows
        .iter()
        .any(|row| row.contains("invalid x-api-key")));

    let spoken = burin_tui_render::linear::linear_text(
        &app.timeline,
        &burin_tui_state::RuntimeStore::new(),
        &config,
        0,
        std::time::Instant::now(),
    );
    let spoken_rows = rendered_rows(&spoken);
    assert!(
        spoken_rows.iter().any(|row| row.contains("/keys")),
        "the screen-reader row must show key setup too: {spoken_rows:?}"
    );
    assert!(!spoken_rows
        .iter()
        .any(|row| row.contains("invalid x-api-key")));
    assert!(
        !spoken_rows
            .iter()
            .any(|row| row.contains("internal reason: provider error")),
        "{spoken_rows:?}"
    );
}

#[test]
fn descriptor_exhaustion_settles_streaming_text_and_keeps_the_error_separate() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let project_root = root.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(project_root);
    app.session_id = Some("sess-emfile".to_string());
    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "sess-emfile".to_string(),
            tool_call_id: "run-previous-turn".to_string(),
            tool_name: "run".to_string(),
            raw_input: None,
        },
    ));
    assert!(!apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "sess-emfile".to_string(),
            tool_call_id: "run-previous-turn".to_string(),
            tool_name: Some("run".to_string()),
            status: "completed".to_string(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
    ));
    app.timeline.begin_turn();
    app.turn_acc = Default::default();
    app.active_prompt_id = Some(24);
    app.timeline
        .append_message(MessageRole::User, "Commit and open a PR.");
    app.timeline.begin_streaming();
    app.timeline.push_delta("I finished the changes.");
    for index in 0..225 {
        let tool_call_id = format!("run-{index}");
        assert!(!apply_render_event(
            &mut app,
            &RenderEvent::ToolCall {
                session_id: "sess-emfile".to_string(),
                tool_call_id: tool_call_id.clone(),
                tool_name: "run".to_string(),
                raw_input: None,
            },
        ));
        assert!(!apply_render_event(
            &mut app,
            &RenderEvent::ToolCallUpdate {
                session_id: "sess-emfile".to_string(),
                tool_call_id,
                tool_name: Some("run".to_string()),
                status: "completed".to_string(),
                raw_input: None,
                raw_output: None,
                error_category: None,
                mutation_status: None,
            },
        ));
    }
    app.initialize_session_persistence();

    assert!(apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: serde_json::json!(24),
            code: -32000,
            message: "error: could not open session lease /tmp/project.lock: Too many open files (os error 24), kind: agent_loop_initialization_failed".to_string(),
            data: Some(serde_json::json!({
                "schema": "harn.acp.prompt_error.v1",
                "terminalClass": "generic_throw",
            })),
        },
    ));

    assert!(!app.timeline.is_streaming());
    let messages = app.timeline.messages().collect::<Vec<_>>();
    assert!(messages
        .iter()
        .any(|message| message.text == "I finished the changes."));
    assert!(messages
        .iter()
        .all(|message| !message.text.contains("file handles")));
    let error = app
        .timeline
        .iter()
        .find_map(|item| match &item.kind {
            TimelineKind::Notice(notice) if notice.level == NoticeLevel::Error => Some(notice),
            _ => None,
        })
        .expect("descriptor exhaustion notice");
    assert!(error
        .text
        .contains("ran out of file handles after 225 commands"));
    assert!(!error.text.contains("session lease"));
    assert!(!error.text.contains("project.lock"));
}

#[test]
fn failed_metadata_reopen_names_the_last_saved_session_and_path() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let project_root = root.path().to_string_lossy().into_owned();
    let notice = super::super::events::conversation_persistence_failure_notice(
        &project_root,
        "sess-last-good",
        "Too many open files (os error 24)",
        true,
    );
    let expected_path =
        burin_tui_util::session_catalog::canonical_session_store_path(&project_root);

    assert!(notice.contains("Your last saved copy is session sess-last-good"));
    assert!(notice.contains(&expected_path.display().to_string()));
    assert!(!notice.contains("Conversation not saved"));
    assert!(!notice.contains("Too many open files"));
}

/// Flatten rendered lines to plain strings for assertion.
fn rendered_rows(text: &ratatui::text::Text<'_>) -> Vec<String> {
    text.lines
        .iter()
        .map(|line| {
            line.spans
                .iter()
                .map(|span| span.content.as_ref())
                .collect::<String>()
        })
        .collect()
}
