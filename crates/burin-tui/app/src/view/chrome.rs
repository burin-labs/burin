//! The persistent chrome around the transcript: the top header (product name +
//! mode/status + spend HUD), the bottom status bar, and the inline composer
//! autocomplete menu. Sizing helpers for the composer/menu rows live here too,
//! since the parent layout asks for them before it can split the frame.

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_render::status_line::priority;
use burin_tui_render::{Composer, RenderConfig, Segment, SegmentKind, StatusLine};
use burin_tui_state::{ActiveSkillSnapshot, AgentStatus, NoticeKind, Overlay, TimelineKind};
use burin_tui_util::skill_state::SkillStateSnapshot;
use burin_tui_util::text::truncate_to_width;
use burin_tui_widgets::dim_style_with;

use super::format::mode_label;
use super::ViewModel;
use crate::core::{ComposerMenu, ComposerMenuKind, PendingSteeringStatus};
use burin_tui_util::format::compact_count;

pub(super) fn draw_composer_menu(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    menu: &ComposerMenu,
    config: &RenderConfig,
) {
    let title = match menu.kind {
        ComposerMenuKind::SlashCommand => picker_title("Commands", &menu.picker),
        ComposerMenuKind::FileMention => picker_title("Files", &menu.picker),
    };
    menu.picker
        .render(frame, area, &title, config.palette.subtle);
}

fn picker_title(label: &str, picker: &burin_tui_widgets::ListPicker) -> String {
    let total = picker.total_len();
    if picker.query().is_empty() || picker.filtered_len() == total {
        format!("{label} ({total})")
    } else {
        format!("{label} ({}/{total})", picker.filtered_len())
    }
}

pub(super) fn composer_menu_height(menu: Option<&ComposerMenu>) -> u16 {
    if menu.is_some() {
        10
    } else {
        0
    }
}

pub(super) fn follow_up_height(suggestions: &[crate::core::FollowUpSuggestion]) -> u16 {
    if suggestions.is_empty() {
        0
    } else {
        1
    }
}

pub(super) fn pending_steering_height(messages: &[crate::core::PendingSteeringMessage]) -> u16 {
    if messages.is_empty() {
        0
    } else {
        // Header + up to two newest steering rows. Older rows are summarized.
        1 + u16::try_from(messages.len().min(2)).unwrap_or(2)
    }
}

/// Composer box height: its wrapped content rows plus the 2 border rows,
/// clamped so a long line or runaway paste doesn't eat the whole screen. `width`
/// is the composer area's full width; the box spans the frame, so this matches
/// the width the composer renders into. Content beyond the clamp scrolls
/// internally with the caret.
pub(super) fn composer_height(composer: &Composer, width: u16) -> u16 {
    let content = composer.wrapped_row_count(width).clamp(1, 8);
    // +2 for the panel border, + the attachment strip row when images are
    // attached (so the `[ N image(s) attached ]` line never clips the text).
    u16::try_from(content + 2 + composer.image_strip_rows()).unwrap_or(3)
}

