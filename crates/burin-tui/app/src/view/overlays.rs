//! Full-screen overlays painted over the base layout (timeline, stats, debug,
//! changelog, catalogs, channels, subagents, transcript search, feedback). Each
//! `draw_*_overlay` is a pure render over the borrowed [`ViewModel`] / prepared
//! pane data; the dispatch lives in the parent module's `draw_overlay`.

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_render::RenderConfig;
use burin_tui_state::{SessionTimelineNode, TimelineKind};
use burin_tui_util::format::format_bytes;
use burin_tui_util::setup_guide::SetupGuide;
use burin_tui_util::text::first_line;
use burin_tui_widgets::{content_modal_rect, dim_style_with, modal_block, panel};

use super::format::{
    age_label, bool_word, env_state, format_duration_ms, mode_label, one_line_preview, option_u64,
    role_label, status_word,
};
use super::ViewModel;

mod review;
use crate::core::{
    prompt_history_search_results, transcript_search_results, CatalogPane, ChannelPane,
    SettingsKind, SettingsPane, SettingsSection, SubagentHandoffPane, SubagentPane,
    PROMPT_HISTORY_SEARCH_RESULT_LIMIT, TRANSCRIPT_SEARCH_RESULT_LIMIT,
};
pub(super) use review::draw_review_overlay;

pub(super) fn draw_stats_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    title: &str,
    config: &RenderConfig,
) {
    let usage = model.runtime.usage();
    let message_count = model.timeline.message_count();
    let tool_rows = model.timeline.tool_calls().count();
    let notice_rows = model
        .timeline
        .len()
        .saturating_sub(message_count.saturating_add(tool_rows));
    let limits = model.runtime.spend_limits();
    let cost_cap = limits
        .max_cost_usd
        .map(|cap| format!("${cap:.2}"))
        .unwrap_or_else(|| "uncapped".to_string());
    let token_cap = limits
        .max_tokens
        .map(|cap| format!("{cap}"))
        .unwrap_or_else(|| "uncapped".to_string());
    let lines = vec![
        Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Mode: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(mode_label(model.runtime.mode())),
            Span::raw("   "),
            Span::styled(
                burin_tui_util::localization::translate("Status: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(status_word(model.runtime.status())),
        ]),
        Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Transcript: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(burin_tui_util::localized_format!(
                "{message_count} messages, {tool_rows} tool rows, {notice_rows} notices",
                message_count = message_count,
                notice_rows = notice_rows,
                tool_rows = tool_rows
            )),
        ]),
        Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("LLM: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(burin_tui_util::localized_format!(
                "{} calls, {} input / {} output tokens, cache {} read / {} write",
                usage.llm_calls,
                usage.input_tokens,
                usage.output_tokens,
                usage.cache_read_tokens,
                usage.cache_write_tokens
            )),
        ]),
        Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Speed: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(super::inference_speed::speed_summary(
                model.runtime.inference_speed(),
            )),
        ]),
        Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Tools: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(burin_tui_util::localized_format!(
                "{} calls",
                usage.tool_calls
            )),
        ]),
        Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Cost: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(burin_tui_util::localized_format!(
                "{}${:.4} spent, cost cap {cost_cap}, token cap {token_cap}",
                model.runtime.spent().prefix(),
                model.runtime.total_cost_usd(),
                cost_cap = cost_cap,
                token_cap = token_cap
            )),
        ]),
        Line::from(burin_tui_util::localization::translate(
            "Totals may omit setup and background calls.",
        )),
        Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Tool preview cache: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(burin_tui_util::localized_format!(
                "{} resident / {} cap, {} evictions",
                format_bytes(model.timeline.tool_result_resident_bytes() as u64),
                format_bytes(model.timeline.tool_result_resident_cap_bytes() as u64),
                model.timeline.tool_result_evictions()
            )),
        ]),
        Line::from(""),
        Line::from(Span::styled(
            burin_tui_util::localization::translate("Press Esc to close."),
            dim_style_with(config.palette.subtle),
        )),
    ];
    frame.render_widget(Paragraph::new(lines).block(panel(title)), area);
}

/// How much of the first-run guide the overlay rectangle can actually hold.
///
/// The overlay is a percentage of the frame, so a short pane yields a box too
/// small for the checklist. Painting it anyway clipped the content and collided
/// with the composer border (bc#6311): the user saw a broken box instead of a
/// next step. Deciding fit up front keeps that failure impossible.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SetupOverlayFit {
    /// The full checklist fits.
    Full,
    /// Only a one-or-two-line pointer fits.
    Short,
    /// Nothing legible fits; draw no overlay at all.
    Suppressed,
}

/// Narrowest body a sentence stays readable in. Below this the short pointer is
/// shredded a word or two per row, so suppressing beats painting it.
const SETUP_OVERLAY_MIN_BODY_WIDTH: u16 = 22;

