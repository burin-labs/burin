//! Render proofs for the whole-screen layout and every overlay. Black-box over
//! [`super::draw`] — drive state into the stores, render to a `TestBackend`, and
//! assert on the painted cells (snapshot or substring). Kept in a sibling file
//! so the module root stays a thin layout function.

use super::*;
use crate::core::{
    App, CatalogPane, CatalogPaneRow, ChannelPaneRow, PendingMcpAuth, PendingSteeringMessage,
    PendingSteeringStatus, PlanWorkspace, PlanWorkspaceTab, SubagentHandoffPane,
    SubagentNestedHandoffRow, SubagentPane, SubagentPaneRow,
};
use burin_tui_state::{AgentMode, AgentStatus, MessageRole};
use burin_tui_util::setup_guide::{SetupGuide, SetupGuideModel};
use ratatui::backend::TestBackend;
use ratatui::Terminal;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

mod transcript_follow;

#[test]
fn first_privacy_choice_keeps_disclosure_visible_at_small_terminal_sizes() {
    for (width, height) in [(80, 24), (120, 36)] {
        let mut fixture = ViewFixture::default();
        fixture.overlay_data.settings.set_privacy(Ok(None));
        fixture.overlay_data.settings.show_privacy_only();
        for saved in [false, true] {
            if saved {
                let _ = fixture.overlay_data.settings.adjust(1);
            }
            let terminal = draw_to_backend(&fixture.model(Overlay::Settings), width, height);
            let painted: String = terminal
                .backend()
                .buffer()
                .content()
                .iter()
                .map(|cell| cell.symbol())
                .collect();
            assert!(
                painted.contains("Online AI receives your question"),
                "{width}x{height}, saved={saved}: {painted}"
            );
            assert!(painted.contains("Where AI runs"), "{painted}");
            assert!(!painted.contains("Inference destination"), "{painted}");
            assert!(!painted.contains("Data posture"), "{painted}");
            assert!(!painted.contains("config.json"), "{painted}");
            assert!(!painted.contains("Agent & model"), "{painted}");
            if saved {
                assert!(painted.contains("Allow online AI"), "{painted}");
            } else {
                assert!(painted.contains("This device only"), "{painted}");
            }
        }
    }
}

pub(crate) fn draw_to_backend(model: &ViewModel, w: u16, h: u16) -> Terminal<TestBackend> {
    let config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false);
    draw_to_backend_with(model, &config, w, h)
}

#[test]
fn transient_confirmation_appears_once_without_hiding_it_at_other_densities() {
    let mut app = App::new();
    app.set_notice("Conversation cleared.");
    let mut model = app.view();
    model.scroll = burin_tui_render::FOLLOW_TRANSCRIPT_TAIL;
    let standard = draw_to_backend(&model, 100, 20).backend().to_string();
    assert_eq!(
        standard.matches("Conversation cleared.").count(),
        1,
        "{standard}"
    );

    model.density = burin_tui_state::TranscriptDensity::Minimal;
    let minimal_config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false)
        .with_density(model.density);
    let minimal = draw_to_backend_with(&model, &minimal_config, 100, 20)
        .backend()
        .to_string();
    assert_eq!(
        minimal.matches("Conversation cleared.").count(),
        1,
        "{minimal}"
    );
}

#[test]
fn a_scrolled_away_confirmation_and_a_sticky_error_keep_their_footer() {
    let mut app = App::new();
    for index in 0..40 {
        app.timeline.push_notice(format!("Earlier event {index}"));
    }
    app.set_notice("Saved the setting.");
    let mut model = app.view();
    model.scroll = 0;
    let scrolled = draw_to_backend(&model, 100, 12).backend().to_string();
    assert!(scrolled.contains("Saved the setting."), "{scrolled}");

    app.set_app_notice("The connection failed.");
    let mut model = app.view();
    model.scroll = burin_tui_render::FOLLOW_TRANSCRIPT_TAIL;
    let warning = draw_to_backend(&model, 100, 12).backend().to_string();
    assert!(
        warning
            .lines()
            .last()
            .unwrap_or_default()
            .contains("The connection failed."),
        "{warning}"
    );
}

fn plan_workspace_fixture() -> PlanWorkspace {
    let frames: serde_json::Value = serde_json::from_str(include_str!(
        "../../../protocol/tests/fixtures/session_update_plan_extension.json"
    ))
    .expect("fixture");
    let document =
        serde_json::from_value(frames[0]["params"]["update"]["harnPlanDocument"].clone())
            .expect("canonical document");
    PlanWorkspace::new(document)
}

#[test]
fn snapshot_plan_workspace_wide_preview() {
    let fixture = ViewFixture::default();
    let workspace = plan_workspace_fixture();
    let mut model = fixture.model(Overlay::PlanWorkspace);
    model.plan_workspace = Some(&workspace);
    let terminal = draw_to_backend(&model, 120, 34);
    insta::assert_snapshot!("plan_workspace_wide_preview", terminal.backend());
}

#[test]
fn snapshot_plan_workspace_narrow_edit() {
    let fixture = ViewFixture::default();
    let mut workspace = plan_workspace_fixture();
    workspace.tab = PlanWorkspaceTab::Edit;
    workspace
        .editor
        .insert_str("\n<!-- unsaved literal HTML -->");
    workspace.mark_edited();
    let mut model = fixture.model(Overlay::PlanWorkspace);
    model.plan_workspace = Some(&workspace);
    let terminal = draw_to_backend(&model, 80, 22);
    insta::assert_snapshot!("plan_workspace_narrow_edit", terminal.backend());
}

pub(crate) fn empty_setup_guide() -> &'static SetupGuide {
    static GUIDE: OnceLock<SetupGuide> = OnceLock::new();
    GUIDE.get_or_init(SetupGuide::default)
}

