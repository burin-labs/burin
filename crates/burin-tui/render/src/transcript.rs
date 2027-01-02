//! Scrollable conversation transcript view (`#1369`, part of epic `#1364`).
//!
//! Renders the live conversation - user prompts, assistant bubbles (through the
//! [`markdown`](crate::markdown) renderer), tool calls (through
//! [`tool_call`](crate::tool_call)), and local notices - into a single
//! scrollable [`Paragraph`].
//!
//! Render takes an immutable borrow of the [`TimelineStore`] plus a scroll
//! offset and draws into the given `area`. It records the wrapped viewport's
//! bottom in the render cache for later input, but performs no I/O or Harn work.
//!
//! ## Windowing (Wave-R virtualization intent)
//!
//! A long session can hold thousands of turns; rendering every line each frame
//! is wasteful. The TS TUI virtualizes the transcript to a bounded recent
//! window (`tui/src/components/transcript/` keeps the tail in view and pages
//! older turns behind anchors). This port keeps that intent in a simple form:
//! only the most recent [`DEFAULT_VISIBLE_TURNS`] user-message-bounded turns
//! are laid out into [`Line`]s. When there are no user boundaries, it falls
//! back to the most recent timeline items. When older turns are dropped, a dim
//! `... N earlier turns` header tells the user history exists above the window.
//! The window size is overridable via the `BURIN_TUI_VISIBLE_TURNS` env knob,
//! read by the app and passed in so this layer stays free of env reads.

use std::cell::{Cell, RefCell};
use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
use std::hash::{Hash, Hasher};

use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Padding, Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_state::{
    project, DraftState, Message, MessageRole, Notice, NoticeLevel, PurposeLabel, TimelineStore,
    ToolCallEntry, ToolGroupKey, TranscriptBlock,
};
use burin_tui_widgets::{dim_style_with, panel};

use crate::activity::{activity_label, TurnActivity};
use crate::glyphs::GlyphMode;
use crate::hyperlink::{paint_text_hyperlinks, peel_osc8, plain_text_links, TextHyperlink};
use crate::markdown::{markdown_to_document, MarkdownDocument};
use crate::termcaps::downsample_style;
use crate::tool_call::{
    coalesced_read_row, compact_block, named_group_row, verbose_block, ToolCallView,
};
use crate::tool_projection::tool_view;
use crate::wrap::{max_scroll_for_text, visible_lines};
use crate::RenderConfig;

/// Default count of trailing turns laid out into the transcript. Mirrors the
/// Wave-R recent-window budget; the live UI pages older turns behind anchors.
/// Overridable via `BURIN_TUI_VISIBLE_TURNS` (resolved by the app).
pub const DEFAULT_VISIBLE_TURNS: usize = 48;

/// Resolve the visible-turn window from the `BURIN_TUI_VISIBLE_TURNS` env knob,
/// falling back to [`DEFAULT_VISIBLE_TURNS`]. A value of `0` (or an unparseable
/// value) falls back to the default so the transcript is never silently empty.
/// The app calls this once at startup and threads the result into
/// [`render_transcript`], keeping the render layer free of env reads.
pub fn visible_turns_from_env() -> usize {
    match std::env::var("BURIN_TUI_VISIBLE_TURNS") {
        Ok(raw) => raw
            .trim()
            .parse::<usize>()
            .ok()
            .filter(|n| *n > 0)
            .unwrap_or(DEFAULT_VISIBLE_TURNS),
        Err(_) => DEFAULT_VISIBLE_TURNS,
    }
}