/// Classify the overlay rectangle by measuring the content against it. One owner
/// for the size policy, so the suppression decision in `view::draw_overlay` and
/// the content choice here cannot disagree.
///
/// The check measures rather than compares against a fixed rectangle: the
/// checklist's height depends on the catalog-driven copy inside it and on how
/// that copy wraps at this width, so any constant we picked would be wrong for
/// some provider name (bc#6311, bc#6312).
pub(super) fn setup_overlay_fit(
    area: ratatui::layout::Rect,
    guide: &SetupGuide,
    config: &RenderConfig,
) -> SetupOverlayFit {
    // The shared modal chrome reserves one border and one padding cell per side.
    let body_width = area.width.saturating_sub(4);
    let body_height = area.height.saturating_sub(4);
    if body_width < SETUP_OVERLAY_MIN_BODY_WIDTH || body_height == 0 {
        return SetupOverlayFit::Suppressed;
    }
    if wrapped_height(&setup_overlay_lines(guide, config), body_width) <= body_height {
        SetupOverlayFit::Full
    } else if wrapped_height(&setup_overlay_short_lines(guide, config), body_width) <= body_height {
        SetupOverlayFit::Short
    } else {
        SetupOverlayFit::Suppressed
    }
}

/// Rows `lines` occupy once `Wrap { trim: true }` has folded them to `width`.
pub(super) fn wrapped_height(lines: &[Line<'_>], width: u16) -> u16 {
    lines
        .iter()
        .map(|line| wrapped_rows(&line_text(line), width))
        .fold(0, u16::saturating_add)
}

fn line_text(line: &Line<'_>) -> String {
    line.spans
        .iter()
        .map(|span| span.content.as_ref())
        .collect()
}

/// Greedy word wrap, matching what `Paragraph` does. A blank line still takes a
/// row; a word longer than the body spills onto as many rows as it needs.
fn wrapped_rows(text: &str, width: u16) -> u16 {
    let width = usize::from(width.max(1));
    let mut rows: usize = 1;
    let mut used: usize = 0;
    for word in text.split_whitespace() {
        let len = Line::raw(word).width();
        if len == 0 {
            continue;
        }
        let separator = usize::from(used > 0);
        if used + separator + len <= width {
            used += separator + len;
            continue;
        }
        let spill = (len - 1) / width;
        rows += 1 + spill;
        used = len - width * spill;
    }
    u16::try_from(rows).unwrap_or(u16::MAX)
}

/// The next actionable step; the detailed setup paths remain in `/setup`.
pub(super) fn setup_overlay_lines(guide: &SetupGuide, config: &RenderConfig) -> Vec<Line<'static>> {
    let action = if let Some(provider) = guide.missing_key_provider() {
        let name = guide
            .active_model
            .as_ref()
            .map_or(provider, |model| model.provider_name.as_str());
        burin_tui_util::localized_format!(
            "{name} needs an API key. Press k to add one.",
            name = name
        )
    } else {
        burin_tui_util::localization::translate("Type a task and press Enter to start.").to_string()
    };
    vec![
        Line::from(action),
        Line::from(burin_tui_util::localization::translate(
            "Need another provider or more detail? Run /model or /setup status.",
        )),
        Line::from(burin_tui_util::localization::translate(
            "Press p to review where model requests may go.",
        )),
        Line::from(Span::styled(
            burin_tui_util::localization::translate(
                "Start typing to close. Esc closes. /setup dismiss hides this guide.",
            ),
            dim_style_with(config.palette.subtle),
        )),
    ]
}

/// Size the card from the same text the renderer will paint.
pub(super) fn setup_overlay_area(
    area: ratatui::layout::Rect,
    guide: &SetupGuide,
    config: &RenderConfig,
) -> ratatui::layout::Rect {
    let available = content_modal_rect(area, 88, area.height);
    let lines = match setup_overlay_fit(available, guide, config) {
        SetupOverlayFit::Full => setup_overlay_lines(guide, config),
        SetupOverlayFit::Short => setup_overlay_short_lines(guide, config),
        SetupOverlayFit::Suppressed => return available,
    };
    content_modal_rect(
        available,
        88,
        wrapped_height(&lines, available.width.saturating_sub(4)),
    )
}

/// The small-pane variant: the single next step and how to dismiss. Points at
/// `/keys` rather than reproducing the checklist, so it stays legible in a
/// short pane instead of clipping.
pub(super) fn setup_overlay_short_lines(
    guide: &SetupGuide,
    config: &RenderConfig,
) -> Vec<Line<'static>> {
    let action = match guide.missing_key_provider() {
        Some(_) => "Press k to add a provider key, or run /keys.",
        None => "Type a task and press Enter to start.",
    };
    vec![
        Line::from(action),
        Line::from(burin_tui_util::localization::translate(
            "p: inference privacy",
        )),
        Line::from(Span::styled(
            burin_tui_util::localization::translate("Esc closes, /setup dismiss hides this."),
            dim_style_with(config.palette.subtle),
        )),
    ]
}

