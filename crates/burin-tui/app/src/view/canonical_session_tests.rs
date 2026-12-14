//! Overlay proofs that need a real Harn canonical session store.
use super::tests::{draw_to_backend, ViewFixture};
use super::ViewModel;
use crate::core::{
    CatalogPane, CatalogPaneRow, ChannelPaneRow, OverlayData, SubagentHandoffPane,
    SubagentNestedHandoffRow, SubagentPane, SubagentPaneRow,
};
use burin_tui_state::{MessageRole, Overlay};

struct CanonicalSessionFixture {
    _dir: tempfile::TempDir,
    project_root: String,
}

fn seed_canonical_session(
    session_id: &str,
    title: &str,
    provider: &str,
    model: &str,
    messages: &[(&str, &str)],
) -> CanonicalSessionFixture {
    use harn_session_store::{AppendEvent, SessionEventKind, SessionStore, SqliteSessionStore};

    let dir = tempfile::tempdir().expect("canonical session store directory");
    let project_root = dir.path().to_string_lossy().into_owned();
    burin_tui_util::conversation_store::persist_interactive_session_open(
        &project_root,
        &burin_tui_util::conversation_store::InteractiveConversationSeed {
            session_id,
            parent_session_id: None,
            title: Some(title),
            provider,
            model,
            source: "test",
        },
    )
    .expect("persist canonical session metadata");
    let store = SqliteSessionStore::open(
        burin_tui_util::session_catalog::canonical_session_store_path(&project_root),
    )
    .expect("open canonical session store");
    let runtime = tokio::runtime::Runtime::new().expect("tokio runtime");
    for (role, text) in messages {
        runtime
            .block_on(store.append(
                session_id,
                AppendEvent::new(
                    SessionEventKind::Message,
                    serde_json::json!({
                        "transcript_event": {
                            "role": role,
                            "text": text
                        }
                    }),
                ),
            ))
            .expect("append canonical transcript event");
    }
    CanonicalSessionFixture {
        _dir: dir,
        project_root,
    }
}