pub(crate) fn draw_to_backend_with(
    model: &ViewModel,
    config: &RenderConfig,
    w: u16,
    h: u16,
) -> Terminal<TestBackend> {
    let mut terminal = Terminal::new(TestBackend::new(w, h)).unwrap();
    terminal
        .draw(|f| {
            let _ = draw(f, model, config);
        })
        .unwrap();
    terminal
}

/// Own the stores borrowed by a render proof; each test starts with fresh state.
#[derive(Default)]
pub(crate) struct ViewFixture {
    pub(crate) timeline: TimelineStore,
    pub(crate) runtime: RuntimeStore,
    pub(crate) composer: Composer,
    pub(crate) transcript_cache: TranscriptCache,
    pub(crate) overlay_data: OverlayData,
    pub(crate) harn_timeline: SessionTimelineStore,
}

impl ViewFixture {
    pub(crate) fn model(&self, overlay: Overlay) -> ViewModel<'_> {
        ViewModel {
            project_root: ".",
            timeline: &self.timeline,
            harn_timeline: &self.harn_timeline,
            runtime: &self.runtime,
            context_headroom: None,
            composer: &self.composer,
            slash_input_known: true,
            scroll: 0,
            spinner_frame: 0,
            visible_turns: 48,
            notice: None,
            overlay,
            approval: None,
            picker: None,
            model_picker: None,
            plan_workspace: None,
            setup_guide: empty_setup_guide(),
            overlay_data: &self.overlay_data,
            follow_up_suggestions: &[],
            pending_steering: &[],
            composer_menu: None,
            theme: "auto",
            build_identity: "",
            session_id: None,
            model_label: "test-model".into(),
            branch_position: None,
            session_load_supported: true,
            pending_session_load_label: None,
            active_prompt_id: None,
            active_skills: &[],
            skill_states: &[],
            now: Instant::now(),
            debug_enabled: false,
            density: burin_tui_state::TranscriptDensity::Standard,
            session_remembered_tool_count: 0,
            tool_result_spool_threshold_bytes: 32 * 1024,
            pending_mcp_catalog_request_id: None,
            pending_mcp_authorize_request_id: None,
            pending_mcp_callback_request_id: None,
            pending_credential_label: None,
            pending_session_timeline_query_request_id: None,
            pending_session_timeline_subscribe_request_id: None,
            queued_mcp_catalog_refresh: false,
            queued_session_timeline_query: false,
            queued_session_timeline_subscribe: false,
            queued_mcp_auth: None,
            transcript_cache: &self.transcript_cache,
        }
    }
}