/// Top banner: product name + mode/status on the left, the live spend HUD on
/// the right. The HUD (burin#1480) is a small *persistent* element so spend vs
/// cap is glanceable at the point of supervision — it stays visible even while
/// a transient notice occupies the status bar. Figures come from harn's
/// emitted usage totals (the client never recomputes cost).
pub(super) fn draw_header(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let mode = mode_label(model.runtime.mode());
    let running = model.runtime.running_header(model.now);
    // One liveness state drives the whole header: the `Working` spinner's color
    // and the static quiet-age hint on the right both read it, so a stalled run
    // shows one escalated spinner plus a fact, never two animations (dogfood
    // 2026-09-01 item 5).
    let liveness = burin_tui_render::turn_liveness(running.as_ref());
    // bc#8750. The status chip used to be the full activity label — spinner,
    // elapsed timer, and phase — which is the same sentence the transcript's
    // in-flight row already shows one panel below it. bc#6313 made the two
    // read from one `TurnActivity` so they could not disagree; they still
    // agreed, and the founder's reading after an hour of use is that agreeing
    // twice on one screen is noise:
    //
    //   "We also shouldnt show the 'waiting for model' yellow stuff in both
    //    the top bar and at the bottom, no duplicative UIs ideally"
    //
    // So the duplicate goes and the chronological row stays. The transcript
    // row is where the eye already is while typing, it scrolls with the
    // conversation, and the screen-reader layout has no header at all, so
    // keeping the detail there keeps one code path for both layouts. The
    // header keeps a plain state word: it is the persistent HUD, and a person
    // scrolled up a long transcript still needs to know a turn is running.
    let status = status_word(model.runtime.status());

    // Build the header as a data-driven segment list, then let `StatusLine` join
    // every adjacent segment with ONE consistent separator (see
    // `burin_tui_render::status_line`). Left group: identity + context + live
    // status. Right group: session telemetry, right-aligned like SOTA status
    // bars. Adding/removing a chip is a one-line list change; the spacing can no
    // longer drift out of sync.
    // Fit priorities come from `burin_tui_render::status_line::priority`, the
    // one ladder both the width fit and the reader's chosen detail level read.
    // Restating them here is how the hint bar below ended up with none.

    // Colour is for status alone (the state word, the spend gauge, a stall);
    // configuration chips are plain or dim metadata.
    let info_style = dim_style_with(config.palette.subtle);
    let text_style = Style::default().fg(config.palette.text);
    let accent_style = dim_style_with(config.palette.subtle);

    let mut line = StatusLine::new();
    line.push_left(
        Segment::styled(
            SegmentKind::Badge,
            " burin ",
            Style::default()
                .fg(config.palette.on_emphasis)
                .bg(config.palette.accent)
                .add_modifier(Modifier::BOLD),
        )
        .with_priority(priority::BADGE),
    );
    // Labelled fields carry a compact variant that drops the `label: ` prefix so
    // they shrink before they drop.
    if model.runtime.mode() != burin_tui_state::AgentMode::Agent {
        line.push_left(
            Segment::styled(
                SegmentKind::Field,
                burin_tui_util::localized_format!("mode: {mode}", mode = mode),
                info_style,
            )
            .with_priority(priority::MODE)
            .with_variant_text(mode.to_string(), info_style),
        );
    }
    // Model chip: the friendly name in the foreground text style, with the
    // selected speed/quality tier (reasoning-effort label) trailing it in a dim
    // span so it reads as subtle secondary context, not clutter.
    // The compact variant drops the tier and shortens the name so the model
    // stays glanceable on a narrow terminal.
    let mut model_spans = vec![Span::styled(
        burin_tui_util::localized_format!(
            "model: {}",
            truncate_to_width(&model.model_label.name, 36)
        ),
        text_style,
    )];
    if let Some(tier) = &model.model_label.tier {
        model_spans.push(Span::styled(
            format!(", {tier}"),
            dim_style_with(config.palette.subtle),
        ));
    }
    line.push_left(
        Segment::new(SegmentKind::Field, model_spans)
            .with_priority(priority::MODEL)
            .with_variant_text(truncate_to_width(&model.model_label.name, 22), text_style),
    );
    if model.theme != "auto" {
        line.push_left(
            Segment::styled(
                SegmentKind::Field,
                burin_tui_util::localized_format!("theme: {}", model.theme),
                accent_style,
            )
            .with_priority(priority::THEME)
            .with_variant_text(model.theme.to_string(), accent_style),
        );
    }
    line.push_left(
        Segment::styled(
            SegmentKind::Field,
            status,
            status_style(model.runtime.status(), liveness, config),
        )
        .with_priority(priority::STATE),
    );
    if let Some((position, count)) = model.branch_position {
        line.push_left(
            Segment::styled(
                SegmentKind::Field,
                format!("‹ {position}/{count} › alt+←→"),
                text_style,
            )
            .with_priority(priority::BRANCH)
            .with_variant_text(format!("‹ {position}/{count} ›"), text_style),
        );
    }
    // The version is useful at a glance; source provenance is in /debug.
    let version = model.build_identity.split_whitespace().next().unwrap_or("");
    line.push_left(
        Segment::styled(
            SegmentKind::Telemetry,
            version,
            dim_style_with(config.palette.subtle),
        )
        .with_priority(priority::VERSION),
    );
    // Active-skill context chip (left group — it describes the session, like
    // mode/model). Empty when no skills are loaded, so it self-omits. Lowest
    // priority: the first thing dropped when the header is too narrow.
    line.push_left(
        Segment::new(
            SegmentKind::Field,
            skill_state_spans(model.skill_states, model.active_skills, config),
        )
        .with_priority(priority::SKILLS),
    );

    // The right group answers three questions at a glance: what this has
    // cost, how full the context is, and how long the turn has run. Token and
    // cache counts are an audit detail and live in the session overview
    // (`/stats`, Ctrl+I), not here.
    let spend_limits = model.runtime.spend_limits();
    line.push_right(
        Segment::new(
            SegmentKind::Telemetry,
            burin_tui_render::spend_hud_compact_spans(model.runtime.spent(), spend_limits, config),
        )
        .with_priority(priority::SPEND),
    );
    if let Some(headroom) = model.context_headroom {
        let used = compact_count(headroom.used_tokens);
        let (full, compact) = match headroom.limit_tokens.filter(|limit| *limit > 0) {
            Some(limit) => {
                let fraction = headroom.used_tokens as f64 / limit as f64;
                let percent = (fraction * 100.0).round() as u64;
                (
                    burin_tui_util::localized_format!(
                        "ctx {} {percent}%",
                        context_meter(fraction),
                        percent = percent
                    ),
                    burin_tui_util::localized_format!("ctx {percent}%", percent = percent),
                )
            }
            None => (
                burin_tui_util::localized_format!("ctx {used}", used = used),
                burin_tui_util::localized_format!("ctx {used}", used = used),
            ),
        };
        let near_limit = headroom.limit_tokens.is_some_and(|limit| {
            limit > 0 && headroom.used_tokens >= limit.saturating_sub(limit / 10)
        });
        let style = if near_limit {
            Style::default().fg(config.palette.warning)
        } else {
            dim_style_with(config.palette.subtle)
        };
        line.push_right(
            Segment::styled(SegmentKind::Telemetry, full, style)
                .with_priority(priority::CONTEXT)
                .with_variant_text(compact, style),
        );
    }
    // The turn clock. The in-flight transcript row names what is happening;
    // how long it has taken is said once, here, where it stays visible while
    // the reader scrolls back.
    if let Some(running) = running.as_ref() {
        line.push_right(
            Segment::styled(
                SegmentKind::Telemetry,
                burin_tui_render::format_elapsed(running.elapsed),
                dim_style_with(config.palette.subtle),
            )
            .with_priority(priority::CONTEXT),
        );
    }
    // The last measured generation speed; live while a call streams.
    if let Some(label) = model
        .runtime
        .inference_speed()
        .and_then(super::inference_speed::speed_label)
    {
        let style = dim_style_with(config.palette.subtle);
        line.push_right(
            Segment::styled(SegmentKind::Telemetry, label.full, style)
                .with_priority(priority::INFERENCE_SPEED)
                .with_variant_text(label.compact, style),
        );
    }
    frame.render_widget(Paragraph::new(line.render(area.width, config)), area);
}