#[test]
fn snapshot_non_picker_overlay_render_matrix() {
    let mut fixture = ViewFixture::default();
    let session_fixture = seed_canonical_session(
        "sess-1",
        "Provider catalog parity",
        "anthropic",
        "claude-sonnet",
        &[
            ("user", "Fix provider catalog parity"),
            ("assistant", "Provider catalog parity is fixed."),
        ],
    );
    let project_root = session_fixture.project_root.as_str();

    fixture
        .timeline
        .append_message(MessageRole::User, "Fix provider catalog parity");
    fixture
        .timeline
        .append_message(MessageRole::Assistant, "Provider catalog parity is fixed.");
    fixture.timeline.begin_tool_call("tool-1", "run");
    fixture
        .timeline
        .set_tool_input_preview("tool-1", "cargo test -p burin-tui-app");
    fixture
        .timeline
        .finish_tool_call("tool-1", burin_tui_state::ToolStatus::Ok, Some("ok".into()));
    fixture.runtime.record_llm_call(1_024, 256, 0.042);
    fixture.runtime.record_tool_call();
    fixture.overlay_data = OverlayData {
        changelog_lines: vec![
            "Source: crates/burin-tui/CHANGELOG.md".to_string(),
            "## 0.2.0".to_string(),
            "- Added real overlay coverage.".to_string(),
        ],
        prompts: CatalogPane {
            summary: Some("Pipelines root: /tmp/burin/pipelines".to_string()),
            total: 2,
            rows: vec![CatalogPaneRow {
                title: "mode/bootstrap-with-a-long-name-that-wraps.harn.prompt".to_string(),
                detail: "mode | 420 B | Bootstrap prompt detail that wraps cleanly in the viewport"
                    .to_string(),
            }],
            empty_message: "No prompt templates found.".to_string(),
        },
        skills: CatalogPane {
            summary: Some("Roots: 1 active skill root(s)".to_string()),
            total: 1,
            rows: vec![CatalogPaneRow {
                title: "burin:rust-tui-overlay-polish".to_string(),
                detail: "Build focused Ratatui overlay coverage without placeholder copy."
                    .to_string(),
            }],
            empty_message: "No skills found.".to_string(),
        },
        channels: crate::core::ChannelPane {
            session_id: Some("sess-1".to_string()),
            summary: Some("Harn timeline: 2 channel node(s)".to_string()),
            total_channels: 1,
            total_events: 2,
            rows: vec![ChannelPaneRow {
                title: "deploys".to_string(),
                detail: "emits 1 | matches 1 | fanout 1 | subscribers trig-deploy-long-label"
                    .to_string(),
            }],
            empty_message: String::new(),
        },
        subagents: SubagentPane {
            session_id: Some("sess-1".to_string()),
            summary: Some("Source: Harn subagent registry (all)".to_string()),
            total_workers: 1,
            rows: vec![SubagentPaneRow {
                handle: "wkr-alpha".to_string(),
                title: "planner (wkr-alpha)".to_string(),
                detail: "status running | task inspect overlay keyboard and render coverage"
                    .to_string(),
            }],
            last_handoff: Some(SubagentHandoffPane {
                handle: "wkr-middle".to_string(),
                status: "stopped".to_string(),
                summary: "middle found the migration guard".to_string(),
                workspace_anchor: Some("/workspace/middle".to_string()),
                budget: Some("24 token(s)".to_string()),
                confidence: Some("78%".to_string()),
                evidence_refs: vec!["worker_snapshot /tmp/wkr-middle.json".to_string()],
                nested: vec![SubagentNestedHandoffRow {
                    depth: 1,
                    handle: "wkr-leaf".to_string(),
                    summary: "leaf checked the guard".to_string(),
                }],
            }),
            empty_message: String::new(),
        },
        transcript_search: crate::core::TranscriptSearchPane {
            query: "provider".to_string(),
            selected: 0,
        },
        prompt_history_search: crate::core::PromptHistorySearchPane::default(),
        feedback: crate::core::FeedbackPane {
            session_id: Some("sess-1".to_string()),
            path: Some(std::path::PathBuf::from(
                "/tmp/project/.burin/conversations/sess-1.feedback.jsonl",
            )),
            existing_count: 2,
            draft: "the turn was useful".to_string(),
        },
        review: {
            // One staged edit with a discard mark so the file list, diff body,
            // and ↩ markers all render in the snapshot.
            let mut pane = crate::core::ReviewPane::default();
            let preview = burin_tui_render::diff_preview_for_tool_input(
                "edit",
                &serde_json::json!({
                    "path": "src/catalog.rs",
                    "unified_diff": "@@ -1,2 +1,2 @@\n-old provider row\n+new provider row\n context\n@@ -9,1 +9,1 @@\n-stale entry\n+fresh entry"
                }),
                |_| None,
            )
            .expect("review diff preview");
            pane.record_candidate("tool-1", preview);
            pane.commit_candidate("tool-1");
            pane.move_hunk(1);
            pane.toggle_focused_hunk();
            pane
        },
        settings: {
            let mut pane = crate::core::SettingsPane::default();
            let notifications = burin_tui_util::notification_config::NotificationConfig {
                enabled: true,
                ..Default::default()
            };
            pane.set_config(
                burin_tui_util::session_config::SessionConfig::default(),
                notifications,
                burin_tui_util::session_title_config::SessionTitleConfig::default(),
            );
            pane.set_runtime(crate::core::SettingsRuntimeView {
                mode: "agent".to_string(),
                theme: "dark".to_string(),
                model_label: "anthropic/claude-sonnet".to_string(),
                approval: "prompt".to_string(),
                mid_turn_delivery: "steer".to_string(),
                apply_mode: "live".to_string(),
                accessibility: "auto".to_string(),
                spend_limit: "no cap".to_string(),
                verbose: false,
                density: burin_tui_state::TranscriptDensity::Standard,
                status_line_detail: burin_tui_state::StatusLineDetail::Standard,
                debug: false,
            });
            pane
        },
        support_report: crate::core::SupportReportPane {
            message: "The diff view froze after I accepted an edit.".to_string(),
            transcript: "## User\n\nhello".to_string(),
            include_transcript: true,
            session_id: Some("sess-1".to_string()),
            identity: burin_tui_util::support_report::ClientIdentity {
                app_version: "0.2.2".to_string(),
                build: Some("a2fa45b896".to_string()),
                os: "macOS 26.5 (arm64)".to_string(),
            },
            ..crate::core::SupportReportPane::default()
        },
    };
    fixture
        .harn_timeline
        .replace_snapshot_value(&serde_json::json!({
            "schemaVersion": 1,
            "query": { "sessionId": "sess-1" },
            "cursor": { "topics": {} },
            "nodes": [
                {
                    "id": "span:trace:1",
                    "category": "span",
                    "kind": "session",
                    "name": "turn",
                    "status": "completed",
                    "durationMs": 250,
                    "order": 0
                },
                {
                    "id": "channel:trace:deploys:1",
                    "parentId": "span:trace:1",
                    "category": "channel",
                    "kind": "emit",
                    "name": "deploys",
                    "status": "completed",
                    "durationMs": 4,
                    "order": 1
                }
            ]
        }))
        .expect("harn timeline snapshot");
    let cases = [
        Overlay::Timeline,
        Overlay::Stats,
        Overlay::SessionOverview,
        Overlay::Debug,
        Overlay::Changelog,
        Overlay::Subagents,
        Overlay::Channels,
        Overlay::Prompts,
        Overlay::SkillCatalog,
        Overlay::TranscriptSearch,
        Overlay::FeedbackModal,
        Overlay::SupportReport,
        Overlay::Review,
        Overlay::Settings,
    ];
    let mut snapshot = String::new();
    for overlay in cases {
        let mut model = fixture.model(overlay);
        if overlay == Overlay::TranscriptSearch {
            model.project_root = project_root;
            model.session_id = Some("sess-1");
        }
        let terminal = draw_to_backend(&model, 84, 18);
        snapshot.push_str(&format!("=== {overlay:?} ===\n{}\n", terminal.backend()));
    }

    // Ctrl+D expands the sent-details list.
    let mut expanded_data = fixture.overlay_data.clone();
    expanded_data.support_report.details_open = true;
    let model = ViewModel {
        overlay_data: &expanded_data,
        ..fixture.model(Overlay::SupportReport)
    };
    let terminal = draw_to_backend(&model, 84, 24);
    snapshot.push_str(&format!(
        "=== SupportReport (details open) ===\n{}\n",
        terminal.backend()
    ));

    assert!(
        !snapshot.contains("Not yet rendered"),
        "placeholder copy should not reappear:\n{snapshot}"
    );
    insta::assert_snapshot!(snapshot);
}