pub(super) fn draw_setup_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let guide = model.setup_guide;
    let lines = match setup_overlay_fit(area, guide, config) {
        SetupOverlayFit::Full => setup_overlay_lines(guide, config),
        SetupOverlayFit::Short => setup_overlay_short_lines(guide, config),
        // `view::draw_overlay` skips the paint entirely in this case; guard here
        // too so a future caller cannot reintroduce the clipped box.
        SetupOverlayFit::Suppressed => return,
    };
    frame.render_widget(
        Paragraph::new(lines)
            .block(modal_block(burin_tui_util::localization::translate(
                "Get started",
            )))
            .wrap(Wrap { trim: true }),
        area,
    );
}

pub(super) fn draw_timeline_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let mut lines = vec![Line::from(Span::styled(
        burin_tui_util::localized_format!(
            "{} Harn nodes, {} spans, {} channel nodes",
            model.harn_timeline.len(),
            model.harn_timeline.span_count(),
            model.harn_timeline.channel_count()
        ),
        dim_style_with(config.palette.subtle),
    ))];
    if let Some(error) = model.harn_timeline.last_error() {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!("Harn timeline unavailable: {error}", error = error),
            dim_style_with(config.palette.subtle),
        )));
    }
    if !model.harn_timeline.is_loaded() && model.harn_timeline.last_error().is_none() {
        lines.push(Line::from(""));
        lines.push(Line::from(burin_tui_util::localization::translate(
            "Loading Harn session timeline...",
        )));
    } else if model.harn_timeline.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(burin_tui_util::localization::translate(
            "No Harn timeline nodes have been recorded yet.",
        )));
        if model.harn_timeline.last_error().is_some() && !model.timeline.is_empty() {
            lines.push(Line::from(""));
            lines.push(Line::from(Span::styled(
                burin_tui_util::localization::translate("Offline fallback: local transcript rows"),
                dim_style_with(config.palette.subtle),
            )));
            push_local_timeline_fallback_lines(&mut lines, area, model);
        }
    } else {
        let visible_rows = usize::from(area.height.saturating_sub(6)).max(1);
        let tree_rows = model.harn_timeline.tree_nodes();
        let start = tree_rows.len().saturating_sub(visible_rows);
        for (node, depth) in tree_rows.into_iter().skip(start) {
            lines.push(Line::from(harn_timeline_line(node, depth)));
        }
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate("Harn session timeline. Press Esc to close."),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(burin_tui_util::localization::translate("Timeline")))
            .wrap(Wrap { trim: true }),
        area,
    );
}

fn push_local_timeline_fallback_lines(
    lines: &mut Vec<Line<'static>>,
    area: ratatui::layout::Rect,
    model: &ViewModel,
) {
    let visible_rows = usize::from(area.height.saturating_sub(10)).max(1);
    let mut recent = model
        .timeline
        .items()
        .iter()
        .rev()
        .take(visible_rows)
        .collect::<Vec<_>>();
    recent.reverse();
    for item in recent {
        lines.push(Line::from(format!(
            "#{:03} {:>7} {}",
            item.seq,
            age_label(item.ts),
            timeline_item_summary(&item.kind)
        )));
    }
}

fn harn_timeline_line(node: &SessionTimelineNode, depth: usize) -> String {
    let indent = "| ".repeat(depth.min(8));
    let branch = if node.children.is_empty() { "- " } else { "+ " };
    let duration = node
        .duration_ms
        .map(format_duration_ms)
        .unwrap_or_else(|| "observed".to_string());
    let link_count = if node.links.is_empty() {
        String::new()
    } else {
        burin_tui_util::localized_format!(" | {} link(s)", node.links.len())
    };
    format!(
        "{}{}{}/{} {}#{} [{}] {}{}",
        indent,
        branch,
        node.category,
        node.kind,
        node.name,
        short_harn_node_id(&node.id),
        node.status,
        duration,
        link_count
    )
}

fn short_harn_node_id(id: &str) -> String {
    const MAX_CHARS: usize = 18;
    if id.chars().count() <= MAX_CHARS {
        return id.to_string();
    }
    let tail = id
        .rsplit(':')
        .next()
        .filter(|part| !part.is_empty())
        .unwrap_or(id);
    if tail.chars().count() <= MAX_CHARS {
        tail.to_string()
    } else {
        tail.chars().take(MAX_CHARS).collect()
    }
}