/// Scripted RenderEvent → state → render proof, independent of any live
/// model. Drives the same `apply_render_event` mapper the loop uses with a
/// synthetic streaming turn, then snapshots the rendered layout. This is the
/// always-run sibling of the live-Ollama integration test (`tests/`): it
/// guarantees the event→state→render path is covered even where Ollama is
/// unavailable.
#[test]
fn snapshot_scripted_streaming_turn() {
    use crate::core::{apply_render_event, App};
    use burin_tui_engine::RenderEvent;

    let mut app = App::new();
    app.session_id = Some("scripted".into());
    app.active_prompt_id = Some(7);
    app.timeline
        .append_message(MessageRole::User, "Say the single word: ready");
    app.runtime
        .set_status(burin_tui_state::AgentStatus::Running);

    // A tool call runs, then the assistant streams cumulative chunks, then
    // the prompt response lands and finalizes the turn.
    let scripted = [
        RenderEvent::ToolCall {
            session_id: "scripted".into(),
            tool_call_id: "t1".into(),
            tool_name: "read".into(),
            raw_input: None,
        },
        RenderEvent::ToolCallUpdate {
            session_id: "scripted".into(),
            tool_call_id: "t1".into(),
            tool_name: None,
            status: "completed".into(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
        RenderEvent::AgentMessageChunk {
            session_id: "scripted".into(),
            text: "rea".into(),
        },
        RenderEvent::AgentMessageChunk {
            session_id: "scripted".into(),
            text: "ready".into(),
        },
        RenderEvent::Response {
            id: serde_json::json!(7),
            result: serde_json::json!({}),
        },
    ];
    for event in &scripted {
        apply_render_event(&mut app, event);
    }
    assert_eq!(
        app.timeline.messages().last().unwrap().text,
        "ready",
        "scripted assistant text reached the store"
    );
    assert!(!app.timeline.is_streaming());

    let terminal = draw_to_backend(&app.view(), 60, 18);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn status_bar_renders_multiline_notice_without_squishing() {
    // A notice carrying embedded newlines used to collapse into the single
    // clipped status row; the status bar now grows to fit and renders each line.
    let mut app = App::new();
    app.set_ui_notice(Some("line one\nline two\nline three".to_string()));
    let terminal = draw_to_backend(&app.view(), 60, 18);
    let rendered = terminal.backend().to_string();
    assert!(rendered.contains("line one"), "{rendered}");
    assert!(rendered.contains("line two"), "{rendered}");
    assert!(rendered.contains("line three"), "{rendered}");
}

#[test]
fn header_shows_version_without_build_details() {
    let app = App::new();
    let mut model = app.view();
    model.build_identity = "v9.9.9 abc1234-dirty";
    let terminal = draw_to_backend(&model, 120, 8);
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("v9.9.9"),
        "header should carry the version:\n{rendered}"
    );
    assert!(!rendered.contains("abc1234"), "{rendered}");
    assert!(!rendered.contains("dirty"), "{rendered}");
}

#[test]
fn debug_shows_full_build_identity() {
    let mut app = App::new();
    app.open_overlay(Overlay::Debug);
    let mut model = app.view();
    model.build_identity = "v9.9.9 abc1234-dirty";
    let terminal = draw_to_backend(&model, 120, 24);
    let rendered = terminal.backend().to_string();
    assert!(rendered.contains("v9.9.9 abc1234-dirty"), "{rendered}");
}

#[test]
fn header_omits_build_identity_chip_when_empty() {
    // An empty `build_identity` self-omits (no dangling separator, no chip).
    let app = App::new();
    let mut model = app.view();
    model.build_identity = "";
    let terminal = draw_to_backend(&model, 120, 8);
    let rendered = terminal.backend().to_string();
    assert!(!rendered.contains("v9.9.9"), "{rendered}");
}

#[test]
fn header_shows_model_name_and_speed_quality_tier() {
    // burin#4819: the selected speed/quality tier trails the model name in the
    // header (e.g. `gpt-5.6-luna · fast`), rendered as its own span so it can
    // read subtly without duplicating the name.
    let app = App::new();
    let mut model = app.view();
    model.model_label = ModelLabel {
        name: "gpt-5.6-luna".to_string(),
        tier: Some("fast".to_string()),
    };
    let terminal = draw_to_backend(&model, 120, 8);
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("model: gpt-5.6-luna"),
        "header should carry the model name:\n{rendered}"
    );
    assert!(
        rendered.contains("gpt-5.6-luna, fast"),
        "tier should trail the model name:\n{rendered}"
    );
}

#[test]
fn header_omits_tier_when_selection_has_none() {
    // A selection without a reasoning-effort tier (e.g. `auto`) shows just the
    // name — no dangling ` · ` separator.
    let app = App::new();
    let mut model = app.view();
    model.model_label = ModelLabel {
        name: "auto".to_string(),
        tier: None,
    };
    let terminal = draw_to_backend(&model, 120, 8);
    let rendered = terminal.backend().to_string();
    assert!(rendered.contains("model: auto"), "{rendered}");
    // No dangling empty-tier separator: a blank tier must not leave a stray comma.
    assert!(
        !rendered.contains(",  ") && !rendered.contains(", ,"),
        "no dangling tier separator:\n{rendered}"
    );
}

#[test]
fn snapshot_full_layout() {
    let mut fixture = ViewFixture::default();
    fixture
        .timeline
        .append_message(MessageRole::User, "Add a hello function.");
    fixture
        .timeline
        .append_message(MessageRole::Assistant, "Done. Added `hello()`.");
    fixture.runtime.record_llm_call(120, 30, 0.0);
    for ch in "now run the tests".chars() {
        fixture.composer.insert_char(ch);
    }
    let model = fixture.model(Overlay::None);
    let terminal = draw_to_backend(&model, 60, 18);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn pending_steering_draws_a_visible_turn_queue() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    app.pending_steering.push(PendingSteeringMessage {
        request_id: 42,
        message_id: "m-42".to_string(),
        delivery: burin_tui_protocol::PromptDelivery::Steer,
        text: "actually use auth_v2.go before editing".to_string(),
        mode: Default::default(),
        status: PendingSteeringStatus::Queued,
        turn_ended: false,
    });

    let model = app.view();
    let terminal = draw_to_backend(&model, 80, 14);
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("steering"),
        "expected a labelled steering queue, got:\n{rendered}"
    );
    assert!(
        rendered.contains("queued"),
        "expected queued status, got:\n{rendered}"
    );
    assert!(
        rendered.contains("waiting to reach the running turn"),
        "expected the delivery state in words, got:\n{rendered}"
    );
    // The widget reports delivery state only. The steer's words live in the
    // transcript as the user message that carried them; rendering them here as
    // well made one steer read as two (dogfood finding 9).
    assert!(
        !rendered.contains("actually use auth_v2.go"),
        "the steer's text belongs to the transcript, not this widget:\n{rendered}"
    );

    app.pending_steering[0].delivery = burin_tui_protocol::PromptDelivery::Queue;
    let rendered = draw_to_backend(&app.view(), 80, 14).backend().to_string();
    assert!(
        rendered.contains("waiting for the next turn") && !rendered.contains("steering"),
        "a message for the next turn must not look as if it reaches this one:\n{rendered}"
    );
}

#[test]
fn command_row_uses_the_models_reason_and_keeps_the_command_inspectable() {
    use burin_tui_engine::RenderEvent;
    use serde_json::json;
    let mut app = App::new();
    let input = json!({"command": "git status --short --branch", "reason": "Check the current project status."});
    crate::core::apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "run-1".into(),
            tool_name: "run".into(),
            raw_input: Some(input),
        },
    );
    crate::core::apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "run-1".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(
                json!({"schema":"harn.agent_tool_handler_result.v2","outcome":"ok","text":"Command succeeded (exit 0)","data":{"command_status":"succeeded","run_outcome":{"schema":"burin.tool_run_outcome.v1","command_status":"succeeded","exit_code":0,"command":"git status --short --branch","intent":""}}}),
            ),
            error_category: None,
            mutation_status: None,
        },
    );
    let compact = draw_to_backend(&app.view(), 120, 12).backend().to_string();
    assert!(
        compact.contains("git command: Check the current project status."),
        "{compact}"
    );
    assert!(
        !compact.contains("git status --short --branch"),
        "{compact}"
    );
    assert!(!compact.contains("Exit 0"), "{compact}");
    let row = app.timeline.tool_call("run-1").unwrap().row_key;
    assert!(app.timeline.set_tool_expanded(row, true));
    let expanded = draw_to_backend(&app.view(), 120, 16).backend().to_string();
    assert!(
        expanded.contains("git status --short --branch"),
        "{expanded}"
    );
}

#[test]
fn a_single_suggested_follow_up_explains_its_actual_shortcut() {
    let mut app = App::new();
    app.timeline
        .append_message(MessageRole::User, "Fix the parser.");
    app.timeline.begin_tool_call("run-1", "run");
    app.timeline
        .set_tool_input_preview("run-1", "cargo test -p parser");
    app.timeline.finish_tool_call(
        "run-1",
        burin_tui_state::ToolStatus::Error,
        Some("failed".into()),
    );
    app.set_follow_up_suggestions(crate::core::generate_follow_up_suggestions(&app.timeline));
    let rendered = draw_to_backend(&app.view(), 120, 16).backend().to_string();
    assert!(rendered.contains("Alt+1"), "{rendered}");
    assert!(rendered.contains("add to message"), "{rendered}");
    assert!(!rendered.contains("Alt+1-3"), "{rendered}");
}