/// Per-message memo of the markdown-rendered assistant body, keyed by message
/// id. Parsing markdown (pulldown-cmark + [`Span`] allocation) is the dominant
/// cost in [`transcript_text`], and `render` fires on every key event and every
/// engine frame — including each cumulative `agent_message_chunk` during
/// streaming. Without a cache, every visible assistant bubble (up to
/// [`DEFAULT_VISIBLE_TURNS`]) is re-parsed on *every* frame, so a streaming turn
/// re-parses the whole window per chunk: `O(N²)` markdown parsing.
///
/// The cache makes that `O(N)`: a finalized bubble parses its markdown exactly
/// once (cache hit thereafter), and only the actively-streaming bubble re-parses
/// as it grows. Entries are keyed on message id and validated against a hash of
/// the body content, so a streaming bubble (or any edited/replaced message)
/// re-parses the moment its content changes — including a change that preserves
/// byte length (an equal-length in-place correction), which a length-only key
/// would miss and render stale.
///
/// Interior mutability ([`RefCell`]) keeps the render path a pure `&`-borrow:
/// the view layer owns the cache and lends it immutably for the draw, matching
/// the rest of the transcript renderer's borrow shape. Only assistant bodies are
/// cached — user/system bodies are plain styled lines, not markdown-parsed.
/// The same render-owned state records the last viewport's bottom so a paging
/// key can leave tail-following at the exact row the person saw.
#[derive(Debug, Default)]
pub struct TranscriptCache {
    entries: RefCell<HashMap<String, CacheEntry>>,
    /// Total markdown parses performed (cache misses), for instrumentation. A
    /// cache hit does not bump this; a finalized bubble bumps it exactly once.
    parses: Cell<usize>,
    /// Last drawn viewport's word-wrap-aware bottom offset. Input uses this
    /// to leave tail-following at the row the person actually saw.
    viewport_max_scroll: Cell<u16>,
}

/// A scroll position that follows new transcript rows until the person pages
/// away from the bottom. The renderer clamps it to its measured bottom.
pub const FOLLOW_TRANSCRIPT_TAIL: u16 = u16::MAX;

/// A cached render: the body content hash it was parsed at (the invalidation
/// key) plus the rendered [`MarkdownDocument`]. We key on a content hash rather
/// than the body length so ANY content change — append, wholesale replace, OR
/// an equal-length in-place correction — invalidates the stale parse. The hash
/// is one O(len) pass per render, the same order as the span clone the render
/// already performs on a hit, so it is a correctness win at no meaningful cost.
#[derive(Debug, Clone)]
struct CacheEntry {
    content_hash: u64,
    document: MarkdownDocument,
}

impl TranscriptCache {
    /// A fresh, empty cache.
    pub fn new() -> Self {
        Self::default()
    }

    /// Total markdown parses performed so far (cache misses). Useful telemetry;
    /// the tests assert exact parse counts against it to prove memoization.
    pub fn parse_count(&self) -> usize {
        self.parses.get()
    }

    /// Latest bottom offset measured by the active visual or linear layout.
    pub fn viewport_max_scroll(&self) -> u16 {
        self.viewport_max_scroll.get()
    }

    pub(crate) fn record_viewport_max_scroll(&self, max_scroll: u16) {
        self.viewport_max_scroll.set(max_scroll);
    }

    /// Drop every memoized entry. The app calls this when the transcript is
    /// reset (`/clear`) so the cache does not accumulate dead entries across
    /// many conversations. The parse counter is left intact (it is cumulative
    /// telemetry, not a per-conversation tally).
    pub fn clear(&self) {
        self.entries.borrow_mut().clear();
        self.viewport_max_scroll.set(0);
    }

    /// Return the markdown-rendered body for `message`, parsing it through
    /// [`markdown_to_document`] only on a cache miss or when the body content
    /// has changed since it was last parsed. The returned document is cloned
    /// out of the cache so callers keep their owned-`Line` shape; the clone is
    /// a shallow `Vec<Line>` / link-range copy, far cheaper than re-parsing.
    fn render_markdown(&self, message: &Message) -> MarkdownDocument {
        let hash = content_hash(&message.text);
        let mut entries = self.entries.borrow_mut();
        if let Some(entry) = entries.get(&message.id) {
            if entry.content_hash == hash {
                return entry.document.clone();
            }
        }
        let document = markdown_to_document(&message.text);
        self.parses.set(self.parses.get() + 1);
        entries.insert(
            message.id.clone(),
            CacheEntry {
                content_hash: hash,
                document: document.clone(),
            },
        );
        document
    }
}

/// Hash an assistant body for the [`TranscriptCache`] invalidation key. Any
/// content change (including one that preserves byte length) yields a different
/// hash and re-parses.
fn content_hash(text: &str) -> u64 {
    let mut hasher = DefaultHasher::new();
    text.hash(&mut hasher);
    hasher.finish()
}

