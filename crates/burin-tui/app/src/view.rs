//! The whole-screen layout draw (`#1369`). Pure render over the app's stores —
//! header / transcript / composer / status-bar, stacked in an inline viewport.
//!
//! Kept separate from the event loop so the layout is a thin function of
//! immutable state; the loop owns mutation, this owns pixels.
//!
//! The module root owns the [`ViewModel`] and the top-level [`draw`] /
//! [`draw_linear`] / [`draw_overlay`] dispatch. The panels themselves live in
//! sibling modules: [`chrome`] (header / status bar / composer), [`overlays`]
//! (the full-screen overlays), and [`format`] (shared label/duration helpers).

#[cfg(test)]
mod canonical_session_tests;
mod chrome;
#[cfg(test)]
mod context_headroom_tests;
mod format;
#[cfg(test)]
mod header_liveness_tests;
mod inference_speed;
#[cfg(test)]
mod inference_speed_tests;
mod model_label;
mod model_picker;
mod overlays;
mod plan_workspace;
#[cfg(test)]
mod status_line_detail_tests;
#[cfg(test)]
mod steering_tests;
mod support_report_overlay;
#[cfg(test)]
mod tests;

use std::time::Instant;

use ratatui::layout::{Constraint, Layout, Position, Rect};
use ratatui::widgets::{Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_render::{
    approval, render_linear, render_transcript, Composer, RenderConfig, TranscriptCache,
    TranscriptTail, TurnActivity,
};
use burin_tui_state::{
    ActiveSkillSnapshot, AgentStatus, NoticeKind, Overlay, RunningHeader, RuntimeStore,
    SessionTimelineStore, TimelineStore,
};
use burin_tui_util::setup_guide::SetupGuide;
use burin_tui_util::skill_state::SkillStateSnapshot;
use burin_tui_widgets::ListPicker;

use crate::core::{
    ComposerMenu, ModelPickerState, OverlayData, PendingApproval, PendingSteeringMessage,
    PlanWorkspace,
};

use chrome::{
    composer_height, composer_menu_height, draw_composer_menu, draw_follow_up_chips, draw_header,
    draw_pending_steering, draw_status_bar, follow_up_height, pending_steering_height,
    status_bar_height,
};
use overlays::{
    draw_catalog_overlay, draw_changelog_overlay, draw_channels_overlay, draw_debug_overlay,
    draw_feedback_overlay, draw_info_overlay, draw_prompt_history_search_overlay,
    draw_review_overlay, draw_settings_overlay, draw_setup_overlay, draw_stats_overlay,
    draw_subagents_overlay, draw_timeline_overlay, draw_transcript_search_overlay,
};
use support_report_overlay::draw_support_report_overlay;

pub(crate) use model_label::selected_model_label;
pub use model_label::ModelLabel;

/// A status-bar notice projected for one draw: its text plus the kind that
/// drives styling and (elsewhere) lifetime.
#[derive(Clone, Copy)]
pub struct NoticeModel<'a> {
    pub text: &'a str,
    pub kind: NoticeKind,
    pub transcript_seq: Option<u64>,
}