#[test]
fn snapshot_follow_up_chip_row() {
    let mut app = App::new();
    app.timeline
        .append_message(MessageRole::User, "Fix the failing parser test.");
    app.timeline.begin_tool_call("run-1", "run");
    app.timeline
        .set_tool_input_preview("run-1", "cargo test -p parser");
    app.timeline.finish_tool_call(
        "run-1",
        burin_tui_state::ToolStatus::Error,
        Some("failures: parses_nested_comments".into()),
    );
    app.set_follow_up_suggestions(crate::core::generate_follow_up_suggestions(&app.timeline));

    let terminal = draw_to_backend(&app.view(), 88, 16);

    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn header_surfaces_compact_active_skill_chip() {
    let mut app = App::new();
    app.active_skills
        .activate("zsh-scripting", 1, Some("Detected zsh".into()));
    app.active_skills.scope_tools(
        "zsh-scripting",
        vec!["run".into(), "edit".into(), "load_skill".into()],
    );
    app.active_skills.activate("git", 1, None);
    app.active_skills.activate("pr-green", 1, None);

    let terminal = draw_to_backend(&app.view(), 120, 12);
    let rendered = terminal.backend().to_string();

    assert!(
        rendered.contains("skills: zsh-scripting, git +1"),
        "active skills should be summarized in the header:\n{rendered}"
    );
    assert!(
        !rendered.contains("run, edit, load_skill"),
        "header should summarize skill names, not tool membership:\n{rendered}"
    );
    assert!(
        rendered
            .lines()
            .next()
            .is_some_and(|line| line.trim_matches('"').chars().count() <= 120),
        "header should stay bounded:\n{rendered}"
    );
}

#[test]
fn header_summarizes_skill_states_as_a_quiet_count() {
    use burin_tui_util::skill_state::SkillStateSnapshot;

    let mut app = App::new();
    // 1 loaded + 2 shown-not-loaded = 3 active; the omitted one does not count.
    app.skill_states = vec![
        SkillStateSnapshot {
            name: "git".into(),
            loaded: true,
            ..Default::default()
        },
        SkillStateSnapshot {
            name: "swift".into(),
            shown: true,
            ..Default::default()
        },
        SkillStateSnapshot {
            name: "rust".into(),
            shown: true,
            ..Default::default()
        },
        SkillStateSnapshot {
            name: "release".into(),
            omitted: true,
            ..Default::default()
        },
    ];

    let terminal = draw_to_backend(&app.view(), 120, 12);
    let rendered = terminal.backend().to_string();

    assert!(
        rendered.contains("3 skills active"),
        "header should show a single quiet skills count:\n{rendered}"
    );
    // None of the old cryptic soup: no L/S/O counts and no per-skill state dump.
    assert!(
        !rendered.contains("L1/") && !rendered.contains("/O1"),
        "header must drop the L/S/O count soup:\n{rendered}"
    );
    assert!(
        !rendered.contains(":omitted") && !rendered.contains(":shown"),
        "header must not dump per-skill lifecycle states:\n{rendered}"
    );
}

#[test]
fn debug_header_bounds_many_active_skills() {
    let mut app = App::new();
    app.ui.set_debug_enabled(true);
    for name in [
        "very-long-typescript-refactor-skill",
        "git",
        "swift",
        "rust",
        "release",
    ] {
        app.active_skills.activate(name, 1, None);
    }

    let terminal = draw_to_backend(&app.view(), 100, 12);
    let rendered = terminal.backend().to_string();

    assert!(
        rendered.contains("skills: very-long-typescr…"),
        "active skill chrome should be ellipsized:\n{rendered}"
    );
    assert!(
        !rendered.contains("swift, rust, release"),
        "header should not list every active skill:\n{rendered}"
    );
    assert!(
        rendered
            .lines()
            .next()
            .is_some_and(|line| line.len() <= 120),
        "header should stay bounded:\n{rendered}"
    );
}

#[test]
fn stats_overlay_renders_live_session_data() {
    let mut fixture = ViewFixture::default();
    fixture
        .timeline
        .append_message(MessageRole::User, "Add a hello function.");
    fixture
        .timeline
        .append_message(MessageRole::Assistant, "Done.");
    fixture.timeline.push_notice("local notice");
    fixture.runtime.record_llm_call(120, 30, 0.0123);
    fixture.runtime.record_tool_call();
    let model = fixture.model(Overlay::Stats);

    let terminal = draw_to_backend(&model, 72, 20);
    let rendered = terminal.backend().to_string();

    assert!(rendered.contains("Session stats"), "rendered:\n{rendered}");
    assert!(rendered.contains("2 messages"), "rendered:\n{rendered}");
    assert!(rendered.contains("1 notices"), "rendered:\n{rendered}");
    assert!(rendered.contains("$0.0123"), "rendered:\n{rendered}");
    assert!(
        rendered.contains("Totals may omit setup and background calls."),
        "the complete usage caveat fits a 72-column terminal:\n{rendered}"
    );
    assert!(
        !rendered.contains("Not yet rendered"),
        "rendered:\n{rendered}"
    );
}

#[test]
fn setup_overlay_treats_a_catalog_dotenv_key_as_ready() {
    let fixture = ViewFixture::default();
    let setup_guide = SetupGuide {
        catalog_loaded: true,
        catalog_path: std::path::PathBuf::from("/tmp/provider-catalog.json"),
        project_dotenv_path: std::path::PathBuf::from("/repo/.env"),
        user_dotenv_path: Some(std::path::PathBuf::from("/home/user/.burin/.env")),
        dismissed: false,
        active_model: Some(SetupGuideModel {
            selector: "balanced".to_string(),
            label: "Balanced".to_string(),
            provider: "openrouter".to_string(),
            provider_name: "OpenRouter".to_string(),
            model_id: "qwen/qwen3.6-flash".to_string(),
            model_name: Some("Qwen3.6 Flash".to_string()),
            tool_format: Some("native".to_string()),
            context_label: Some("1M".to_string()),
            price_label: Some("$0.1875 in / $1.125 out per Mtok".to_string()),
            auth_required: true,
            auth_env_vars: vec!["OPENROUTER_API_KEY".to_string()],
            process_key_present: false,
            stored_key_present: false,
            dotenv_key_path: Some(std::path::PathBuf::from("/repo/.env")),
        }),
        local_model: Some(SetupGuideModel {
            selector: "local".to_string(),
            label: "Local".to_string(),
            provider: "ollama".to_string(),
            provider_name: "Ollama".to_string(),
            model_id: "gemma4:31b-nvfp4".to_string(),
            model_name: Some("Gemma 4 31B".to_string()),
            tool_format: Some("text".to_string()),
            context_label: Some("128K".to_string()),
            price_label: None,
            auth_required: false,
            auth_env_vars: Vec::new(),
            process_key_present: false,
            stored_key_present: false,
            dotenv_key_path: None,
        }),
    };
    let mut model = fixture.model(Overlay::SetupGuide);
    model.setup_guide = &setup_guide;

    let terminal = draw_to_backend(&model, 90, 32);
    let rendered = terminal.backend().to_string();

    assert!(rendered.contains("Get started"), "rendered:\n{rendered}");
    assert!(rendered.contains("Type a task"), "rendered:\n{rendered}");
    assert!(!rendered.contains("Press k to add an API key"));
    assert!(rendered.contains("/setup"), "rendered:\n{rendered}");
    assert!(rendered.contains("status."), "rendered:\n{rendered}");
    assert!(
        rendered.contains("Start typing to close."),
        "rendered:\n{rendered}"
    );
    assert!(!rendered.contains("ollama pull"), "rendered:\n{rendered}");
}

#[test]
fn timeline_overlay_renders_live_event_details() {
    let mut fixture = ViewFixture::default();
    fixture
        .timeline
        .append_message(MessageRole::User, "Run the checks.");
    fixture.timeline.begin_tool_call("tool-1", "run");
    fixture
        .timeline
        .set_tool_input_preview("tool-1", "cargo test -p burin-tui-app");
    fixture
        .timeline
        .finish_tool_call("tool-1", burin_tui_state::ToolStatus::Ok, Some("ok".into()));
    fixture.timeline.set_tool_output_spool(
        "tool-1",
        burin_tui_state::ToolResultSpool {
            path: ".burin/tool-results/tool-1.txt".to_string(),
            byte_len: 8192,
            line_count: 120,
        },
    );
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
                    "id": "span:trace:2",
                    "parentId": "span:trace:1",
                    "category": "span",
                    "kind": "tool",
                    "name": "run",
                    "status": "completed",
                    "durationMs": 120,
                    "order": 1
                }
            ]
        }))
        .expect("harn timeline snapshot");
    let model = fixture.model(Overlay::Timeline);

    let terminal = draw_to_backend(&model, 92, 16);
    let rendered = terminal.backend().to_string();

    assert!(rendered.contains("Timeline"), "rendered:\n{rendered}");
    assert!(rendered.contains("2 Harn nodes"), "rendered:\n{rendered}");
    assert!(
        rendered.contains("+ span/session turn#span:trace:1 [completed] 250ms"),
        "rendered:\n{rendered}"
    );
    assert!(
        rendered.contains("| - span/tool run#span:trace:2 [completed] 120ms"),
        "rendered:\n{rendered}"
    );
}