pub(super) fn debug_overlay_lines<'a>(
    model: &'a ViewModel,
    config: &RenderConfig,
) -> Vec<Line<'a>> {
    let usage = model.runtime.usage();
    let limits = model.runtime.spend_limits();
    let message_count = model.timeline.message_count();
    let tool_count = model.timeline.tool_calls().count();
    let notice_count = model
        .timeline
        .len()
        .saturating_sub(message_count.saturating_add(tool_count));
    let session_load = if model.session_load_supported {
        "supported"
    } else {
        "unsupported"
    };
    let pending_load = model.pending_session_load_label.unwrap_or("none");
    let pending_mcp = burin_tui_util::localized_format!(
        "catalog={} authorize={} callback={} queued_refresh={}",
        option_u64(model.pending_mcp_catalog_request_id),
        option_u64(model.pending_mcp_authorize_request_id),
        option_u64(model.pending_mcp_callback_request_id),
        bool_word(model.queued_mcp_catalog_refresh)
    );
    let pending_harn_timeline = burin_tui_util::localized_format!(
        "query={} subscribe={} queued_query={} queued_subscribe={} subscription={}",
        option_u64(model.pending_session_timeline_query_request_id),
        option_u64(model.pending_session_timeline_subscribe_request_id),
        bool_word(model.queued_session_timeline_query),
        bool_word(model.queued_session_timeline_subscribe),
        model.harn_timeline.subscription_id().unwrap_or("none")
    );
    let queued_auth = model
        .queued_mcp_auth
        .map(|(server, resource)| format!("{server}/{resource}"))
        .unwrap_or_else(|| "none".to_string());
    let cost_cap = limits
        .max_cost_usd
        .map(|cap| format!("${cap:.2}"))
        .unwrap_or_else(|| "uncapped".to_string());
    let token_cap = limits
        .max_tokens
        .map(|cap| cap.to_string())
        .unwrap_or_else(|| "uncapped".to_string());

    let mut lines = vec![
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Project: "), dim_style_with(config.palette.subtle)),
            Span::raw(model.project_root.to_string()),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Session: "), dim_style_with(config.palette.subtle)),
            Span::raw(model.session_id.unwrap_or(burin_tui_util::localization::translate("starting"))),
            Span::styled(burin_tui_util::localization::translate(", load "), dim_style_with(config.palette.subtle)),
            Span::raw(session_load),
            Span::styled(burin_tui_util::localization::translate(", pending "), dim_style_with(config.palette.subtle)),
            Span::raw(pending_load.to_string()),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Runtime: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("{}, {}, active_prompt={}",
                mode_label(model.runtime.mode()),
                status_word(model.runtime.status()),
                option_u64(model.active_prompt_id))),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Flags: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("debug={} density={} remembered_tools={} theme={}",
                bool_word(model.debug_enabled),
                model.density.as_str(),
                model.session_remembered_tool_count,
                model.theme)),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Usage: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("{} in / {} out / {} total, {}, {}, {}${:.4}",
                usage.input_tokens,
                usage.output_tokens,
                model.runtime.total_tokens(),
                burin_tui_util::metadata_line::count_noun(usage.llm_calls, "LLM call"),
                burin_tui_util::metadata_line::count_noun(usage.tool_calls, "tool call"),
                model.runtime.spent().prefix(),
                model.runtime.total_cost_usd())),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Limits: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("cost {cost_cap}, tokens {token_cap}", cost_cap = cost_cap, token_cap = token_cap)),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Timeline: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("{} events, {message_count} messages, {tool_count} tools, {notice_count} notices, streaming={}",
                model.timeline.len(),
                bool_word(model.timeline.is_streaming()), message_count = message_count, notice_count = notice_count, tool_count = tool_count)),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Harn timeline: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("{} nodes, {} spans, {} channel nodes, loaded={}, {pending_harn_timeline}",
                model.harn_timeline.len(),
                model.harn_timeline.span_count(),
                model.harn_timeline.channel_count(),
                bool_word(model.harn_timeline.is_loaded()), pending_harn_timeline = pending_harn_timeline)),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Tool result memory: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("{} resident / {} cap, save threshold {}, {} evictions",
                format_bytes(model.timeline.tool_result_resident_bytes() as u64),
                format_bytes(model.timeline.tool_result_resident_cap_bytes() as u64),
                format_bytes(model.tool_result_spool_threshold_bytes as u64),
                model.timeline.tool_result_evictions())),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("MCP: "), dim_style_with(config.palette.subtle)),
            Span::raw(pending_mcp),
            Span::styled(burin_tui_util::localization::translate(", queued_auth="), dim_style_with(config.palette.subtle)),
            Span::raw(queued_auth),
        ]),
        Line::from(vec![
            Span::styled(burin_tui_util::localization::translate("Env: "), dim_style_with(config.palette.subtle)),
            Span::raw(burin_tui_util::localized_format!("BURIN_TUI_DEBUG={} BURIN_TUI_ACP_TRACE={} BURIN_TUI_TOOL_RESULT_CAP_BYTES={}",
                env_state("BURIN_TUI_DEBUG"),
                env_state("BURIN_TUI_ACP_TRACE"),
                env_state("BURIN_TUI_TOOL_RESULT_CAP_BYTES"))),
        ]),
        Line::from(""),
        Line::from(Span::styled(burin_tui_util::localization::translate("Press Esc to close."), dim_style_with(config.palette.subtle))),
    ];
    if !model.build_identity.is_empty() {
        lines.insert(
            0,
            Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("Build: "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(model.build_identity),
            ]),
        );
    }
    lines
}