fn active_skill_spans(
    active_skills: &[ActiveSkillSnapshot],
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    if active_skills.is_empty() {
        return Vec::new();
    }
    let visible = active_skills
        .iter()
        .take(2)
        .map(|skill| truncate_to_width(&skill.name, 18))
        .collect::<Vec<_>>()
        .join(", ");
    let hidden = active_skills.len().saturating_sub(2);
    let suffix = if hidden > 0 {
        format!(" +{hidden}")
    } else {
        String::new()
    };
    let label = truncate_to_width(
        &burin_tui_util::localized_format!(
            "skills: {visible}{suffix}",
            suffix = suffix,
            visible = visible
        ),
        34,
    );
    // No leading padding — the header's `StatusLine` owns separation.
    vec![Span::styled(
        label,
        Style::default().fg(config.palette.accent),
    )]
}

fn skill_state_spans(
    skill_states: &[SkillStateSnapshot],
    active_skills: &[ActiveSkillSnapshot],
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    if skill_states.is_empty() {
        return active_skill_spans(active_skills, config);
    }
    // "Active" = skills currently in play for the model this turn: loaded into
    // context, or advertised (shown) but not yet loaded. Omitted (dropped for
    // budget) and merely-eligible skills don't count. The old header dumped a
    // cryptic `L{loaded}/S{shown}/O{omitted}: name…:omitted, …` breakdown; that
    // detail now lives behind `/skills status|active|explain`, and the always-on
    // header stays a single quiet count.
    let active = skill_states
        .iter()
        .filter(|skill| skill.loaded || skill.shown)
        .count();
    if active == 0 {
        return Vec::new();
    }
    let label = if active == 1 {
        burin_tui_util::localization::translate("1 skill active").to_string()
    } else {
        burin_tui_util::localized_format!("{active} skills active", active = active)
    };
    // No leading padding — the header's `StatusLine` owns separation.
    vec![Span::styled(label, dim_style_with(config.palette.subtle))]
}