#[test]
fn debug_overlay_renders_actionable_runtime_facts() {
    let mut app = App::new_with_project_root("/tmp/burin-debug-project");
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(42);
    app.ui.set_debug_enabled(true);
    app.ui.set_verbose_tool_calls(true);
    app.session_allowed_tools.insert("edit".to_string());
    app.pending_mcp_catalog_request_id = Some(9);
    app.queued_mcp_catalog_refresh = true;
    app.queued_mcp_auth = Some(PendingMcpAuth {
        server: "github".to_string(),
        resource: "issues".to_string(),
        scope: Some("repo".to_string()),
    });
    app.timeline.append_message(MessageRole::User, "Fix it.");
    app.timeline.begin_tool_call("tool-1", "edit");
    app.runtime.record_llm_call(100, 20, 0.05);
    app.runtime.record_tool_call();
    app.open_overlay(Overlay::Debug);

    let terminal = draw_to_backend(&app.view(), 104, 28);
    let rendered = terminal.backend().to_string();

    assert!(rendered.contains("Debug"), "rendered:\n{rendered}");
    assert!(rendered.contains("sess-1"), "rendered:\n{rendered}");
    // The overlay reports the density level itself. `/verbose on` is an alias
    // for the top of the scale, so setting it must surface as `full` here
    // rather than as a second, separately-named boolean.
    assert!(
        rendered.contains("density=full"),
        "the debug overlay must report the active density; rendered:\n{rendered}"
    );
    assert!(
        rendered.contains("active_prompt=42"),
        "rendered:\n{rendered}"
    );
    assert!(rendered.contains("debug=on"), "rendered:\n{rendered}");
    assert!(
        rendered.contains("remembered_tools=1"),
        "rendered:\n{rendered}"
    );
    assert!(rendered.contains("catalog=9"), "rendered:\n{rendered}");
    assert!(rendered.contains("github/issues"), "rendered:\n{rendered}");
    assert!(rendered.contains("save threshold"), "rendered:\n{rendered}");
    assert!(rendered.contains("32.0"), "rendered:\n{rendered}");
}