#[test]
fn transcript_search_overlay_filters_current_timeline_by_overlay_query() {
    let mut fixture = ViewFixture::default();
    let session_fixture = seed_canonical_session(
        "search-session",
        "Search",
        "ollama",
        "qwen3-coder",
        &[("user", "Fix provider catalog parity")],
    );
    let project_root = session_fixture.project_root.as_str();

    fixture
        .timeline
        .append_message(MessageRole::User, "Fix provider catalog parity");
    fixture
        .timeline
        .append_message(MessageRole::Assistant, "Done");
    fixture.overlay_data = OverlayData {
        transcript_search: crate::core::TranscriptSearchPane {
            query: "provider".to_string(),
            selected: 0,
        },
        ..OverlayData::default()
    };
    let mut model = fixture.model(Overlay::TranscriptSearch);
    model.project_root = project_root;
    model.session_id = Some("search-session");

    let terminal = draw_to_backend(&model, 80, 16);
    let rendered = terminal.backend().to_string();

    assert!(
        rendered.contains("Transcript search"),
        "rendered:\n{rendered}"
    );
    assert!(rendered.contains("Query:"), "rendered:\n{rendered}");
    assert!(rendered.contains("provider"), "rendered:\n{rendered}");
    assert!(
        rendered.contains("Fix provider catalog parity"),
        "rendered:\n{rendered}"
    );
    assert!(
        !rendered.contains("no query state mounted"),
        "rendered:\n{rendered}"
    );
}