/// Lane label + style for a message role's gutter, mirroring the TS transcript
/// bubble headers (`You` / `Burin` / dim system notes). The user lane uses the
/// palette `info` color; the assistant lane uses the mode `accent` (TS
/// `colorForMode`); system notes are dim.
fn role_header(role: MessageRole, config: &RenderConfig) -> Span<'static> {
    match role {
        MessageRole::User => Span::styled(
            burin_tui_util::localization::translate("You"),
            Style::default()
                .fg(config.palette.info)
                .add_modifier(Modifier::BOLD),
        ),
        MessageRole::Assistant => Span::styled(
            burin_tui_util::localization::translate("Burin"),
            Style::default()
                .fg(config.palette.accent)
                .add_modifier(Modifier::BOLD),
        ),
        MessageRole::System => Span::styled(
            burin_tui_util::localization::translate("system"),
            dim_style_with(config.palette.subtle),
        ),
    }
}

/// The turn separator: the operator's lane label set into a full-width rule.
///
/// A follow-up prompt is the single most important landmark in a transcript,
/// and until bc#8751 it was one bold blue word sitting above markdown the eye
/// reads as the same lane. This bar is the demarcation, and it replaces the
/// bare label rather than sitting above it, so a calmer transcript does not
/// cost a row per turn. The rule is dim — the point is to be findable while
/// scrolling, not to shout — and it fills `content_width` so it reads as a
/// scene break rather than as prose. A short terminal simply renders the
/// label and whatever rule fits.
fn user_turn_separator_line(config: &RenderConfig, content_width: usize) -> Line<'static> {
    let (lead, rule) = match config.glyphs.mode() {
        GlyphMode::Ascii => ("-- ", "-"),
        GlyphMode::Emoji => ("\u{2500}\u{2500} ", "\u{2500}"), // ──
    };
    let label = role_header(MessageRole::User, config);
    let rule_style = dim_style_with(config.palette.subtle);
    // The lead rule, the label, and the single space before the trailing rule.
    let used = crate::gutter::display_width(lead) + label.width() + 1;
    let mut spans = vec![Span::styled(lead.to_string(), rule_style), label];
    if let Some(remaining) = content_width.checked_sub(used).filter(|n| *n > 0) {
        spans.push(Span::styled(
            format!(" {}", rule.repeat(remaining)),
            rule_style,
        ));
    }
    Line::from(spans)
}

/// Build the assistant header line: the bold `Burin` lane label, plus a dim
/// `· worked for 36s` turn-duration suffix when the config opts in and the
/// message carries a finalized `turn_duration_ms`. Non-assistant lanes never
/// reach here (they render the bare [`role_header`] span).
/// What the completion check has made of an assistant reply so far, in the
/// words both the visual transcript and the screen-reader transcript say it.
/// `None` for an ordinary reply no check is holding (bc#8747).
///
/// Plain product words. "Checking this reply" and "kept working" say what
/// happened; "under review" and "superseded" name our own mechanism.
pub(crate) fn draft_state_label(state: DraftState) -> Option<&'static str> {
    match state {
        DraftState::Settled => None,
        DraftState::UnderReview => Some(burin_tui_util::localization::translate(
            "checking this reply",
        )),
        DraftState::Superseded => Some(burin_tui_util::localization::translate(
            "draft \u{2014} Burin kept working",
        )),
        DraftState::Unverified => Some(burin_tui_util::localization::translate(
            "not verified \u{2014} the check did not pass",
        )),
    }
}

fn assistant_header_line(message: &Message, config: &RenderConfig) -> Line<'static> {
    let header = role_header(MessageRole::Assistant, config);
    // Said on the header rather than left to the notice further down, because
    // the notice cannot outrank a paragraph that reads as a conclusion, and
    // the tool calls that follow are what a person is trying to make sense of
    // (bc#8747).
    if let Some(label) = draft_state_label(message.draft_state) {
        return Line::from(vec![
            header,
            Span::styled(format!(" {label}"), dim_style_with(config.palette.subtle)),
        ]);
    }
    match message.turn_duration_ms {
        Some(ms) if config.show_turn_duration() => Line::from(vec![
            header,
            Span::styled(
                burin_tui_util::localized_format!(" worked for {}", format_worked_for(ms)),
                dim_style_with(config.palette.subtle),
            ),
        ]),
        _ => Line::from(header),
    }
}