pub(super) fn draw_debug_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    frame.render_widget(
        Paragraph::new(debug_overlay_lines(model, config))
            .block(modal_block(burin_tui_util::localization::translate(
                "Debug",
            )))
            .wrap(Wrap { trim: true }),
        area,
    );
}

pub(super) fn draw_changelog_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let mut lines = Vec::new();
    if model.overlay_data.changelog_lines.is_empty() {
        lines.push(Line::from(burin_tui_util::localization::translate(
            "No changelog entries loaded.",
        )));
    } else {
        lines.extend(
            model
                .overlay_data
                .changelog_lines
                .iter()
                .map(|line| Line::from(line.clone())),
        );
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate("Press Esc to close."),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(burin_tui_util::localization::translate("Changelog")))
            .wrap(Wrap { trim: true }),
        area,
    );
}

pub(super) fn draw_catalog_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    title: &str,
    pane_data: &CatalogPane,
    config: &RenderConfig,
) {
    let mut lines = Vec::new();
    if let Some(summary) = &pane_data.summary {
        lines.push(Line::from(Span::styled(
            summary.clone(),
            dim_style_with(config.palette.subtle),
        )));
    }
    lines.push(Line::from(vec![
        Span::styled(
            burin_tui_util::localization::translate("Entries: "),
            dim_style_with(config.palette.subtle),
        ),
        Span::raw(pane_data.total.to_string()),
    ]));
    lines.push(Line::from(""));

    if pane_data.rows.is_empty() {
        lines.push(Line::from(if pane_data.empty_message.is_empty() {
            burin_tui_util::localization::translate("No catalog entries were found.").to_string()
        } else {
            pane_data.empty_message.clone()
        }));
    } else {
        let visible_rows = (usize::from(area.height.saturating_sub(7)) / 2).max(1);
        for (index, row) in pane_data.rows.iter().take(visible_rows).enumerate() {
            lines.push(Line::from(vec![
                Span::styled(
                    format!("{:>2}. ", index + 1),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(row.title.clone()),
            ]));
            lines.push(Line::from(Span::styled(
                format!("    {}", row.detail),
                dim_style_with(config.palette.subtle),
            )));
        }
        let hidden = pane_data.rows.len().saturating_sub(visible_rows);
        if hidden > 0 {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localized_format!(
                    "... {hidden} more not shown in this viewport.",
                    hidden = hidden
                ),
                dim_style_with(config.palette.subtle),
            )));
        }
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate("Press Esc to close."),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(title))
            .wrap(Wrap { trim: true }),
        area,
    );
}

pub(super) fn draw_channels_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    pane_data: &ChannelPane,
    config: &RenderConfig,
) {
    let mut lines = Vec::new();
    if let Some(summary) = &pane_data.summary {
        lines.push(Line::from(Span::styled(
            summary.clone(),
            dim_style_with(config.palette.subtle),
        )));
    }
    lines.push(Line::from(vec![
        Span::styled(
            burin_tui_util::localization::translate("Channels: "),
            dim_style_with(config.palette.subtle),
        ),
        Span::raw(pane_data.total_channels.to_string()),
        Span::styled(
            burin_tui_util::localization::translate("   Events: "),
            dim_style_with(config.palette.subtle),
        ),
        Span::raw(pane_data.total_events.to_string()),
    ]));
    lines.push(Line::from(""));

    if pane_data.rows.is_empty() {
        lines.push(Line::from(if pane_data.empty_message.is_empty() {
            burin_tui_util::localization::translate("No channel receipts observed in this session.")
                .to_string()
        } else {
            pane_data.empty_message.clone()
        }));
    } else {
        let visible_rows = (usize::from(area.height.saturating_sub(7)) / 2).max(1);
        for (index, row) in pane_data.rows.iter().take(visible_rows).enumerate() {
            lines.push(Line::from(vec![
                Span::styled(
                    format!("{:>2}. ", index + 1),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(row.title.clone()),
            ]));
            lines.push(Line::from(Span::styled(
                format!("    {}", row.detail),
                dim_style_with(config.palette.subtle),
            )));
        }
        let hidden = pane_data.rows.len().saturating_sub(visible_rows);
        if hidden > 0 {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localized_format!(
                    "... {hidden} more not shown in this viewport.",
                    hidden = hidden
                ),
                dim_style_with(config.palette.subtle),
            )));
        }
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate("Press Esc to close."),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(burin_tui_util::localization::translate("Channels")))
            .wrap(Wrap { trim: true }),
        area,
    );
}