/// Everything the view needs to draw one frame. Borrowed, not owned — the loop
/// holds the stores and lends them for the duration of the draw.
pub struct ViewModel<'a> {
    /// Project/workspace root the session is attached to.
    pub project_root: &'a str,
    pub timeline: &'a TimelineStore,
    pub harn_timeline: &'a SessionTimelineStore,
    pub runtime: &'a RuntimeStore,
    /// Latest Harn-measured request on the currently selected model, if any.
    pub context_headroom: Option<crate::context_headroom::ContextHeadroom>,
    pub composer: &'a Composer,
    /// Whether the leading `/token` in the composer names a known command
    /// (built-in, alias, or custom) — drives the input highlight so an invalid
    /// slash command is not painted with the valid-command color (bc#4838).
    pub slash_input_known: bool,
    /// Transcript top offset, or the tail-follow sentinel while streaming.
    pub scroll: u16,
    /// Monotonic animation frame used by running-state chrome.
    pub spinner_frame: usize,
    /// Recent-turn window size (resolved from `BURIN_TUI_VISIBLE_TURNS`).
    pub visible_turns: usize,
    /// The status-bar notice shown this frame, if any. Its kind decides styling
    /// (transient confirmations render dim; sticky errors/warnings render in the
    /// warning color).
    pub notice: Option<NoticeModel<'a>>,
    /// The active full-screen overlay, if any (drawn over the base layout).
    pub overlay: Overlay,
    /// The in-flight approval modal, if one is mounted (drawn over everything).
    pub approval: Option<&'a PendingApproval>,
    /// The model/sessions picker backing the corresponding overlay, if mounted.
    pub picker: Option<&'a ListPicker>,
    /// Catalog-driven presets/family model picker, when that overlay is open.
    pub model_picker: Option<&'a ModelPickerState>,
    /// Canonical collaborative plan plus transient workspace focus/edit state.
    pub plan_workspace: Option<&'a PlanWorkspace>,
    /// Catalog-derived first-run model/provider setup guidance.
    pub setup_guide: &'a SetupGuide,
    /// Prepared data for non-picker overlays.
    pub overlay_data: &'a OverlayData,
    /// Grounded post-turn follow-up chips shown above the composer.
    pub follow_up_suggestions: &'a [crate::core::FollowUpSuggestion],
    /// The inline composer autocomplete menu, if mounted.
    pub composer_menu: Option<&'a ComposerMenu>,
    /// The active UI theme (`auto` | `dark` | `light`), shown in the header.
    pub theme: &'a str,
    /// Compact build identity (`v<version> <sha>`) shown as a dim header chip so
    /// the running binary's commit is always glanceable. Empty to omit the chip.
    pub build_identity: &'a str,
    /// Active ACP session id, if the engine has opened one.
    pub session_id: Option<&'a str>,
    /// Compact label for the active provider/model selection: friendly name
    /// plus optional speed/quality tier, rendered subtly in the header.
    pub model_label: ModelLabel,
    /// One-based position among this conversation's rewind branches, and
    /// their count, when it has siblings.
    pub branch_position: Option<(usize, usize)>,
    /// Whether Harn advertised `session/load`.
    pub session_load_supported: bool,
    /// Label for an in-flight session load, if any.
    pub pending_session_load_label: Option<&'a str>,
    /// JSON-RPC id of the active prompt request, if a turn is running.
    pub active_prompt_id: Option<u64>,
    /// User steering submitted while the active turn is running.
    pub pending_steering: &'a [PendingSteeringMessage],
    /// Harn skills active for the current or most recent turn.
    pub active_skills: &'a [ActiveSkillSnapshot],
    /// Harn skill activation/load states for the current or most recent turn.
    pub skill_states: &'a [SkillStateSnapshot],
    /// Frame timestamp used for elapsed running-time display.
    pub now: Instant,
    /// Session-scoped debug toggle.
    pub debug_enabled: bool,
    /// How much of the transcript is being shown. The debug overlay reports
    /// the level itself rather than the verbose boolean derived from it, so
    /// the overlay and the transcript name one fact one way.
    pub density: burin_tui_state::TranscriptDensity,
    /// Tool names carrying a remembered allow or deny decision this session.
    pub session_remembered_tool_count: usize,
    /// Output size that triggers full tool-result spooling.
    pub tool_result_spool_threshold_bytes: usize,
    /// In-flight MCP catalog request id.
    pub pending_mcp_catalog_request_id: Option<u64>,
    /// In-flight MCP authorize request id.
    pub pending_mcp_authorize_request_id: Option<u64>,
    /// In-flight MCP OAuth callback request id.
    pub pending_mcp_callback_request_id: Option<u64>,
    /// Provider currently collecting hidden credential input in the composer.
    pub pending_credential_label: Option<&'a str>,
    /// In-flight Harn timeline query request id.
    pub pending_session_timeline_query_request_id: Option<u64>,
    /// In-flight Harn timeline subscribe request id.
    pub pending_session_timeline_subscribe_request_id: Option<u64>,
    /// Whether an MCP catalog refresh is queued on the runtime loop.
    pub queued_mcp_catalog_refresh: bool,
    /// Whether a Harn timeline query is queued on the runtime loop.
    pub queued_session_timeline_query: bool,
    /// Whether a Harn timeline subscribe is queued on the runtime loop.
    pub queued_session_timeline_subscribe: bool,
    /// Pending MCP auth cue, shown as `server/resource`.
    pub queued_mcp_auth: Option<(&'a str, &'a str)>,
    /// Per-message memo of rendered assistant markdown, lent immutably for the
    /// draw (interior-mutable). Avoids re-parsing every visible bubble on every
    /// frame — see [`TranscriptCache`].
    pub transcript_cache: &'a TranscriptCache,
    /// The conversation ends with a message nothing has answered.
    pub unanswered: bool,
}