/// Humanize a turn's wall-clock for the `worked for …` suffix: `36s`,
/// `1m 30s` (seconds dropped when zero: `2m`), or `1h 2m` (`1h` when the
/// minute remainder is zero).
fn format_worked_for(duration_ms: u64) -> String {
    let seconds = duration_ms / 1_000;
    if seconds < 60 {
        format!("{seconds}s")
    } else if seconds < 3_600 {
        let minutes = seconds / 60;
        let rem = seconds % 60;
        if rem == 0 {
            format!("{minutes}m")
        } else {
            format!("{minutes}m {rem}s")
        }
    } else {
        let hours = seconds / 3_600;
        let minutes = (seconds % 3_600) / 60;
        if minutes == 0 {
            format!("{hours}h")
        } else {
            format!("{hours}h {minutes}m")
        }
    }
}

/// Lay out one message bubble into transcript lines: a role header, then the
/// body. Assistant bodies go through the markdown renderer; user/system bodies
/// render as plain styled lines (mirroring the TS bubbles, which only markdown-
/// render the assistant lane). A streaming assistant bubble gets a trailing
/// dim cursor mark so the user sees the turn is live.
///
/// Hyperlink ranges from markdown are remapped onto the transcript's line
/// indices and appended to `links` so [`render_transcript`] can paint OSC-8
/// into cell symbols after layout.
fn push_message_lines(
    lines: &mut Vec<Line<'static>>,
    links: &mut Vec<TextHyperlink>,
    message: &Message,
    cache: &TranscriptCache,
    config: &RenderConfig,
    content_width: usize,
    at_tail: bool,
) {
    match message.role {
        MessageRole::Assistant => {
            let mut body = cache.render_markdown(message);
            // Markdown is cached independently of the active terminal. Apply
            // capability projection to the cheap cloned spans so both palette
            // roles and syntect's direct RGB styles honor NO_COLOR/color depth
            // without invalidating or multiplying parse-cache entries.
            for span in body
                .text
                .lines
                .iter_mut()
                .flat_map(|line| line.spans.iter_mut())
            {
                span.style = downsample_style(span.style, config.color_profile);
            }
            // A finalized assistant message with no rendered body is a stranded
            // turn (e.g. a tool-only turn whose narration was empty). Drawing a
            // lone "Burin" header above nothing reads as a broken bubble, so skip
            // the header AND the trailing blank entirely. The streaming caret path
            // is untouched — a live, still-empty bubble still shows its header +
            // caret so the user sees the turn is in flight.
            if body.text.lines.is_empty() && !message.streaming {
                return;
            }
            lines.push(assistant_header_line(message, config));
            let body_line_base = lines.len();
            lines.extend(body.text.lines);
            links.extend(body.links.into_iter().map(|mut link| {
                link.line += body_line_base;
                link
            }));
            // The caret marks where text is arriving, so only the segment at
            // the bottom of the transcript has one. A segment a tool row or a
            // notice has since followed is not being written to.
            if message.streaming && at_tail {
                lines.push(Line::from(Span::styled(
                    "\u{2588}",
                    dim_style_with(config.palette.subtle),
                )));
                // █ caret
            }
        }
        MessageRole::User => {
            let text = crate::advisory::user_message_text(&message.text);
            if text.trim().is_empty() {
                return;
            }
            lines.push(user_turn_separator_line(config, content_width));
            // Operator prose stays verbatim, with one row per source line.
            for raw in text.split('\n') {
                lines.push(Line::from(Span::styled(
                    raw.to_string(),
                    Style::default().fg(config.palette.text),
                )));
            }
        }
        MessageRole::System => {
            lines.push(Line::from(role_header(message.role, config)));
            for raw in message.text.split('\n') {
                // Command helpers like `/portal` embed OSC-8 via `render_link`.
                // Peel it out of span content (ratatui 0.30 strips controls)
                // and record ranges for cell-symbol paint after layout.
                let (plain, peeled) = peel_osc8(raw);
                let line_idx = lines.len();
                for (start_col, end_col, url) in peeled {
                    links.push(TextHyperlink {
                        url,
                        line: line_idx,
                        start_col,
                        end_col,
                    });
                }
                lines.push(Line::from(Span::styled(
                    plain,
                    dim_style_with(config.palette.subtle),
                )));
            }
        }
    }
    // Blank separator after each bubble.
    lines.push(Line::default());
}