#[test]
fn debug_overlay_fits_its_content_on_a_large_terminal() {
    let mut app = App::new_with_project_root("/tmp/burin-debug-project");
    app.open_overlay(Overlay::Debug);
    let terminal = draw_to_backend(&app.view(), 160, 60);
    let rendered = terminal.backend().to_string();
    let lines: Vec<_> = rendered.lines().collect();
    let top = lines
        .iter()
        .position(|line| line.contains("Debug"))
        .expect("debug card");
    let left = lines[top]
        .chars()
        .position(|c| c == '╭')
        .expect("card border");
    let bottom = (top + 1..lines.len())
        .find(|&i| lines[i].chars().nth(left) == Some('╰'))
        .expect("card bottom");
    assert!(
        bottom - top <= 24,
        "debug card should fit its content: {rendered}"
    );
    assert!(
        rendered.contains("Press Esc to close."),
        "complete debug content: {rendered}"
    );
}

#[test]
fn snapshot_non_picker_overlay_empty_states() {
    let mut fixture = ViewFixture::default();
    fixture
        .harn_timeline
        .replace_snapshot_value(&serde_json::json!({
            "schemaVersion": 1,
            "query": { "sessionId": "sess-empty" },
            "cursor": { "topics": {} },
            "nodes": []
        }))
        .expect("empty harn timeline snapshot");
    let cases = [
        Overlay::Timeline,
        Overlay::Changelog,
        Overlay::Subagents,
        Overlay::Channels,
        Overlay::Prompts,
        Overlay::SkillCatalog,
        Overlay::TranscriptSearch,
        Overlay::FeedbackModal,
        Overlay::Review,
        Overlay::Settings,
    ];
    let mut snapshot = String::new();
    for overlay in cases {
        let model = fixture.model(overlay);
        let terminal = draw_to_backend(&model, 76, 14);
        snapshot.push_str(&format!("=== {overlay:?} ===\n{}\n", terminal.backend()));
    }

    assert!(
        !snapshot.contains("Not yet rendered"),
        "placeholder copy should not reappear:\n{snapshot}"
    );
    insta::assert_snapshot!(snapshot);
}

#[test]
fn review_overlay_surfaces_checkpoint_revert_command() {
    let mut fixture = ViewFixture::default();
    let preview = burin_tui_render::diff_preview_for_tool_input(
        "edit",
        &serde_json::json!({
            "path": "src/lib.rs",
            "unified_diff": "@@ -1,1 +1,1 @@\n-old\n+new"
        }),
        |_| None,
    )
    .expect("review diff preview");
    fixture
        .overlay_data
        .review
        .record_candidate("tool-1", preview);
    fixture.overlay_data.review.commit_candidate("tool-1");
    fixture
        .overlay_data
        .review
        .set_run_checkpoint_id(Some("checkpoint-123".to_string()));
    let model = fixture.model(Overlay::Review);

    let terminal = draw_to_backend(&model, 100, 28);
    let rendered = terminal.backend().to_string();
    assert!(rendered.contains("Revert entire run"), "{rendered}");
    assert!(
        rendered.contains("/checkpoint revert checkpoint-123"),
        "{rendered}"
    );
}