pub(super) fn draw_follow_up_chips(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    if model.follow_up_suggestions.is_empty() {
        return;
    }
    let mut spans = vec![
        Span::styled(
            burin_tui_util::localization::translate(" Suggested "),
            Style::default()
                .fg(config.palette.on_emphasis)
                .bg(config.palette.accent)
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw(" "),
    ];
    for (index, suggestion) in model.follow_up_suggestions.iter().enumerate() {
        if index > 0 {
            spans.push(Span::raw("  "));
        }
        spans.push(Span::styled(
            format!("Alt+{} ", index + 1),
            Style::default()
                .fg(config.palette.on_emphasis)
                .bg(config.palette.info)
                .add_modifier(Modifier::BOLD),
        ));
        spans.push(Span::styled(
            format!("{} ", suggestion.label),
            Style::default()
                .fg(config.palette.text)
                .add_modifier(Modifier::BOLD),
        ));
    }
    spans.push(Span::raw("  "));
    spans.push(Span::styled(
        burin_tui_util::localization::translate("add to message  Esc hide"),
        dim_style_with(config.palette.subtle),
    ));
    frame.render_widget(Paragraph::new(Line::from(spans)), area);
}

pub(super) fn draw_pending_steering(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    if model.pending_steering.is_empty() {
        return;
    }
    let mut lines = Vec::new();
    let hidden = model.pending_steering.len().saturating_sub(2);
    let (tag, scope) = if model
        .pending_steering
        .iter()
        .all(crate::core::PendingSteeringMessage::waits_for_next_turn)
    {
        (
            burin_tui_util::localization::translate(" queued "),
            burin_tui_util::localization::translate("for the next turn"),
        )
    } else {
        (
            burin_tui_util::localization::translate(" steering "),
            burin_tui_util::localization::translate("for the active turn"),
        )
    };
    let mut header = vec![
        Span::styled(
            tag,
            Style::default()
                .fg(config.palette.on_emphasis)
                .bg(config.palette.info)
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw(" "),
        Span::styled(scope, dim_style_with(config.palette.subtle)),
    ];
    if hidden > 0 {
        header.push(Span::styled(
            burin_tui_util::localized_format!(", +{hidden} older", hidden = hidden),
            dim_style_with(config.palette.subtle),
        ));
    }
    lines.push(Line::from(header));

    // The widget reports delivery state and nothing else. The steer's own words
    // are already in the transcript as the user message that carried them, and
    // the transcript is their one rendering owner; echoing them here as well
    // made a single steer look like two (dogfood finding 9).
    for message in model.pending_steering.iter().rev().take(2).rev() {
        let (status_style, detail) = match &message.status {
            PendingSteeringStatus::Queued if message.waits_for_next_turn() => (
                Style::default().fg(config.palette.warning),
                burin_tui_util::localization::translate("waiting for the next turn").to_string(),
            ),
            PendingSteeringStatus::Queued => (
                Style::default().fg(config.palette.warning),
                "waiting to reach the running turn".to_string(),
            ),
            PendingSteeringStatus::Accepted => (
                Style::default().fg(config.palette.success),
                "the turn took it up".to_string(),
            ),
            PendingSteeringStatus::Failed(error) => (
                Style::default().fg(config.palette.warning),
                burin_tui_util::localized_format!("could not be delivered: {error}", error = error),
            ),
        };
        let detail_width = usize::from(area.width.saturating_sub(16)).max(8);
        lines.push(Line::from(vec![
            Span::styled(format!(" {} ", message.status.label()), status_style),
            Span::styled(
                truncate_to_width(&detail.replace('\n', " "), detail_width),
                dim_style_with(config.palette.subtle),
            ),
        ]));
    }
    // The layout reserves exactly one row for the header and one for each
    // visible steer. Wrapping any row makes the next row land over the wrong
    // status (or disappear entirely in a narrow tmux pane). Clip within each
    // reserved row instead, keeping the delivery label in its assigned row.
    frame.render_widget(Paragraph::new(lines), area);
}

/// The most rows a multi-line status notice may claim before it wraps/clips.
/// Browsable content belongs in an overlay (`/settings`, `/review`, …); the
/// status bar only ever shows short confirmations or a compact hint, so a small
/// ceiling is plenty and never eats the transcript.
const MAX_STATUS_NOTICE_ROWS: u16 = 6;

// A transient confirmation is already readable at the bottom of the transcript
// when its own item is visible. Keep the footer for offscreen/filtered items,
// status-only messages, overlays, and sticky warnings.
fn visible_status_notice<'a>(
    model: &ViewModel<'a>,
    config: &RenderConfig,
) -> Option<super::NoticeModel<'a>> {
    let notice = model.notice?;
    let transcript_visible = model.timeline.items().last().is_some_and(|item| {
        matches!(&item.kind, TimelineKind::Notice(transcript)
            if notice.transcript_seq == Some(item.seq)
                && notice.text == transcript.text
                && burin_tui_state::notice_class::notice_visible_at(transcript, config.density))
    });
    if notice.kind == NoticeKind::Transient
        && model.scroll == burin_tui_render::FOLLOW_TRANSCRIPT_TAIL
        && model.overlay == Overlay::None
        && model.approval.is_none()
        && transcript_visible
    {
        return None;
    }
    Some(notice)
}