/// Lay out a local notice in the same chronological stream as messages/tools.
///
/// An [`NoticeLevel::Info`] notice is friendly + quiet: no shouty kind-label
/// line, just its message set apart from assistant prose by the palette's muted
/// color plus a subtle dim `·` leading glyph. An [`NoticeLevel::Error`] notice
/// (a stopped turn, an engine exit — burin#4814) must NOT read as one more dim
/// status line, so it is styled in the palette's `danger` color, bold on the
/// first line, behind a distinct `✗`/`x` marker. The message text itself is
/// shown verbatim in both cases (multi-line bodies keep their shape, indented to
/// sit under the glyph).
fn push_notice_lines(
    lines: &mut Vec<Line<'static>>,
    links: &mut Vec<TextHyperlink>,
    notice: &Notice,
    config: &RenderConfig,
) {
    let (marker, body_style, first_style) = match notice.level {
        NoticeLevel::Info => {
            // A quiet lead-in marker, not a word.
            let marker = "- ";
            let style = dim_style_with(config.palette.subtle);
            (marker, style, style)
        }
        NoticeLevel::Error => {
            // A hard failure: a cross marker in the palette's danger color, the
            // first line bold so it is unmistakably an error, not assistant prose.
            let marker = match config.glyphs.mode() {
                GlyphMode::Ascii => "x ",
                GlyphMode::Emoji => "\u{2717} ", // ✗
            };
            let body_style = Style::default().fg(config.palette.danger);
            let first_style = body_style.add_modifier(Modifier::BOLD);
            (marker, body_style, first_style)
        }
    };
    for (index, raw) in notice.text.split('\n').enumerate() {
        let (prefix, style) = if index == 0 {
            (marker, first_style)
        } else {
            ("  ", body_style)
        };
        links.extend(plain_text_links(raw, lines.len(), 2));
        lines.push(Line::from(vec![
            Span::styled(prefix, style),
            Span::styled(raw.to_string(), style),
        ]));
    }
    lines.push(Line::default());
}

fn push_tool_lines(
    lines: &mut Vec<Line<'static>>,
    entry: &ToolCallEntry,
    config: &RenderConfig,
    width: usize,
) {
    let view = tool_view(entry);
    if tool_needs_verbose_block(&view, config) {
        lines.extend(verbose_block(&view, config, width).lines);
    } else {
        lines.extend(compact_block(&view, config, width).lines);
    }
    lines.push(Line::default());
}

/// The render-side spelling of the state crate's detail rule. The rule itself
/// lives in [`burin_tui_state::tool_needs_detail`]; this only adapts it to the
/// [`ToolCallView`] the row builders already hold.
fn tool_needs_verbose_block(view: &ToolCallView, config: &RenderConfig) -> bool {
    view.expanded || view.peeked || config.verbose_tool_calls()
}

/// Draw a folded run of tool calls.
///
/// The exploration family keeps the shipped `Explored · …` row, which names
/// what was looked at. A run folded by tool name reports the name and the
/// count, because seven reads of seven different files have no shared subject
/// to name and a count is the honest summary.
fn push_tool_group_lines(
    lines: &mut Vec<Line<'static>>,
    key: ToolGroupKey<'_>,
    entries: &[&ToolCallEntry],
    config: &RenderConfig,
    width: usize,
) {
    let views: Vec<ToolCallView> = entries.iter().map(|entry| tool_view(entry)).collect();
    match key {
        ToolGroupKey::Exploration => lines.push(coalesced_read_row(&views, config, width)),
        _ => lines.push(named_group_row(&views, config)),
    }
    lines.push(Line::default());
}