#[test]
fn non_picker_overlays_have_specific_empty_states() {
    let fixture = ViewFixture {
        overlay_data: OverlayData {
            changelog_lines: vec![
                "Source: crates/burin-tui/CHANGELOG.md".to_string(),
                "## 0.2.0".to_string(),
            ],
            prompts: CatalogPane {
                summary: Some("Pipelines root: /tmp/pipelines".to_string()),
                total: 1,
                rows: vec![CatalogPaneRow {
                    title: "mode/bootstrap.harn.prompt".to_string(),
                    detail: "mode | 42 B | Bootstrap".to_string(),
                }],
                empty_message: "No prompts.".to_string(),
            },
            skills: CatalogPane {
                summary: Some("Roots: 1 active skill root(s)".to_string()),
                total: 1,
                rows: vec![CatalogPaneRow {
                    title: "burin:rust-cli".to_string(),
                    detail: "Build a Rust CLI.".to_string(),
                }],
                empty_message: "No skills.".to_string(),
            },
            channels: crate::core::ChannelPane {
                session_id: Some("sess-1".to_string()),
                summary: Some("Session: sess-1".to_string()),
                total_channels: 1,
                total_events: 2,
                rows: vec![ChannelPaneRow {
                    title: "deploys".to_string(),
                    detail: "emits 1 | matches 1 | fanout 1 | subscribers trig-1".to_string(),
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
                    detail: "status running | task inspect auth flow".to_string(),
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
            ..OverlayData::default()
        },
        ..ViewFixture::default()
    };
    let cases = [
        (Overlay::Subagents, "Subagents", "wkr-alpha"),
        (Overlay::Channels, "Channels", "deploys"),
        (Overlay::Prompts, "Prompts", "mode/bootstrap.harn.prompt"),
        (Overlay::SkillCatalog, "Skill catalog", "burin:rust-cli"),
        (Overlay::Changelog, "Changelog", "CHANGELOG.md"),
    ];

    for (overlay, title, needle) in cases {
        let model = fixture.model(overlay);
        let terminal = draw_to_backend(&model, 72, 14);
        let rendered = terminal.backend().to_string();
        assert!(rendered.contains(title), "{overlay:?}:\n{rendered}");
        assert!(rendered.contains(needle), "{overlay:?}:\n{rendered}");
        assert!(
            !rendered.contains("Not yet rendered"),
            "{overlay:?}:\n{rendered}"
        );
    }
}

#[test]
fn prompt_history_search_overlay_filters_snapshot_by_overlay_query() {
    let fixture = ViewFixture {
        overlay_data: OverlayData {
            prompt_history_search: crate::core::PromptHistorySearchPane {
                query: "parser".to_string(),
                selected: 0,
                // Newest-first snapshot, as seeded when the overlay opens.
                entries: vec![
                    "fix the parser bug".to_string(),
                    "run the tests".to_string(),
                ],
            },
            ..OverlayData::default()
        },
        ..ViewFixture::default()
    };
    let model = fixture.model(Overlay::PromptHistorySearch);

    let terminal = draw_to_backend(&model, 80, 16);
    let rendered = terminal.backend().to_string();

    assert!(
        rendered.contains("Prompt history search"),
        "rendered:\n{rendered}"
    );
    assert!(rendered.contains("Query:"), "rendered:\n{rendered}");
    assert!(
        rendered.contains("fix the parser bug"),
        "rendered:\n{rendered}"
    );
    assert!(
        !rendered.contains("run the tests"),
        "non-matching prompt should be filtered out:\n{rendered}"
    );
}

#[test]
fn feedback_overlay_renders_session_jsonl_target_and_draft() {
    let fixture = ViewFixture {
        overlay_data: OverlayData {
            feedback: crate::core::FeedbackPane {
                session_id: Some("sess-1".to_string()),
                path: Some(std::path::PathBuf::from(
                    "/tmp/project/.burin/conversations/sess-1.feedback.jsonl",
                )),
                existing_count: 2,
                draft: "the turn was useful".to_string(),
            },
            ..OverlayData::default()
        },
        ..ViewFixture::default()
    };
    let model = fixture.model(Overlay::FeedbackModal);

    let terminal = draw_to_backend(&model, 92, 16);
    let rendered = terminal.backend().to_string();

    assert!(rendered.contains("Feedback"), "rendered:\n{rendered}");
    assert!(rendered.contains("sess-1"), "rendered:\n{rendered}");
    assert!(
        rendered.contains("Existing annotations: 2"),
        "rendered:\n{rendered}"
    );
    assert!(
        rendered.contains("the turn was useful"),
        "rendered:\n{rendered}"
    );
    assert!(
        !rendered.contains("no draft state mounted"),
        "rendered:\n{rendered}"
    );
}

/// In accessible mode `draw` routes to the linear layout: the rendered
/// screen carries landmark tags (`[user]`, `[assistant]`) and the SR header,
/// and never the bordered `conversation` panel chrome.
#[test]
fn accessible_mode_draws_linear_layout() {
    let mut fixture = ViewFixture::default();
    fixture
        .timeline
        .append_message(MessageRole::User, "hi there");
    fixture
        .timeline
        .append_message(MessageRole::Assistant, "hello");
    let model = fixture.model(Overlay::None);
    let config = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
    let terminal = draw_to_backend_with(&model, &config, 60, 14);
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("[user]") && rendered.contains("[assistant]"),
        "expected landmark tags in linear layout, got:\n{rendered}"
    );
    assert!(
        rendered.contains("screen reader mode"),
        "expected SR header in linear layout"
    );
}

#[test]
fn running_header_uses_live_spinner_frame() {
    let mut fixture = ViewFixture::default();
    fixture.runtime.set_status(AgentStatus::Running);
    let now = Instant::now();
    fixture
        .runtime
        .set_running_started_at(now - Duration::from_secs(87));
    fixture.runtime.set_running_tool("run");
    let mut model = fixture.model(Overlay::None);
    model.spinner_frame = 1;
    model.now = now;
    let config = RenderConfig::resolve(false, "auto", AgentMode::default(), false);
    let terminal = draw_to_backend_with(&model, &config, 90, 10);
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("⠙ Working…, Running a command"),
        "expected the animated in-flight row with its phase, got:\n{rendered}"
    );
    assert!(
        rendered
            .lines()
            .next()
            .is_some_and(|header| header.contains("1:27")),
        "expected the turn clock on the header, got:\n{rendered}"
    );
}

#[test]
fn quietly_working_header_shows_a_single_counter_not_two() {
    let mut fixture = ViewFixture::default();
    // A run that has produced no output yet: the quiet age tracks `elapsed`
    // exactly. The header must show only the `Working M:SS` timer, not a second
    // identical `nothing new for Ns` counter climbing in lockstep beside it.
    fixture.runtime.set_status(AgentStatus::Running);
    let now = Instant::now();
    // Push both the start *and* the last-activity instant back to 45s ago, so no
    // observable activity has landed since the turn began (quiet == elapsed).
    fixture
        .runtime
        .set_running_started_at(now - Duration::from_secs(45));
    fixture
        .runtime
        .note_activity_at(now - Duration::from_secs(45));
    let mut model = fixture.model(Overlay::None);
    model.spinner_frame = 1;
    model.now = now;
    let config = RenderConfig::resolve(false, "auto", AgentMode::default(), false);
    let terminal = draw_to_backend_with(&model, &config, 90, 10);
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("Working"),
        "expected the single Working timer, got:\n{rendered}"
    );
    assert!(
        !rendered.contains("nothing new for"),
        "no output yet must not add a duplicate quiet-age counter, got:\n{rendered}"
    );
}

/// A guide whose active model needs a key, so the first-run overlay has real
/// content to lay out.
fn setup_guide_missing_key() -> &'static SetupGuide {
    static GUIDE: OnceLock<SetupGuide> = OnceLock::new();
    GUIDE.get_or_init(|| SetupGuide {
        catalog_loaded: true,
        active_model: Some(SetupGuideModel {
            selector: "balanced".to_string(),
            label: "Balanced".to_string(),
            provider: "openrouter".to_string(),
            provider_name: "OpenRouter".to_string(),
            model_id: "qwen/qwen3.6-flash".to_string(),
            auth_required: true,
            auth_env_vars: vec!["OPENROUTER_API_KEY".to_string()],
            ..SetupGuideModel::default()
        }),
        local_model: Some(SetupGuideModel {
            selector: "local".to_string(),
            label: "Local".to_string(),
            provider: "ollama".to_string(),
            provider_name: "Ollama".to_string(),
            model_id: "gemma4:31b-nvfp4".to_string(),
            ..SetupGuideModel::default()
        }),
        ..SetupGuide::default()
    })
}

fn setup_overlay_rendered(width: u16, height: u16) -> String {
    let fixture = ViewFixture::default();
    let mut model = fixture.model(Overlay::SetupGuide);
    model.setup_guide = setup_guide_missing_key();
    draw_to_backend(&model, width, height).backend().to_string()
}