pub(super) fn draw_subagents_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    pane_data: &SubagentPane,
    config: &RenderConfig,
) {
    let mut lines = Vec::new();
    if let Some(summary) = &pane_data.summary {
        lines.push(Line::from(Span::styled(
            summary.clone(),
            dim_style_with(config.palette.subtle),
        )));
    }
    if let Some(session_id) = &pane_data.session_id {
        lines.push(Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Session: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(session_id.clone()),
        ]));
    }
    lines.push(Line::from(vec![
        Span::styled(
            burin_tui_util::localization::translate("Subagents: "),
            dim_style_with(config.palette.subtle),
        ),
        Span::raw(pane_data.total_workers.to_string()),
    ]));
    lines.push(Line::from(""));

    if pane_data.rows.is_empty() {
        lines.push(Line::from(if pane_data.empty_message.is_empty() {
            burin_tui_util::localization::translate("No subagents are registered for this session.")
                .to_string()
        } else {
            pane_data.empty_message.clone()
        }));
    } else {
        let visible_rows = (usize::from(area.height.saturating_sub(13)) / 2).max(1);
        for (index, row) in pane_data.rows.iter().take(visible_rows).enumerate() {
            lines.push(Line::from(vec![
                Span::styled(
                    format!("{:>2}. ", index + 1),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(row.title.clone()),
            ]));
            lines.push(Line::from(Span::styled(
                format!("    {}", row.detail),
                dim_style_with(config.palette.subtle),
            )));
        }
        let hidden = pane_data.rows.len().saturating_sub(visible_rows);
        if hidden > 0 {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localized_format!(
                    "... {hidden} more not shown in this viewport.",
                    hidden = hidden
                ),
                dim_style_with(config.palette.subtle),
            )));
        }
    }

    if let Some(handoff) = &pane_data.last_handoff {
        append_subagent_handoff_lines(&mut lines, handoff, config);
    }

    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate(
            "Commands: /subagents refresh | pause|resume|cancel|stop <handle> | takeover parent|me",
        ),
        dim_style_with(config.palette.subtle),
    )));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate("Press Esc to close."),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(burin_tui_util::localization::translate("Subagents")))
            .wrap(Wrap { trim: true }),
        area,
    );
}

fn append_subagent_handoff_lines(
    lines: &mut Vec<Line<'static>>,
    handoff: &SubagentHandoffPane,
    config: &RenderConfig,
) {
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localized_format!(
            "Latest graceful stop: {} [{}]",
            handoff.handle,
            handoff.status
        ),
        Style::default()
            .fg(config.palette.info)
            .add_modifier(Modifier::BOLD),
    )));
    lines.push(Line::from(burin_tui_util::localized_format!(
        "  summary: {}",
        handoff.summary
    )));
    if let Some(anchor) = &handoff.workspace_anchor {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!("  workspace anchor: {anchor}", anchor = anchor),
            dim_style_with(config.palette.subtle),
        )));
    }
    if let Some(budget) = &handoff.budget {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!("  budget: {budget}", budget = budget),
            dim_style_with(config.palette.subtle),
        )));
    }
    if let Some(confidence) = &handoff.confidence {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!(
                "  confidence: {confidence}",
                confidence = confidence
            ),
            dim_style_with(config.palette.subtle),
        )));
    }
    if !handoff.evidence_refs.is_empty() {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate("  evidence:"),
            dim_style_with(config.palette.subtle),
        )));
        for evidence in handoff.evidence_refs.iter().take(3) {
            lines.push(Line::from(Span::styled(
                format!("    - {evidence}"),
                dim_style_with(config.palette.subtle),
            )));
        }
    }
    if !handoff.nested.is_empty() {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!("  nested summaries: {}", handoff.nested.len()),
            dim_style_with(config.palette.subtle),
        )));
        for row in handoff.nested.iter().take(3) {
            let indent = "  ".repeat(row.depth);
            lines.push(Line::from(Span::styled(
                format!("{indent}- {}: {}", row.handle, first_line(&row.summary)),
                dim_style_with(config.palette.subtle),
            )));
        }
    }
}

pub(super) fn draw_transcript_search_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let search = &model.overlay_data.transcript_search;
    let results = transcript_search_results(
        model.project_root,
        model.session_id,
        model.timeline,
        &search.query,
        TRANSCRIPT_SEARCH_RESULT_LIMIT,
    );
    let mut lines = Vec::new();
    if results.query.is_empty() {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate(
                "Recent transcript rows from the live timeline store:",
            ),
            dim_style_with(config.palette.subtle),
        )));
    } else {
        lines.push(Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Query: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(results.query.clone()),
            Span::styled(
                burin_tui_util::localized_format!("   {} match(es)", results.total),
                dim_style_with(config.palette.subtle),
            ),
        ]));
        if let Some(backend) = results.backend.as_deref() {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localized_format!("Harn search: {backend}", backend = backend),
                dim_style_with(config.palette.subtle),
            )));
        }
        if let Some(reason) = results.fallback_reason.as_deref() {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localized_format!("Fallback: {reason}", reason = reason),
                dim_style_with(config.palette.subtle),
            )));
        }
    }
    lines.push(Line::from(""));
    if results.rows.is_empty() {
        lines.push(Line::from(if results.query.is_empty() {
            burin_tui_util::localization::translate("No transcript events have been recorded yet.")
        } else {
            burin_tui_util::localization::translate("No transcript rows match the search query.")
        }));
    } else {
        let selected = search.selected.min(results.rows.len() - 1);
        for (index, row) in results.rows.iter().enumerate() {
            let marker = if index == selected { "> " } else { "  " };
            let line = format!("{marker}{}", row.display());
            if index == selected {
                lines.push(Line::from(Span::styled(
                    line,
                    Style::default()
                        .fg(config.palette.selected_text)
                        .bg(config.palette.selected_background)
                        .add_modifier(Modifier::BOLD),
                )));
            } else {
                lines.push(Line::from(line));
            }
        }
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate(
            "Type to search. Up/Down selects. Enter jumps. Esc closes.",
        ),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(burin_tui_util::localization::translate(
                "Transcript search",
            )))
            .wrap(Wrap { trim: true }),
        area,
    );
}