/// Composer placeholder text, mirroring the TS prompt-input placeholder.
const COMPOSER_PLACEHOLDER: &str = "Type a task, or / for commands…";

/// Classify the composer's leading `/token` against the command registry (and
/// loaded custom commands) for [`ViewModel::slash_input_known`]. Computed once
/// per frame at the boundary that owns command knowledge, so the composer's
/// highlight reflects the match state (bc#4838). A buffer with no leading
/// `/token` never paints a slash highlight, so it defaults to "known" and plain
/// text is never danger-tinted.
pub(crate) fn slash_input_known(
    composer: &Composer,
    custom: &[burin_tui_commands::CustomSlashCommand],
) -> bool {
    composer
        .leading_slash_command()
        .is_none_or(|token| burin_tui_commands::is_known_slash_input(&token, custom))
}

/// Draw the full UI for one frame. Returns the cursor position the composer
/// reported (so the caller can leave the terminal caret where the user types),
/// or `None` when the composer area was too small.
///
/// `config` carries the resolved glyph/theme/screen-reader presentation policy.
/// When [`RenderConfig::accessible`] is set, the draw routes to the flat,
/// linear [`render_linear`] layout instead of the 2D panel layout.
pub fn draw(frame: &mut Frame, model: &ViewModel, config: &RenderConfig) -> Option<Position> {
    if config.accessible {
        return draw_linear(frame, model, config);
    }
    // Header (1) / transcript (fill) / optional autocomplete menu / optional
    // follow-up chips / optional pending steering / composer (auto, min 3) /
    // status (1).
    let composer_height = composer_height(model.composer, frame.area().width);
    let menu_height = composer_menu_height(model.composer_menu);
    let follow_up_height = follow_up_height(model.follow_up_suggestions);
    let steering_height = pending_steering_height(model.pending_steering);
    let status_height = status_bar_height(model, config);
    // Absent rows are zero-height; their draw functions no-op on empty data.
    let [header_area, transcript_area, menu_area, follow_up_area, steering_area, composer_area, status_area] =
        Layout::vertical([
            Constraint::Length(1),
            Constraint::Min(0),
            Constraint::Length(menu_height),
            Constraint::Length(follow_up_height),
            Constraint::Length(steering_height),
            Constraint::Length(composer_height),
            Constraint::Length(status_height),
        ])
        .areas(frame.area());

    draw_header(frame, header_area, model, config);
    draw_follow_up_chips(frame, follow_up_area, model, config);
    draw_pending_steering(frame, steering_area, model, config);
    let running = model.runtime.running_header(model.now);
    render_transcript(
        frame,
        transcript_area,
        model.timeline,
        model.scroll,
        model.visible_turns,
        model.transcript_cache,
        config,
        turn_activity(model.runtime.status(), running.as_ref())
            .map(TranscriptTail::Activity)
            .or(model.unanswered.then_some(TranscriptTail::Unanswered)),
        model.spinner_frame,
    );
    if let Some(menu) = model.composer_menu {
        draw_composer_menu(frame, menu_area, menu, config);
    }
    let cursor = render_composer(frame, composer_area, model, config);
    draw_status_bar(frame, status_area, model, config);

    // Overlays + the approval modal paint over the base layout. The approval
    // modal wins because it is the most urgent surface. It stops above the
    // status bar, so a tall card never hides how to quit.
    if let Some(pending) = model.approval {
        let screen = frame.area();
        approval::render(
            frame,
            Rect {
                height: status_area.y.saturating_sub(screen.y),
                ..screen
            },
            &pending.request,
            &pending.state,
            pending.owns_navigation(model.composer),
            config,
        );
        // The modal owns focus; suppress the composer caret.
        return None;
    }
    if model.overlay.is_open() {
        draw_overlay(frame, model, config);
        return None;
    }
    cursor
}