/// Draw a purpose label as a section heading over the tool rows that follow.
/// The rule character before the text reads as a bracket for the group without
/// costing a second line, which matters when a turn declares several purposes.
fn push_purpose_label_lines(
    lines: &mut Vec<Line<'static>>,
    label: &PurposeLabel,
    config: &RenderConfig,
) {
    let marker = match config.glyphs.mode() {
        GlyphMode::Ascii => "| ",
        GlyphMode::Emoji => "\u{2503} ", // ┃
    };
    let heading_style = Style::default()
        .fg(config.palette.info)
        .add_modifier(Modifier::BOLD);
    let mut spans = vec![
        Span::styled(marker, Style::default().fg(config.palette.info)),
        Span::styled(label.text.clone(), heading_style),
    ];
    if label.inferred {
        // A heading the agent did not claim is marked, so a reader never
        // attributes a summarizer's guess to the agent's own intent.
        spans.push(Span::styled(
            burin_tui_util::localization::translate("  (summarized)"),
            dim_style_with(config.palette.subtle),
        ));
    }
    lines.push(Line::from(spans));
}

/// The summary line standing in for `count` consecutive notices sharing `code`.
///
/// Which notices reach this point at all is decided by
/// [`burin_tui_state::notice_class`], from the notice's structured code. This
/// function only words the fold, and deliberately says no more than the code
/// itself supports: some rows shared a code, and `/doctor` has the detail.
fn coalesced_notice_summary(code: &str, count: usize) -> String {
    burin_tui_util::localized_format!(
        "{count} × {code} notices; see /doctor",
        code = code,
        count = count
    )
}

fn recent_window_start(timeline: &TimelineStore, visible_turns: usize) -> (usize, usize) {
    let window = visible_turns.max(1);
    let turn_starts: Vec<usize> = timeline
        .iter()
        .enumerate()
        .filter_map(|(index, item)| item.starts_turn().then_some(index))
        .collect();

    if turn_starts.len() > window {
        let elided = turn_starts.len() - window;
        return (turn_starts[elided], elided);
    }

    if turn_starts.is_empty() && timeline.len() > window {
        let elided = timeline.len() - window;
        return (elided, elided);
    }

    (0, 0)
}

/// Build the full transcript [`Text`] from the recent-turn window, returning it
/// alongside the number of elided (older) turns and hyperlink ranges remapped
/// onto the transcript's line indices. Split out from [`render_transcript`] so
/// it is unit-testable without a `Frame`/backend.
///
/// `content_width` is the wrapped text width of the transcript panel's
/// interior — the width a full-width rule has to fill exactly so it does not
/// wrap onto a second row.
pub fn transcript_text(
    timeline: &TimelineStore,
    visible_turns: usize,
    cache: &TranscriptCache,
    config: &RenderConfig,
    content_width: usize,
) -> (Text<'static>, usize, Vec<TextHyperlink>) {
    let (start, elided) = recent_window_start(timeline, visible_turns);

    let mut lines: Vec<Line<'static>> = Vec::new();
    let mut links: Vec<TextHyperlink> = Vec::new();

    if elided > 0 {
        let earlier = if elided == 1 {
            burin_tui_util::localized_format!("… {elided} earlier turn", elided = elided)
        } else {
            burin_tui_util::localized_format!("… {elided} earlier turns", elided = elided)
        };
        lines.push(Line::from(Span::styled(
            earlier,
            dim_style_with(config.palette.subtle),
        )));
        lines.push(Line::default());
    }

    // Grouping and notice visibility are decided once, in the state crate, so
    // this renderer and the linear (screen-reader) renderer cannot disagree
    // about how many tool calls happened.
    let blocks = project(timeline.iter().skip(start), config.density);
    let last_block = blocks.len().saturating_sub(1);
    for (index, block) in blocks.into_iter().enumerate() {
        match block {
            TranscriptBlock::Message(message) => push_message_lines(
                &mut lines,
                &mut links,
                message,
                cache,
                config,
                content_width,
                index == last_block,
            ),
            TranscriptBlock::PurposeLabel(label) => {
                push_purpose_label_lines(&mut lines, label, config)
            }
            TranscriptBlock::Notice(notice) => {
                push_notice_lines(&mut lines, &mut links, notice, config)
            }
            TranscriptBlock::NoticeGroup { code, count } => push_notice_lines(
                &mut lines,
                &mut links,
                &Notice {
                    text: coalesced_notice_summary(code, count),
                    level: NoticeLevel::Info,
                    code: None,
                },
                config,
            ),
            TranscriptBlock::ToolCall(entry) => {
                push_tool_lines(&mut lines, entry, config, content_width)
            }
            TranscriptBlock::ToolGroup { key, entries } => {
                push_tool_group_lines(&mut lines, key, &entries, config, content_width)
            }
        }
    }

    (Text::from(lines), elided, links)
}