/// Rows the status bar needs this frame. A plain hint is one row; a transient
/// notice grows to fit its own lines (up to [`MAX_STATUS_NOTICE_ROWS`]) so an
/// embedded-newline notice is no longer squished into a single clipped line.
pub(super) fn status_bar_height(model: &ViewModel, config: &RenderConfig) -> u16 {
    match visible_status_notice(model, config) {
        Some(notice) => (notice.text.lines().count() as u16).clamp(1, MAX_STATUS_NOTICE_ROWS),
        None => 1,
    }
}

/// Bottom status bar: usage rollup + key hints, or a transient notice. Notices
/// may span multiple lines (they carry their own `\n`s) and are rendered as a
/// multi-line, wrapping `Text` so nothing collapses into a single clipped row.
pub(super) fn draw_status_bar(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    if let Some(notice) = visible_status_notice(model, config) {
        // Sticky errors/warnings stay loud (warning color); transient
        // confirmations render dim — they're about to fade, so they shouldn't
        // shout while they linger.
        let style = match notice.kind {
            NoticeKind::Sticky => Style::default().fg(config.palette.warning),
            NoticeKind::Transient => dim_style_with(config.palette.subtle),
        };
        let lines: Vec<Line> = notice
            .text
            .lines()
            .map(|line| Line::from(Span::styled(line.to_string(), style)))
            .collect();
        frame.render_widget(Paragraph::new(lines).wrap(Wrap { trim: false }), area);
        return;
    }
    // Key hints are a segment list too — route them through the same
    // `StatusLine` so they share the header's ONE separator convention
    // (`enter: send · ctrl+c: quit · esc: cancel`) instead of ad-hoc padding.
    let mut hints = StatusLine::new();
    hints.push_left(
        Segment::styled(
            SegmentKind::Field,
            format!(
                " {}",
                burin_tui_util::localization::translate("enter: send")
            ),
            dim_style_with(config.palette.subtle),
        )
        .with_priority(priority::HINT_SEND),
    );
    hints.push_left(
        Segment::styled(
            SegmentKind::Field,
            burin_tui_util::localization::translate("ctrl+c: quit"),
            dim_style_with(config.palette.subtle),
        )
        .with_priority(priority::HINT_QUIT),
    );
    hints.push_left(
        Segment::styled(
            SegmentKind::Field,
            burin_tui_util::localization::translate("esc: cancel"),
            dim_style_with(config.palette.subtle),
        )
        .with_priority(priority::HINT_CANCEL),
    );
    // Nothing here is generated from the keymap, so a binding nobody advertises
    // is a binding nobody finds. Density is the first hint to go, on a narrow
    // terminal and in a simplified status line alike: a reader who asked for
    // less chrome is not the reader shopping for another display knob.
    hints.push_left(
        Segment::styled(
            SegmentKind::Field,
            burin_tui_util::localization::translate("ctrl+t: density"),
            dim_style_with(config.palette.subtle),
        )
        .with_priority(priority::HINT_DENSITY),
    );
    frame.render_widget(Paragraph::new(hints.render(area.width, config)), area);
}