/// Project the runtime's in-flight facts for the transcript's activity row.
///
/// `None` whenever no turn is running, which is what keeps the row out of an
/// idle transcript. The status bar builds its own label from the same
/// [`TurnActivity`] so the two surfaces cannot describe one turn differently
/// (bc#6313).
pub(crate) fn turn_activity<'a>(
    status: AgentStatus,
    running: Option<&'a RunningHeader>,
) -> Option<TurnActivity<'a>> {
    (status == AgentStatus::Running).then(|| running_activity(running))
}

/// The same facts for a caller that already knows the turn is in flight. A
/// header is still optional: the turn can be running before its first header
/// arrives, and elapsed simply starts at zero.
pub(crate) fn running_activity(running: Option<&RunningHeader>) -> TurnActivity<'_> {
    TurnActivity {
        elapsed: running.map(|header| header.elapsed).unwrap_or_default(),
        since_activity: running.and_then(|header| header.since_activity),
        detail: running.and_then(|header| header.phase.as_deref()),
    }
}

/// Draw the screen-reader (accessible) layout: a flat, linear, landmarked
/// transcript filling the screen, with the composer pinned at the bottom so the
/// user can still type. No header, no status bar, no overlays — every block is
/// in document order with a `[landmark]` tag. An in-flight approval still paints
/// over everything because it is the most urgent surface and the modal already
/// reads top-to-bottom.
fn draw_linear(frame: &mut Frame, model: &ViewModel, config: &RenderConfig) -> Option<Position> {
    let composer_height = composer_height(model.composer, frame.area().width);
    let follow_up_height = follow_up_height(model.follow_up_suggestions);
    let steering_height = pending_steering_height(model.pending_steering);
    let [main_area, follow_up_area, steering_area, composer_area] = Layout::vertical([
        Constraint::Min(0),
        Constraint::Length(follow_up_height),
        Constraint::Length(steering_height),
        Constraint::Length(composer_height),
    ])
    .areas(frame.area());

    let transcript_area = if let Some(headroom) = model.context_headroom {
        let rows = Layout::vertical([Constraint::Length(2), Constraint::Min(0)]).split(main_area);
        frame.render_widget(
            Paragraph::new(burin_tui_util::localized_format!(
                "[event] {}",
                headroom.accessible_status()
            ))
            .wrap(Wrap { trim: false }),
            rows[0],
        );
        rows[1]
    } else {
        main_area
    };
    render_linear(
        frame,
        transcript_area,
        model.timeline,
        model.runtime,
        config,
        model.scroll,
        model.transcript_cache,
        // Static in accessible mode (the spinner never animates), so the frame
        // tick is irrelevant — pass 0.
        0,
        model.now,
        model.unanswered,
    );
    draw_follow_up_chips(frame, follow_up_area, model, config);
    draw_pending_steering(frame, steering_area, model, config);
    let cursor = render_composer(frame, composer_area, model, config);

    if let Some(pending) = model.approval {
        approval::render(
            frame,
            frame.area(),
            &pending.request,
            &pending.state,
            pending.owns_navigation(model.composer),
            config,
        );
        return None;
    }
    cursor
}