/// What stands below the last message of the conversation.
pub enum TranscriptTail<'a> {
    /// A turn is running.
    Activity(TurnActivity<'a>),
    /// Nothing is running and nothing has answered the last message.
    Unanswered,
}

/// The line under a message nothing has answered.
pub(crate) fn unanswered_label() -> &'static str {
    burin_tui_util::localization::translate("Not answered. /retry sends it again.")
}

/// Render the conversation into `area`: a bordered, padded panel,
/// with the recent-turn window laid out and scrolled by `scroll` lines from the
/// top of the rendered content.
///
/// `scroll` is a vertical line offset, or [`FOLLOW_TRANSCRIPT_TAIL`] to show
/// the latest rows. `0` shows the top of the window. The transcript wraps long lines to the
/// panel width. The render cache records the wrapped bottom offset for paging.
///
/// [`cache`]: TranscriptCache
// A render entry point that threads the timeline, parse cache, render context,
// and scroll/window scalars; a
// bag struct would only obscure the call site, so the arg count is intentional.
#[allow(clippy::too_many_arguments)]
pub fn render_transcript(
    frame: &mut Frame,
    area: Rect,
    timeline: &TimelineStore,
    scroll: u16,
    visible_turns: usize,
    cache: &TranscriptCache,
    config: &RenderConfig,
    tail: Option<TranscriptTail<'_>>,
    spinner_frame: usize,
) {
    // The panel's interior text width: the 2-cell border plus the 1-cell
    // padding on each side. The turn separator fills it exactly and the wrap
    // clamp measures against it, so the two cannot disagree.
    let content_width = area.width.saturating_sub(4).max(1);
    let (mut text, _, links) =
        transcript_text(timeline, visible_turns, cache, config, content_width.into());
    // The in-flight row is the chronological bottom of the conversation, so it
    // belongs in the transcript's own text: it then scrolls, wraps, and clamps
    // with everything else, and the "is the last row the activity row" question
    // has one answer (bc#6313).
    match tail {
        Some(TranscriptTail::Activity(activity)) => text.lines.push(Line::from(Span::styled(
            activity_label(&activity, config, spinner_frame),
            Style::default().fg(config.palette.warning),
        ))),
        Some(TranscriptTail::Unanswered) => text.lines.push(Line::from(Span::styled(
            unanswered_label(),
            dim_style_with(config.palette.subtle),
        ))),
        None => {}
    }
    let viewport_rows = area.height.saturating_sub(2).max(1);
    let max_scroll = max_scroll_for_text(&text, content_width, viewport_rows);
    cache.record_viewport_max_scroll(max_scroll);
    let scroll = scroll.min(max_scroll);
    let block = panel("").padding(Padding::horizontal(1));
    let inner = block.inner(area);
    frame.render_widget(
        Paragraph::new(text.clone())
            .block(block)
            .wrap(Wrap { trim: false })
            .scroll((scroll, 0)),
        area,
    );
    // Paint OSC-8 into cell symbols after Paragraph layout. Span content must
    // stay free of control characters on ratatui 0.30+.
    let shown = visible_lines(&text, content_width, scroll, viewport_rows);
    paint_text_hyperlinks(frame.buffer_mut(), inner, &text, &links, shown);
}

#[cfg(test)]
#[path = "transcript/tests.rs"]
mod tests;