/// The header's state chip: one plain word for what the session is doing, and
/// nothing the transcript's in-flight row already says (bc#8750).
///
/// Deliberately takes no spinner frame and no running header. The elapsed
/// timer and the phase live on the transcript row; a second animated copy of
/// them in the header is the duplication the founder asked to remove, and a
/// signature that cannot accept them is what keeps it from growing back.
fn status_word(status: AgentStatus) -> &'static str {
    match status {
        AgentStatus::Idle => burin_tui_util::localization::translate("idle"),
        AgentStatus::Running => burin_tui_util::localization::translate("working"),
        AgentStatus::AwaitingApproval => burin_tui_util::localization::translate("awaiting input"),
    }
}

fn status_style(
    status: AgentStatus,
    liveness: burin_tui_render::TurnLiveness,
    config: &RenderConfig,
) -> Style {
    match status {
        AgentStatus::Idle => Style::default().fg(config.palette.success),
        AgentStatus::Running => liveness.spinner_style(config),
        AgentStatus::AwaitingApproval => Style::default().fg(config.palette.accent),
    }
}

/// Cells in the header's context meter.
const CONTEXT_METER_CELLS: usize = 8;

/// A fixed-width bar for how full the context is: filled cells, then empty.
fn context_meter(fraction: f64) -> String {
    let filled = ((fraction.clamp(0.0, 1.0) * CONTEXT_METER_CELLS as f64).round() as usize)
        .min(CONTEXT_METER_CELLS);
    let mut meter = "\u{25b0}".repeat(filled);
    meter.push_str(&"\u{25b1}".repeat(CONTEXT_METER_CELLS - filled));
    meter
}

#[cfg(test)]
mod tests {
    use super::composer_height;
    use burin_tui_render::Composer;

    fn typed(text: &str) -> Composer {
        let mut c = Composer::new();
        for ch in text.chars() {
            c.insert_char(ch);
        }
        c
    }

    #[test]
    fn composer_height_is_minimum_when_short() {
        // One content row + 2 border rows.
        assert_eq!(composer_height(&Composer::new(), 20), 3);
        assert_eq!(composer_height(&typed("hi"), 20), 3);
    }

    #[test]
    fn composer_height_grows_with_wrapped_long_line() {
        // Width 20 -> interior text width 15, as drawn. 16 chars wraps to 2 rows
        // -> +2 border = 4, so the first row never scrolls out of a 3-row box.
        assert_eq!(composer_height(&typed(&"x".repeat(16)), 20), 4);
    }

    #[test]
    fn composer_height_caps_at_eight_content_rows() {
        // A runaway line clamps at 8 content rows + 2 border.
        assert_eq!(composer_height(&typed(&"x".repeat(1000)), 20), 10);
    }
}