/// Draw the active overlay over the base layout.
fn draw_overlay(frame: &mut Frame, model: &ViewModel, config: &RenderConfig) {
    use burin_tui_widgets::centered_rect;
    let area = if matches!(
        model.overlay,
        Overlay::ModelPicker | Overlay::PlanWorkspace | Overlay::SupportReport
    ) {
        // A 3-column family grid plus six effort rows must remain usable in a
        // conventional 80x20 terminal. Other text/list overlays stay compact.
        centered_rect(90, 90, frame.area())
    } else {
        centered_rect(70, 70, frame.area())
    };
    let area = if model.overlay == Overlay::SetupGuide {
        overlays::setup_overlay_area(area, model.setup_guide, config)
    } else if model.overlay == Overlay::Debug {
        let available = burin_tui_widgets::content_modal_rect(area, 120, area.height);
        let rows = overlays::wrapped_height(
            &overlays::debug_overlay_lines(model, config),
            available.width.saturating_sub(4),
        );
        burin_tui_widgets::content_modal_rect(available, 120, rows)
    } else if model.overlay == Overlay::SupportReport {
        support_report_overlay::overlay_area(area, &model.overlay_data.support_report, config)
    } else {
        area
    };
    // A pane too small for the first-run guide gets no overlay at all: the
    // clipped box was worse than the transcript it covered (bc#6311). Decided
    // before the `Clear` so suppression does not blank the layout underneath.
    if matches!(model.overlay, Overlay::SetupGuide)
        && overlays::setup_overlay_fit(area, model.setup_guide, config)
            == overlays::SetupOverlayFit::Suppressed
    {
        return;
    }
    // Clear behind every overlay so the base layout doesn't bleed through.
    frame.render_widget(ratatui::widgets::Clear, area);
    match (model.overlay, model.picker) {
        (Overlay::ModelPicker, _) if model.model_picker.is_some() => {
            model_picker::render(frame, area, model.model_picker.expect("checked"), config);
        }
        (Overlay::SessionsPicker, Some(picker)) => {
            picker.render(frame, area, burin_tui_util::localization::translate("Sessions"), config.palette.subtle)
        }
        (Overlay::RewindPicker, Some(picker)) => picker.render(
            frame,
            area,
            burin_tui_util::localization::translate("Rewind to before a message (the current branch stays in /sessions)"),
            config.palette.subtle,
        ),
        (Overlay::RewindScopePicker, Some(picker)) => picker.render(
            frame,
            area,
            "Rewind what? Files edited outside this conversation are never overwritten",
            config.palette.subtle,
        ),
        (Overlay::McpPicker, Some(picker)) => {
            picker.render(frame, area, burin_tui_util::localization::translate("MCP catalog"), config.palette.subtle)
        }
        (Overlay::ModelPicker, _) => draw_info_overlay(
            frame,
            area,
            burin_tui_util::localization::translate("Select model"),
            &[
                burin_tui_util::localization::translate("The model picker is open but its picker rows were not initialized."),
                burin_tui_util::localization::translate("Close and reopen /model; if this persists, the provider catalog failed to load."),
                burin_tui_util::localization::translate("Press Esc to close."),
            ],
            config,
        ),
        (Overlay::SessionsPicker, None) => draw_info_overlay(
            frame,
            area,
            burin_tui_util::localization::translate("Sessions"),
            &[
                burin_tui_util::localization::translate("The sessions picker is open but its picker rows were not initialized."),
                burin_tui_util::localization::translate("Close and reopen /sessions so the conversation catalog can be loaded."),
                burin_tui_util::localization::translate("Press Esc to close."),
            ],
            config,
        ),
        (Overlay::RewindPicker | Overlay::RewindScopePicker, None) => draw_info_overlay(
            frame,
            area,
            burin_tui_util::localization::translate("Rewind"),
            &[
                burin_tui_util::localization::translate("No earlier message can be rewound to."),
                burin_tui_util::localization::translate("Press Esc to close."),
            ],
            config,
        ),
        (Overlay::McpPicker, None) => draw_info_overlay(
            frame,
            area,
            burin_tui_util::localization::translate("MCP catalog"),
            &[
                burin_tui_util::localization::translate("The MCP catalog picker is open but its picker rows were not initialized."),
                burin_tui_util::localization::translate("Run /mcp refresh to request the live Harn MCP catalog."),
                burin_tui_util::localization::translate("Press Esc to close."),
            ],
            config,
        ),
        (Overlay::Timeline, _) => draw_timeline_overlay(frame, area, model, config),
        (Overlay::Stats, _) => draw_stats_overlay(frame, area, model, burin_tui_util::localization::translate("Session stats"), config),
        (Overlay::SessionOverview, _) => {
            draw_stats_overlay(frame, area, model, burin_tui_util::localization::translate("Session overview"), config)
        }
        (Overlay::Debug, _) => draw_debug_overlay(frame, area, model, config),
        (Overlay::Changelog, _) => draw_changelog_overlay(frame, area, model, config),
        (Overlay::Subagents, _) => {
            draw_subagents_overlay(frame, area, &model.overlay_data.subagents, config)
        }
        (Overlay::Channels, _) => {
            draw_channels_overlay(frame, area, &model.overlay_data.channels, config)
        }
        (Overlay::Prompts, _) => {
            draw_catalog_overlay(frame, area, burin_tui_util::localization::translate("Prompts"), &model.overlay_data.prompts, config)
        }
        (Overlay::SkillCatalog, _) => draw_catalog_overlay(
            frame,
            area,
            burin_tui_util::localization::translate("Skill catalog"),
            &model.overlay_data.skills,
            config,
        ),
        (Overlay::TranscriptSearch, _) => {
            draw_transcript_search_overlay(frame, area, model, config)
        }
        (Overlay::PromptHistorySearch, _) => {
            draw_prompt_history_search_overlay(frame, area, model, config)
        }
        (Overlay::FeedbackModal, _) => draw_feedback_overlay(frame, area, model, config),
        (Overlay::SupportReport, _) => {
            draw_support_report_overlay(frame, area, &model.overlay_data.support_report, config)
        }
        (Overlay::Review, _) => draw_review_overlay(frame, area, model, config),
        (Overlay::PlanWorkspace, _) => {
            if let Some(workspace) = model.plan_workspace {
                plan_workspace::draw(frame, area, workspace, config);
            } else {
                draw_info_overlay(
                    frame,
                    area,
                    burin_tui_util::localization::translate("Collaborative plan"),
                    &[
                        burin_tui_util::localization::translate("No canonical Harn plan document is loaded."),
                        burin_tui_util::localization::translate("Press Esc to close."),
                    ],
                    config,
                );
            }
        }
        (Overlay::SetupGuide, _) => draw_setup_overlay(frame, area, model, config),
        (Overlay::Settings, _) => {
            draw_settings_overlay(frame, area, &model.overlay_data.settings, config)
        }
        (Overlay::None, _) => {}
    }
}

fn render_composer(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) -> Option<Position> {
    if let Some(label) = model.pending_credential_label {
        let placeholder = burin_tui_util::localized_format!(
            "Enter credential for {label} (hidden)",
            label = label
        );
        model
            .composer
            .render_masked(frame, area, &placeholder, config)
    } else {
        let asks = model
            .approval
            .is_some_and(|open| open.request.request_id == approval::QUESTION_REQUEST);
        let placeholder = if asks {
            "Type your answer…"
        } else {
            COMPOSER_PLACEHOLDER
        };
        model.composer.render(
            frame,
            area,
            burin_tui_util::localization::translate(placeholder),
            model.slash_input_known,
            config,
        )
    }
}