/// Ctrl+R prompt-history reverse search (#4051): the query line plus the
/// matching prior prompts, newest first, with the selected row highlighted.
pub(super) fn draw_prompt_history_search_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let search = &model.overlay_data.prompt_history_search;
    let matches = prompt_history_search_results(
        &search.entries,
        &search.query,
        PROMPT_HISTORY_SEARCH_RESULT_LIMIT,
    );
    let mut lines = Vec::new();
    if search.query.trim().is_empty() {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate("Recent prompts (newest first):"),
            dim_style_with(config.palette.subtle),
        )));
    } else {
        lines.push(Line::from(vec![
            Span::styled(
                burin_tui_util::localization::translate("Query: "),
                dim_style_with(config.palette.subtle),
            ),
            Span::raw(search.query.clone()),
            Span::styled(
                burin_tui_util::localized_format!("   {} match(es)", matches.len()),
                dim_style_with(config.palette.subtle),
            ),
        ]));
    }
    lines.push(Line::from(""));
    if matches.is_empty() {
        lines.push(Line::from(if search.entries.is_empty() {
            burin_tui_util::localization::translate("No prompts have been recorded yet.")
        } else {
            burin_tui_util::localization::translate("No prior prompts match the search query.")
        }));
    } else {
        let selected = search.selected.min(matches.len() - 1);
        for (index, entry) in matches.iter().enumerate() {
            let marker = if index == selected { "> " } else { "  " };
            let line = format!("{marker}{}", one_line_preview(entry));
            if index == selected {
                lines.push(Line::from(Span::styled(
                    line,
                    Style::default()
                        .fg(config.palette.selected_text)
                        .bg(config.palette.selected_background)
                        .add_modifier(Modifier::BOLD),
                )));
            } else {
                lines.push(Line::from(line));
            }
        }
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate(
            "Type to search. Up/Down selects. Enter fills the composer. Esc closes.",
        ),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(burin_tui_util::localization::translate(
                "Prompt history search",
            )))
            .wrap(Wrap { trim: true }),
        area,
    );
}

pub(super) fn draw_feedback_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let feedback = &model.overlay_data.feedback;
    let mut lines = Vec::new();
    match (&feedback.session_id, &feedback.path) {
        (Some(session_id), Some(path)) => {
            lines.push(Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("Session: "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(session_id.clone()),
            ]));
            lines.push(Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("Target: "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(path.display().to_string()),
            ]));
            lines.push(Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("Existing annotations: "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(feedback.existing_count.to_string()),
            ]));
        }
        _ => {
            lines.push(Line::from(burin_tui_util::localization::translate(
                "Feedback is stored per session; the engine has not opened a session yet.",
            )));
        }
    }
    if !feedback.draft.is_empty() {
        lines.push(Line::from(""));
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate("Draft:"),
            dim_style_with(config.palette.subtle),
        )));
        lines.push(Line::from(one_line_preview(&feedback.draft)));
    }
    lines.push(Line::from(""));
    lines.push(Line::from(burin_tui_util::localization::translate(
        "/feedback <note> records a note; /good and /bad record turn ratings.",
    )));
    lines.push(Line::from(burin_tui_util::localization::translate(
        "These notes stay on this machine. To report a problem, use /report.",
    )));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate("Press Esc to close."),
        dim_style_with(config.palette.subtle),
    )));
    frame.render_widget(
        Paragraph::new(lines)
            .block(panel(burin_tui_util::localization::translate("Feedback")))
            .wrap(Wrap { trim: true }),
        area,
    );
}