#[test]
fn setup_overlay_is_compact_padded_and_focused_on_the_next_step() {
    let rendered = setup_overlay_rendered(160, 60);
    let lines: Vec<_> = rendered.lines().collect();
    let top = lines
        .iter()
        .position(|line| line.contains("Get started"))
        .expect("setup card");
    let left = lines[top]
        .chars()
        .position(|c| c == '╭')
        .expect("card border");
    let bottom = (top + 1..lines.len())
        .find(|&i| lines[i].chars().nth(left) == Some('╰'))
        .expect("card bottom");
    assert!(
        bottom - top <= 12,
        "setup card should fit its content: {rendered}"
    );
    assert!(
        lines[top + 1]
            .chars()
            .nth(left + 1)
            .is_some_and(char::is_whitespace),
        "card needs inner padding: {rendered}"
    );
    assert!(
        !rendered.contains("ollama pull"),
        "advanced setup should be on demand: {rendered}"
    );
    assert!(
        rendered.contains("/model"),
        "offer another model: {rendered}"
    );
    assert!(
        rendered.contains("Press k"),
        "offer the immediate key action: {rendered}"
    );
}

/// bc#6311 falsifier. At 80x12 the overlay rectangle is 56x8 — too short for the
/// checklist — so the full variant must not paint. Before the fix this rendered
/// the clipped full box.
#[test]
fn setup_overlay_uses_short_variant_in_a_short_pane() {
    let rendered = setup_overlay_rendered(80, 12);

    assert!(
        rendered.contains("/keys"),
        "short pane must still point at the next step, got:\n{rendered}"
    );
    assert!(
        !rendered.contains("Start with one task."),
        "short pane must not paint the full checklist header, got:\n{rendered}"
    );
    assert!(
        !rendered.contains("No cloud key?"),
        "short pane must not paint the local-setup block, got:\n{rendered}"
    );
}

/// Below the short variant's own minimum there is nothing legible to show, so
/// the overlay is suppressed rather than painted as a clipped frame. The
/// transcript underneath must survive, which is why suppression happens before
/// the `Clear`.
#[test]
fn setup_overlay_is_suppressed_when_nothing_fits() {
    let rendered = setup_overlay_rendered(30, 6);

    assert!(
        !rendered.contains("Get started"),
        "an unfittable overlay must not paint its panel, got:\n{rendered}"
    );
}

/// The full checklist still paints when the pane can hold it — the fix must not
/// degrade the normal terminal.
#[test]
fn setup_overlay_keeps_full_checklist_when_it_fits() {
    let rendered = setup_overlay_rendered(120, 34);

    assert!(
        rendered.contains("needs an API key"),
        "a roomy pane must explain the missing key, got:\n{rendered}"
    );
    assert!(
        rendered.contains("Press k"),
        "the full checklist must keep its first step, got:\n{rendered}"
    );
}

/// The measured fit has to agree with the real renderer.
///
/// `wrapped_height` is our own model of what `Paragraph` does; the classifier
/// would happily pass its own test while being optimistic about the real
/// wrapping. So assert against the painted buffer instead: wherever the full
/// checklist is painted, its *last* line survives. Showing the opening lines and
/// losing the tail is precisely the bc#6311 symptom.
#[test]
fn full_checklist_is_never_clipped_at_a_size_that_renders_it() {
    let mut rendered_full = 0;
    for width in [60u16, 70, 80, 100, 120, 160] {
        for height in [16u16, 20, 26, 34, 44] {
            let rendered = setup_overlay_rendered(width, height);
            if !rendered.contains("needs an API key") {
                continue;
            }
            rendered_full += 1;
            // Single word, so it cannot be split by a wrap at any width.
            assert!(
                rendered.contains("guide."),
                "the checklist painted at {width}x{height} but its last line was \
                 clipped:\n{rendered}"
            );
        }
    }
    assert!(
        rendered_full > 0,
        "no size in the sweep painted the full checklist, so this proved nothing"
    );
}

/// The size policy itself: whichever variant the classifier picks, that
/// variant's content has to fit the rectangle.
///
/// This is the property a fixed-threshold policy cannot hold. "At least 44x14"
/// looks right against an 84-column box and still clips at 44 columns, where the
/// same checklist wraps to 20 rows (bc#6311). Measuring the copy is the only
/// version that survives the copy changing (bc#6312).
#[test]
fn setup_overlay_fit_never_picks_content_taller_than_the_pane() {
    use super::overlays::{
        setup_overlay_fit, setup_overlay_lines, setup_overlay_short_lines, wrapped_height,
        SetupOverlayFit,
    };
    use ratatui::layout::Rect;

    let guide = setup_guide_missing_key();
    let mut seen_full = false;
    let mut seen_short = false;
    let mut seen_suppressed = false;

    for width in [8u16, 20, 24, 30, 44, 56, 70, 84, 120] {
        for height in [2u16, 3, 5, 8, 14, 20, 24, 40] {
            let area = Rect::new(0, 0, width, height);
            let config = RenderConfig::default();
            let fit = setup_overlay_fit(area, guide, &config);
            let lines = match fit {
                SetupOverlayFit::Full => {
                    seen_full = true;
                    setup_overlay_lines(guide, &config)
                }
                SetupOverlayFit::Short => {
                    seen_short = true;
                    setup_overlay_short_lines(guide, &config)
                }
                SetupOverlayFit::Suppressed => {
                    seen_suppressed = true;
                    continue;
                }
            };
            let needed = wrapped_height(&lines, width - 4);
            assert!(
                needed <= height - 4,
                "{fit:?} chosen at {width}x{height}, but its content needs {needed} rows \
                 in a body {} rows tall",
                height - 4
            );
        }
    }

    // Suppressing everything would satisfy the assertion above vacuously.
    assert!(
        seen_full,
        "no rectangle in the sweep rendered the checklist"
    );
    assert!(seen_short, "no rectangle in the sweep rendered the pointer");
    assert!(seen_suppressed, "no rectangle in the sweep was suppressed");
}