pub(super) fn draw_settings_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    pane: &SettingsPane,
    config: &RenderConfig,
) {
    let block = panel(burin_tui_util::localization::translate(
        if pane.is_privacy_only() {
            "AI privacy"
        } else {
            "Settings, ~/.burin/config.json"
        },
    ));
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let chunks = ratatui::layout::Layout::vertical([
        ratatui::layout::Constraint::Min(1),
        ratatui::layout::Constraint::Length(1),
    ])
    .split(inner);

    let cursor = pane.cursor();
    let editing = pane.is_editing();
    let edit_buffer = pane.edit_buffer().unwrap_or("");
    let mut lines: Vec<Line> = Vec::new();
    let mut flat_index = 0usize;
    let mut selected_rows = (0u16, 1u16);
    let selected_style = Style::default()
        .add_modifier(Modifier::REVERSED)
        .add_modifier(Modifier::BOLD);
    let label_width = 24usize;

    for section in pane.sections() {
        if !lines.is_empty() {
            lines.push(Line::from(""));
        }
        lines.push(Line::from(Span::styled(
            section.title.to_uppercase(),
            Style::default().add_modifier(Modifier::BOLD),
        )));
        if section.section == SettingsSection::Privacy {
            lines.push(Line::from(
                burin_tui_util::privacy_profile::INFERENCE_DISCLOSURE,
            ));
            lines.push(Line::from(burin_tui_util::localization::translate(
                "Changes stop the current task and reconnect this session.",
            )));
        }
        for row in &section.rows {
            let focused = flat_index == cursor;
            let value = if focused && editing {
                format!("{edit_buffer}\u{2588}")
            } else {
                row.value.clone()
            };
            let hint = match row.kind {
                SettingsKind::Action => "  \u{21b5}",
                _ => "",
            };
            let text = format!(
                "  {:<label_width$} {}{}",
                truncate_label(row.label, label_width),
                value,
                hint,
                label_width = label_width,
            );
            let style = if focused {
                selected_rows = (
                    wrapped_height(&lines, chunks[0].width),
                    wrapped_rows(&text, chunks[0].width),
                );
                selected_style
            } else {
                Style::default()
            };
            lines.push(Line::from(Span::styled(text, style)));
            flat_index += 1;
        }
        if section.section == SettingsSection::Privacy
            && pane.focused_id() == Some(crate::core::SettingsFieldId::TrainingDiscounts)
        {
            lines.push(Line::from(burin_tui_util::localization::translate(
                "Training discounts may allow provider training; destination limits still apply.",
            )));
            for line in pane.data_controls_lines() {
                lines.push(Line::from(line));
            }
        }
    }

    let visible = chunks[0].height;
    let scroll = selected_rows
        .0
        .saturating_add(selected_rows.1)
        .saturating_sub(visible)
        .min(wrapped_height(&lines, chunks[0].width).saturating_sub(visible));
    frame.render_widget(
        Paragraph::new(lines)
            .wrap(Wrap { trim: true })
            .scroll((scroll, 0)),
        chunks[0],
    );

    let hint = if editing {
        burin_tui_util::localization::translate("type to edit, Backspace, Enter save, Esc cancel")
    } else {
        burin_tui_util::localization::translate("\u{2191}\u{2193} move, Space/Enter toggle, \u{2190}\u{2192} change, Enter open, Esc close")
    };
    frame.render_widget(
        Paragraph::new(Line::from(Span::styled(
            hint,
            dim_style_with(config.palette.subtle),
        ))),
        chunks[1],
    );
}

pub(super) fn truncate_label(label: &str, width: usize) -> String {
    if width == 0 {
        return String::new();
    }
    if label.chars().count() <= width {
        label.to_string()
    } else {
        let mut truncated = label
            .chars()
            .take(width.saturating_sub(1))
            .collect::<String>();
        truncated.push('\u{2026}');
        truncated
    }
}

pub(super) fn draw_info_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    title: &str,
    lines: &[&str],
    config: &RenderConfig,
) {
    let body = lines
        .iter()
        .map(|line| Line::from(Span::styled(*line, dim_style_with(config.palette.subtle))))
        .collect::<Vec<_>>();
    frame.render_widget(
        Paragraph::new(body)
            .block(panel(title))
            .wrap(Wrap { trim: true }),
        area,
    );
}

fn timeline_item_summary(kind: &TimelineKind) -> String {
    match kind {
        TimelineKind::Message(message) => {
            format!(
                "{}: {}",
                role_label(message.role),
                one_line_preview(&message.text)
            )
        }
        TimelineKind::ToolCall(entry) => {
            let mut summary = burin_tui_util::localized_format!(
                "tool {}#{} [{:?}]",
                entry.name,
                entry.id,
                entry.status
            );
            if let Some(preview) = entry
                .input_preview
                .as_deref()
                .or(entry.output_preview.as_deref())
                .filter(|preview| !preview.trim().is_empty())
            {
                summary.push_str(": ");
                summary.push_str(&one_line_preview(preview));
            }
            if entry.output_spool.is_some() && entry.input_preview.is_some() {
                summary.push_str(", full output saved");
            }
            summary
        }
        TimelineKind::Notice(notice) => {
            burin_tui_util::localized_format!("notice: {}", one_line_preview(&notice.text))
        }
        TimelineKind::Advisory(advisory) => {
            burin_tui_util::localized_format!("advisory: {}", one_line_preview(&advisory.body))
        }
        TimelineKind::PurposeLabel(label) => {
            burin_tui_util::localized_format!("purpose: {}", one_line_preview(&label.text))
        }
    }
}
