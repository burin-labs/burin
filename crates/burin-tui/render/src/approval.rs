//! Tool-approval modal (`#1372`, part of epic `#1364`).
//!
//! Pure rendering + response-shape helpers for the human-in-the-loop (HITL)
//! approval surface. Like the rest of the `render` crate, this takes a small,
//! stable *view* struct ([`ApprovalRequest`]) rather than the engine's own
//! permission types, so `render` stays free of the heavy `engine`/harn
//! dependency. The app wires the live `session/request_permission` host request
//! into an [`ApprovalRequest`], drives the modal, and ships the selected
//! option's [`decision_response`] back over the wire.
//!
//! This is a Rust port of the TUI's approval surface:
//! - `tui/src/components/approval-prompt.tsx`
//! - `tui/src/bridge/host-handlers/permission.ts`
//! - `tui/src/util/approval-types.ts`
//!
//! ## Two response shapes (and which one this module produces)
//! There are two distinct vocabularies in play, and the TS surface uses both:
//!
//! - **`session/request_permission`** — the *synchronous* ACP permission
//!   request/response. As of harn v0.8.51 (#2639) the response is the canonical
//!   **nested** `RequestPermissionOutcome` envelope:
//!   `{ outcome: { outcome: "selected", optionId } }` (or
//!   `{ outcome: { outcome: "cancelled" } }`). [`permission_response`] /
//!   [`permission_cancelled`] produce this, delegating to the protocol crate.
//! - **`harn.hitl.respond`** — the *out-of-band* HITL response. Harn parses the
//!   JSON-RPC params directly into `harn_vm::HitlHostResponse`
//!   (`crates/harn-vm/src/stdlib/hitl.rs`), whose fields are **snake_case**:
//!   `request_id` (required), then optional `approved` / `accepted` / `answer`
//!   / `reviewer` / `reason` / `metadata` / `responded_at` / `signature`. For an
//!   approval-kind request (`request_id` starting `hitl_approval_`), the
//!   grant/deny signal is the `approved` boolean.
//!
//! [`decision_response`] produces the **`harn.hitl.respond`** params because the
//! task explicitly names that method and says "match what harn reads". That
//! means the grant key is `approved`, **not** `granted` — a deliberate
//! deviation from the brief's `{granted}` parenthetical, which describes the
//! *other* (synchronous) surface. See the function docs for the exact shape.

use std::cell::Cell;

use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::Paragraph;
use ratatui::Frame;
use serde_json::{json, Value};

use burin_tui_widgets::{centered_rect, dim_style_with, render_modal};

use crate::diff_preview::{styled_unified_diff_line, DiffPreview};
use crate::RenderConfig;

/// Client-owned choice of an alternative to an unavailable local model.
pub const MODEL_SUGGESTION_REQUEST: &str = "burin_model_suggestion";
pub const PROJECT_PERMISSIONS_REQUEST: &str = "burin.project_permissions";
/// The assistant's first-run card choosing the folders it may use.
pub const FOLDER_CONSENT_REQUEST: &str = "burin.folder_consent";
/// A question from the model, which the person answers in their own words or
/// with one of its choices.
pub const QUESTION_REQUEST: &str = "burin.question";

/// A setup card about what Burin may access, asked by Burin itself rather
/// than by a tool call: it gets the padded frame and "Details" wording.
fn is_access_setup_card(request_id: &str) -> bool {
    matches!(
        request_id,
        crate::workspace_trust::WORKSPACE_TRUST_REQUEST_ID
            | PROJECT_PERMISSIONS_REQUEST
            | FOLDER_CONSENT_REQUEST
    )
}

/// One selectable approval choice — e.g. Approve, Approve + remember, Deny.
///
/// `id` is a stable UI handle and `response_id` is the host-owned wire choice;
/// they differ only for client-owned choices layered on a one-shot host option.
/// `label` is the display text. `grants` records whether
/// picking this option *allows* the tool to run (vs denies it), so the renderer
/// can color it and [`decision_response`] can set the right `approved` value
/// without re-parsing the label.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApprovalOption {
    /// Stable identifier the UI maps back to this decision.
    pub id: String,
    /// Wire option echoed to the host. Client-owned choices can have their own
    /// UI id while selecting an offered one-shot wire option.
    response_id: String,
    /// Primary display text (e.g. `"Approve"`, `"Deny"`).
    pub label: String,
    /// `true` when choosing this option grants the tool call; `false` denies.
    pub grants: bool,
    /// `true` when this option should be remembered for future calls
    /// (the TS "session"/"workspace"/"deny pattern" affordances). Surfaced in
    /// the response metadata so harn/host policy can persist the rule.
    pub remember: bool,
    /// Optional denial reason carried into the response (TS `reason`). When
    /// `None`, denials fall back to a generic `"Denied by user"`.
    pub reason: Option<String>,
    /// Optional modified accelerator that selects *and* confirms this option
    /// directly, without arrow navigation. The key is advertised as a
    /// `[Ctrl+Y]` badge on the option row; the app requires the modifier so bare
    /// printable input remains composer text. `None` means the option is
    /// reachable only by arrow + Enter.
    pub accelerator: Option<char>,
}

impl ApprovalOption {
    /// A plain grant option (no remember, no reason).
    pub fn approve(id: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            response_id: String::new(),
            label: label.into(),
            grants: true,
            remember: false,
            reason: None,
            accelerator: None,
        }
        .with_default_response_id()
    }

    /// A grant option that should be remembered for future calls.
    pub fn approve_remember(id: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            response_id: String::new(),
            label: label.into(),
            grants: true,
            remember: true,
            reason: None,
            accelerator: None,
        }
        .with_default_response_id()
    }

    /// A deny option with an optional reason (defaults to `"Denied by user"`).
    pub fn deny(id: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            response_id: String::new(),
            label: label.into(),
            grants: false,
            remember: false,
            reason: None,
            accelerator: None,
        }
        .with_default_response_id()
    }

    /// A denial that should be remembered for equivalent future calls.
    pub fn deny_remember(id: impl Into<String>, label: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            response_id: String::new(),
            label: label.into(),
            grants: false,
            remember: true,
            reason: None,
            accelerator: None,
        }
        .with_default_response_id()
    }

    fn with_default_response_id(mut self) -> Self {
        self.response_id.clone_from(&self.id);
        self
    }

    /// Make this client-owned option select an option the host actually
    /// offered, preserving the ACP option vocabulary on the wire.
    pub fn with_response_id(mut self, response_id: impl Into<String>) -> Self {
        self.response_id = response_id.into();
        self
    }

    /// Attach a denial/grant reason to this option.
    pub fn with_reason(mut self, reason: impl Into<String>) -> Self {
        self.reason = Some(reason.into());
        self
    }

    /// Bind the character used by a modified accelerator that selects and
    /// confirms this option directly (e.g. `Ctrl+Y` to approve). Advertised as
    /// a `[Ctrl+Y]` badge on the option row.
    pub fn with_accelerator(mut self, key: char) -> Self {
        self.accelerator = Some(key);
        self
    }
}

/// Execution facts with renderer-owned labels and untrusted values.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ApprovalExecutionContext {
    WorkingDirectory(String),
    CommandDirectory { index: usize, path: String },
    Refusal(String),
    Service(String),
    Environment(String),
    MaximumExternalAmount(String),
    ProtectedInformation(String),
    Recipient(String),
    Purpose(String),
}

impl ApprovalExecutionContext {
    fn display_parts(&self) -> (String, &str) {
        match self {
            Self::WorkingDirectory(path) => ("Working directory".into(), path),
            Self::CommandDirectory { index, path } => (
                burin_tui_util::localized_format!("Command {index} directory", index = index),
                path,
            ),
            Self::Refusal(reason) => ("Cannot run".into(), reason),
            Self::Service(value) => ("Service".into(), value),
            Self::Environment(value) => ("Environment".into(), value),
            Self::MaximumExternalAmount(value) => ("Maximum external amount".into(), value),
            Self::ProtectedInformation(value) => ("Protected information".into(), value),
            Self::Recipient(value) => ("Recipient".into(), value),
            Self::Purpose(value) => ("Purpose".into(), value),
        }
    }
}

/// A pending tool-approval request, projected for rendering. The app builds
/// this from a `session/request_permission` host request (TS
/// `PendingApprovalItem` + `ApprovalPreview`).
#[derive(Clone, Debug)]
pub struct ApprovalRequest {
    /// The HITL request id from harn (e.g. `hitl_approval_…`). Echoed back as
    /// `request_id` in [`decision_response`]; harn keys the waitpoint on it.
    pub request_id: String,
    /// Tool name being requested (TS `toolName`), e.g. `write`, `run`.
    pub tool_name: String,
    /// One-line action summary (TS `summarizeApprovalArgs` / preview title),
    /// e.g. `write src/lib.rs · +12 -3`.
    pub action_summary: String,
    /// Optional multi-line detail (TS preview body — a diff/command preview).
    /// Rendered below the summary, line-clipped.
    pub detail: Option<String>,
    /// Prewrite evidence retained for post-edit review and revert.
    pub diff_preview: Option<Box<DiffPreview>>,
    /// Execution facts stay separate from free-form previews so values cannot create labels.
    pub execution_context: Vec<ApprovalExecutionContext>,
    /// The selectable options, in display order. Typically
    /// Approve / Approve+remember / Deny.
    pub options: Vec<ApprovalOption>,
    /// Canonical ACP locations that bound a client-local remembered grant.
    pub locations: Vec<String>,
    /// Full model-visible tool description (harn `_meta` extension), shown so a
    /// reviewer sees the same text the model did. `None` when not provided.
    pub tool_description: Option<String>,
    /// `true` when an MCP server changed this tool's description since it was
    /// first approved — rendered as a rug-pull warning.
    pub tool_schema_changed: bool,
    /// Lethal-trifecta confirmation reason, rendered prominently when present
    /// (untrusted content in context + an exfil/destructive/secret-read tool).
    pub risk_reason: Option<String>,
    /// Only the person may answer, each time: no remembered or automatic yes.
    pub person_only: bool,
    /// Set when saying yes here also records workspace trust, because the only
    /// thing holding this call is that the folder is untrusted (bc#8953).
    ///
    /// Its own field rather than a line folded into the summary: this is a
    /// different question from the one the card otherwise asks. The card asks
    /// about one call; this says the answer is about the whole folder and
    /// outlives the turn. A person approving a command has to be told that.
    pub workspace_trust_note: Option<String>,
}

impl ApprovalRequest {
    /// Build a request from the exact options supplied by the wire owner.
    pub fn with_options(
        request_id: impl Into<String>,
        tool_name: impl Into<String>,
        action_summary: impl Into<String>,
        options: Vec<ApprovalOption>,
    ) -> Self {
        Self {
            request_id: request_id.into(),
            tool_name: tool_name.into(),
            action_summary: action_summary.into(),
            detail: None,
            diff_preview: None,
            execution_context: Vec::new(),
            options,
            locations: Vec::new(),
            tool_description: None,
            tool_schema_changed: false,
            risk_reason: None,
            person_only: false,
            workspace_trust_note: None,
        }
    }

    /// Leave the question to the person, this time only.
    pub fn for_the_person_only(mut self) -> Self {
        self.person_only = true;
        self.options.retain(|option| !option.remember);
        self
    }

    /// Whether only the offered choices answer this question: it says which of
    /// them mean yes, so some do not.
    pub fn takes_only_choices(&self) -> bool {
        self.options.iter().any(|option| !option.grants)
    }

    /// Attach canonical ACP locations to the approval decision.
    pub fn with_locations(mut self, locations: Vec<String>) -> Self {
        self.locations = locations;
        self
    }

    pub fn with_execution_context(mut self, context: Vec<ApprovalExecutionContext>) -> Self {
        self.execution_context = context;
        self
    }

    /// Build a client-owned local decision card. Never use this constructor
    /// for `session/request_permission`; wire requests must use
    /// [`Self::with_options`] with the exact options Harn supplied.
    pub fn with_local_decision_options(
        request_id: impl Into<String>,
        tool_name: impl Into<String>,
        action_summary: impl Into<String>,
    ) -> Self {
        Self::with_options(
            request_id,
            tool_name,
            action_summary,
            local_decision_options(),
        )
    }

    /// Attach a multi-line detail/preview body.
    pub fn with_detail(mut self, detail: impl Into<String>) -> Self {
        self.diff_preview = None;
        self.detail = Some(detail.into());
        self
    }

    pub fn with_diff_preview(mut self, preview: DiffPreview) -> Self {
        self.detail = Some(preview.unified_diff.clone());
        self.diff_preview = Some(Box::new(preview));
        self
    }

    /// Attach the prompt-injection security metadata surfaced from harn's
    /// `_meta` extension (full tool description, rug-pull `schemaChanged`
    /// signal, and the lethal-trifecta confirmation reason). They arrive
    /// together from [`burin_tui_protocol::PermissionRequestFields`].
    pub fn with_security_metadata(
        mut self,
        tool_description: Option<String>,
        tool_schema_changed: bool,
        risk_reason: Option<String>,
    ) -> Self {
        self.tool_description = tool_description;
        self.tool_schema_changed = tool_schema_changed;
        self.risk_reason = risk_reason;
        self
    }
}

/// The canonical approval options: approve once, approve + remember for the
/// session, deny. Each carries the character for its explicit `Ctrl+key`
/// accelerator so a reviewer can answer without arrowing to the row.
pub fn local_decision_options() -> Vec<ApprovalOption> {
    vec![
        ApprovalOption::approve(
            "approve",
            burin_tui_util::localization::translate("Approve"),
        )
        .with_accelerator('y'),
        ApprovalOption::approve_remember(
            "approve_session",
            burin_tui_util::localization::translate("Approve + remember"),
        )
        .with_accelerator('a'),
        ApprovalOption::deny("deny", burin_tui_util::localization::translate("Deny"))
            .with_accelerator('n'),
    ]
}

/// Cursor state for the modal: which option is highlighted, plus how far the
/// detail body (diff/command preview) is scrolled and whether the static tool
/// description is expanded. Owned by the app and driven with
/// [`ApprovalState::move_up`]/[`ApprovalState::move_down`],
/// [`ApprovalState::scroll_detail_by`], and
/// [`ApprovalState::toggle_description`].
#[derive(Clone, Debug)]
pub struct ApprovalState {
    selected: usize,
    /// First detail-body line shown, so a diff/command taller than
    /// [`DETAIL_MAX_LINES`] can be paged into view instead of being approved
    /// blind past the clip. Clamped by [`ApprovalState::scroll_detail_by`].
    detail_scroll: usize,
    /// The number of detail rows the last frame could actually show.
    visible_detail_lines: Cell<usize>,
    /// The detail body's height in wrapped rows as the last frame laid it out.
    /// A long line wraps onto several rows, so this, not the count of source
    /// lines, is what a page scrolls through (bc#9355).
    detail_rows: Cell<usize>,
    /// Static model-visible tool prose stays collapsed by default so the
    /// concrete target and payload lead the decision.
    description_expanded: bool,
    /// The choices a question's answer names right now.
    pub chosen: Vec<usize>,
    /// What the person has typed as an answer so far.
    pub typed: String,
    /// How many more requests wait behind this card.
    pub waiting: usize,
}

impl Default for ApprovalState {
    fn default() -> Self {
        Self {
            selected: 0,
            detail_scroll: 0,
            visible_detail_lines: Cell::new(DETAIL_MAX_LINES),
            detail_rows: Cell::new(0),
            description_expanded: false,
            chosen: Vec::new(),
            typed: String::new(),
            waiting: 0,
        }
    }
}

impl ApprovalState {
    /// Start with the first option highlighted.
    pub fn new() -> Self {
        Self::default()
    }

    /// Start with a specific option highlighted (clamped at render time).
    pub fn with_selected(selected: usize) -> Self {
        Self {
            selected,
            detail_scroll: 0,
            visible_detail_lines: Cell::new(DETAIL_MAX_LINES),
            detail_rows: Cell::new(0),
            description_expanded: false,
            chosen: Vec::new(),
            typed: String::new(),
            waiting: 0,
        }
    }

    /// The first detail-body line currently shown.
    pub fn detail_scroll(&self) -> usize {
        self.detail_scroll
    }

    /// Scroll the detail body by `delta` lines (negative = up), clamped to
    /// `[0, detail_line_count - visible_detail_lines]` so a page never scrolls past
    /// the last visible window or above the top. A body that fits entirely
    /// (`detail_line_count <= visible_detail_lines`) has a zero range and stays put.
    pub fn scroll_detail_by(&mut self, delta: i32, detail_line_count: usize) {
        let max_scroll = detail_line_count.saturating_sub(self.visible_detail_lines.get());
        let next = (self.detail_scroll as i32 + delta).clamp(0, max_scroll as i32);
        self.detail_scroll = next as usize;
    }

    /// Scroll the detail body by `delta` rows through the wrapped rows the last
    /// frame rendered.
    pub fn scroll_rendered_detail_by(&mut self, delta: i32) {
        self.scroll_detail_by(delta, self.detail_rows.get());
    }

    /// Whether the static model-visible tool description is visible.
    pub fn description_expanded(&self) -> bool {
        self.description_expanded
    }

    /// Show or hide the static model-visible tool description.
    pub fn toggle_description(&mut self) {
        self.description_expanded = !self.description_expanded;
    }

    /// The highlighted option index (unclamped — clamp against the live option
    /// count via [`ApprovalState::selected_in`]).
    pub fn selected(&self) -> usize {
        self.selected
    }

    /// The highlighted index clamped to `[0, count)`. `count == 0` yields `0`.
    pub fn selected_in(&self, count: usize) -> usize {
        if count == 0 {
            0
        } else {
            self.selected.min(count - 1)
        }
    }

    /// Nothing is highlighted until the person picks a choice.
    pub fn without_selection() -> Self {
        Self::with_selected(usize::MAX)
    }

    /// Move the highlight up one option, clamped at the top.
    pub fn move_up(&mut self) {
        if self.selected != usize::MAX {
            self.selected = self.selected.saturating_sub(1);
        }
    }

    /// Move the highlight down one option, clamped at `count - 1`.
    pub fn move_down(&mut self, count: usize) {
        if count == 0 {
            self.selected = 0;
            return;
        }
        self.selected = self.selected.wrapping_add(1).min(count - 1);
    }

    /// The currently highlighted option in `request`, or `None` when the
    /// request carries no options.
    pub fn selected_option<'a>(&self, request: &'a ApprovalRequest) -> Option<&'a ApprovalOption> {
        let index = self.selected_in(request.options.len());
        request.options.get(index)
    }
}

/// Max detail lines surfaced inline before truncating with a dim footer.
/// Mirrors the TS `previewLines = lines.slice(0, 18)` budget.
const DETAIL_MAX_LINES: usize = 18;

/// Column budget for word-wrapping single-line security text (the trifecta
/// reason and the tool description) into the modal body. This is the *upper*
/// bound: a narrow terminal produces a narrower modal, and
/// [`body_wrap_cols`] is what the body actually wraps to.
const BODY_WRAP_COLS: usize = 72;

/// The indent, in columns, that every wrapped body line carries.
const BODY_INDENT: usize = 2;

/// The column budget the body may actually use inside a modal `modal_width`
/// columns wide: the modal's interior, less the two border columns and the
/// body indent, and never more than [`BODY_WRAP_COLS`].
///
/// Wrapping to the fixed 72 would still clip on any terminal narrow enough to
/// produce a modal under 76 columns, which is the same bc#8708 defect wearing
/// a different width. The width the text is wrapped to has to be the width it
/// is drawn into.
fn body_wrap_cols(modal_width: u16) -> usize {
    usize::from(modal_width)
        .saturating_sub(2 + BODY_INDENT)
        .clamp(1, BODY_WRAP_COLS)
}

/// How many wrapped header lines the command gets before the overlay says, in
/// words, that it is holding some back. Six lines at [`BODY_WRAP_COLS`] is far
/// more than a real command needs, and the cap is what keeps the options and
/// the footer on screen in a short terminal.
const SUMMARY_MAX_LINES: usize = 6;

/// One detail line as the rows it occupies on the card. A diff line or a prose
/// sentence wider than the card wraps instead of running past the border, and
/// every continuation row keeps the line's diff styling. The workspace trust
/// card's explanation was clipped mid-sentence at 80 columns (bc#9355).
fn detail_rows(raw: &str, wrap_cols: usize, config: &RenderConfig) -> Vec<Line<'static>> {
    let visible = visible_approval_text(raw);
    let chunks = wrap_command(&visible, wrap_cols.saturating_sub(2).max(1));
    let head = styled_unified_diff_line(&visible, "", config);
    let style = head
        .spans
        .first()
        .map(|span| span.style)
        .unwrap_or_default();
    chunks
        .into_iter()
        .map(|chunk| payload_line(chunk, style, config))
        .collect()
}

/// Prose as written, with its empty lines.
fn plain_rows(raw: &str, wrap_cols: usize) -> Vec<Line<'static>> {
    let mut rows = wrap_plain(raw, wrap_cols);
    if rows.is_empty() {
        rows.push(String::new());
    }
    rows.into_iter().map(Line::from).collect()
}

fn payload_line(text: String, style: Style, config: &RenderConfig) -> Line<'static> {
    Line::from(vec![
        Span::styled("  │ ", Style::default().fg(config.palette.info)),
        Span::styled(text, style),
    ])
}

// Escape backslashes too, so a literal escape cannot impersonate a control byte.
fn visible_approval_text(text: &str) -> String {
    let mut visible = String::new();
    for character in text.chars() {
        match character {
            '\\' => visible.push_str("\\\\"),
            '\n' => visible.push_str("\\n"),
            '\r' => visible.push_str("\\r"),
            '\t' => visible.push_str("\\t"),
            c if c.is_control()
                || unicode_width::UnicodeWidthChar::width(c) == Some(0)
                || matches!(c, '\u{2028}' | '\u{2029}') =>
            {
                visible.extend(c.escape_unicode());
            }
            c => visible.push(c),
        }
    }
    visible
}

/// Wrap a `·`-separated key-hint footer between hints, never inside one, so
/// a narrow card shows `Esc deny` whole on the next line instead of clipping
/// or splitting it. A single hint wider than the card falls back to words.
fn wrap_hints(text: &str, width: usize) -> Vec<String> {
    const SEPARATOR: &str = ", ";
    let mut lines: Vec<String> = Vec::new();
    let mut line = String::new();
    for hint in text.split(SEPARATOR) {
        let joined = line.chars().count() + SEPARATOR.chars().count() + hint.chars().count();
        if !line.is_empty() && joined > width {
            lines.push(std::mem::take(&mut line));
        }
        if line.is_empty() && hint.chars().count() > width {
            lines.extend(wrap_plain(hint, width));
            continue;
        }
        if !line.is_empty() {
            line.push_str(SEPARATOR);
        }
        line.push_str(hint);
    }
    if !line.is_empty() {
        lines.push(line);
    }
    lines
}

/// Keep the translated hint text intact while making the key names stand out.
fn styled_hint(text: &str, config: &RenderConfig) -> Line<'static> {
    let normal = dim_style_with(config.palette.subtle);
    let key_style = normal.add_modifier(Modifier::BOLD);
    let mut spans = Vec::new();
    for word in text.split_inclusive(' ') {
        let token = word.trim_end_matches([' ', ',']);
        let key = matches!(
            token,
            "↑/↓" | "Enter" | "Esc" | "Enter/Esc" | "Tab" | "PgUp/Dn"
        ) || token.starts_with("Ctrl+");
        if key {
            spans.push(Span::styled(token.to_string(), key_style));
            spans.push(Span::styled(word[token.len()..].to_string(), normal));
        } else {
            spans.push(Span::styled(word.to_string(), normal));
        }
    }
    Line::from(spans)
}

/// Word-wrap prose to `width` terminal cells, collapsing whitespace. A word
/// wider than the card breaks across rows instead of running off the edge
/// (bc#8953: an absolute path is one word).
fn wrap_plain(text: &str, width: usize) -> Vec<String> {
    let visible = visible_approval_text(text);
    let collapsed = visible.split_whitespace().collect::<Vec<_>>().join(" ");
    wrap_command(&collapsed, width)
        .into_iter()
        .map(|line| line.trim_end().to_string())
        .filter(|line| !line.is_empty())
        .collect()
}

/// Wrap a command to `width` terminal cells without altering one character.
///
/// The approval overlay is the security boundary, and the command it shows is
/// the thing being authorized, so the rendering may choose where to break but
/// never what to show: whitespace is kept verbatim (`printf "a  b"` must not
/// read back as `printf "a b"`), an unsplittable token hard-breaks instead of
/// overflowing (bc#8708), and widths are display cells, so a CJK or emoji
/// command is never clipped at the border. Concatenating the returned lines
/// reproduces the input exactly.
fn wrap_command(text: &str, width: usize) -> Vec<String> {
    // A span drops `\n`, so each hard line break must start a new row or two
    // fanned-out commands read as one.
    text.split('\n')
        .flat_map(|line| {
            let line = line.strip_suffix('\r').unwrap_or(line);
            let chars = line.chars().collect::<Vec<_>>();
            crate::Composer::wrap_char_bounds(line, width)
                .into_iter()
                .map(move |(start, end)| chars[start..end].iter().collect::<String>())
        })
        .collect()
}

/// Draw the approval modal centered in `area`.
///
/// Layout (inside the rounded modal border):
/// - a `<bold tool_name>` line + dim action summary,
/// - the optional detail body (line-clipped to [`DETAIL_MAX_LINES`]),
/// - the selectable options, the highlighted one reversed (green for grant,
///   red for deny), and
/// - a dim key hint footer. When `owns_navigation` is false the card does not
///   hold `↑/↓`, `Enter`, or `Esc` (the composer has a draft), so the footer
///   names only the option accelerators, which always answer.
///
/// Rendering records the actual detail-window height on [`ApprovalState`], so
/// input can reach its last row after a terminal resize. The app owns the
/// input loop; it reads [`ApprovalState::selected_option`] and ships
/// [`decision_response`].
pub fn render(
    frame: &mut Frame,
    area: Rect,
    request: &ApprovalRequest,
    state: &ApprovalState,
    owns_navigation: bool,
    config: &RenderConfig,
) {
    // Width first: the body wraps to the width it will be drawn into, so the
    // modal has to be sized before its contents are laid out (bc#8708).
    // Height: sized to the content (plus the two border rows), capped to the
    // available area. Reduce a long detail window until the choices and footer
    // fit the measured frame instead of clipping them behind its content.
    let mut modal_area = centered_rect(70, 100, area);
    let setup_card = is_access_setup_card(&request.request_id);
    let horizontal_padding = if setup_card && modal_area.width >= 20 {
        2
    } else {
        0
    };
    let vertical_padding = if setup_card && modal_area.height >= 10 {
        1
    } else {
        0
    };
    let wrap_cols = body_wrap_cols(modal_area.width.saturating_sub(2 * horizontal_padding));
    let available_lines = modal_area.height.saturating_sub(2 + 2 * vertical_padding) as usize;
    let mut detail_limit = DETAIL_MAX_LINES;
    let mut lines = approval_lines_with_detail_limit(
        request,
        state,
        owns_navigation,
        config,
        wrap_cols,
        detail_limit,
    );
    if lines.len() > available_lines {
        // A zero-detail pass measures the header, choices, footer and overflow
        // marker once. Reserve those rows first, then fill the rest with the
        // detail window. At most one marker can appear or disappear when the
        // window changes, so only a final one-row correction may be needed.
        let reserved =
            approval_lines_with_detail_limit(request, state, owns_navigation, config, wrap_cols, 0)
                .len();
        detail_limit = available_lines
            .saturating_sub(reserved)
            .min(DETAIL_MAX_LINES);
        lines = approval_lines_with_detail_limit(
            request,
            state,
            owns_navigation,
            config,
            wrap_cols,
            detail_limit,
        );
        while lines.len() > available_lines && detail_limit > 0 {
            detail_limit -= 1;
            lines = approval_lines_with_detail_limit(
                request,
                state,
                owns_navigation,
                config,
                wrap_cols,
                detail_limit,
            );
        }
    }
    state.visible_detail_lines.set(detail_limit);
    let content_height = (lines.len() as u16).saturating_add(2 + 2 * vertical_padding);
    if content_height < modal_area.height {
        let dy = (modal_area.height - content_height) / 2;
        modal_area.y = modal_area.y.saturating_add(dy);
        modal_area.height = content_height;
    }
    // A client-originated card is not a tool approval, and a frame that says
    // it is misdescribes what the user is being asked.
    let title = match request.request_id.as_str() {
        crate::workspace_trust::WORKSPACE_TRUST_REQUEST_ID => {
            crate::workspace_trust::session_open_title(request)
        }
        crate::spend::STOP_CARD_REQUEST_ID => {
            burin_tui_util::localization::translate("Session limit")
        }
        MODEL_SUGGESTION_REQUEST => burin_tui_util::localization::translate("Choose a model"),
        PROJECT_PERMISSIONS_REQUEST => {
            burin_tui_util::localization::translate("Project permissions")
        }
        FOLDER_CONSENT_REQUEST => burin_tui_util::localization::translate("Folders"),
        QUESTION_REQUEST => burin_tui_util::localization::translate("Question"),
        _ => burin_tui_util::localization::translate("Tool approval required"),
    };
    let title = &match state.waiting {
        0 => title.to_string(),
        waiting => format!("{title} (1/{})", waiting + 1),
    };
    if setup_card {
        use ratatui::widgets::{Clear, Padding};
        let block = burin_tui_widgets::modal_block(title).padding(Padding::new(
            horizontal_padding,
            horizontal_padding,
            vertical_padding,
            vertical_padding,
        ));
        let inner = block.inner(modal_area);
        frame.render_widget(Clear, modal_area);
        frame.render_widget(block, modal_area);
        frame.render_widget(Paragraph::new(Text::from(lines)), inner);
    } else {
        render_modal(frame, modal_area, title, Paragraph::new(Text::from(lines)));
    }
}

/// Build the modal body lines. Split out from [`render`] so the layout is
/// testable without a `Frame` and so [`render`] can size the modal to content.
#[cfg(test)]
fn approval_lines(
    request: &ApprovalRequest,
    state: &ApprovalState,
    config: &RenderConfig,
    wrap_cols: usize,
) -> Vec<Line<'static>> {
    approval_lines_with_detail_limit(request, state, true, config, wrap_cols, DETAIL_MAX_LINES)
}

fn approval_lines_with_detail_limit(
    request: &ApprovalRequest,
    state: &ApprovalState,
    owns_navigation: bool,
    config: &RenderConfig,
    wrap_cols: usize,
    detail_limit: usize,
) -> Vec<Line<'static>> {
    let mut lines: Vec<Line<'static>> = Vec::new();

    // Header: the tool named in product words, then the concrete thing being
    // decided, wrapped rather than clipped.
    //
    // bc#8708: this was one unwrapped `Line`, so a long command ended mid-path
    // inside a quoted argument with no affordance to see the rest. The decision
    // this overlay asks for is a security decision, and `Ctrl+A` makes it a
    // standing one, so the command has to be legible in full.
    // The header names the tool, so it takes the identity form rather than a
    // tense: `run` reads as `Run`, `linear__create` as `Linear create`. The
    // tensed verb belongs to a transcript row describing something that
    // already happened or is happening; this modal is asking permission.
    let tool_name = burin_tui_state::humanize(&request.tool_name);
    let tool_label = visible_approval_text(burin_tui_util::localization::translate(&tool_name));
    let head = Line::from(Span::styled(
        tool_label,
        Style::default()
            .fg(config.palette.info)
            .add_modifier(Modifier::BOLD),
    ));
    let question = request.request_id == QUESTION_REQUEST;
    if !question {
        lines.push(head);
    }
    //
    // The modal is sized to its content and capped at the screen, so an
    // unbounded header would push the options off the bottom of a short
    // terminal — trading one unreadable surface for another. Cap it, and when
    // the cap bites say so in words. At 72 columns the cap holds a command
    // several times longer than anything a shell realistically produces.
    let summary_lines: Vec<_> = request
        .action_summary
        .split_inclusive('\n')
        .flat_map(|raw| {
            wrap_command(
                &visible_approval_text(raw),
                wrap_cols.saturating_sub(2).max(1),
            )
        })
        .collect();
    let hidden = summary_lines.len().saturating_sub(SUMMARY_MAX_LINES);
    for chunk in summary_lines.iter().take(SUMMARY_MAX_LINES) {
        lines.push(payload_line(
            chunk.clone(),
            dim_style_with(config.palette.subtle),
            config,
        ));
    }
    if hidden > 0 {
        let overflow = if hidden == 1 {
            burin_tui_util::localized_format!("  … {hidden} more line not shown", hidden = hidden)
        } else {
            burin_tui_util::localized_format!("  … {hidden} more lines not shown", hidden = hidden)
        };
        lines.push(Line::from(Span::styled(
            overflow,
            Style::default()
                .fg(config.palette.warning)
                .add_modifier(Modifier::BOLD),
        )));
    }

    // What a yes actually decides, when it decides more than this call.
    if let Some(note) = request.workspace_trust_note.as_deref() {
        lines.push(Line::from(""));
        let style = Style::default()
            .fg(config.palette.warning)
            .add_modifier(Modifier::BOLD);
        for chunk in wrap_plain(note, wrap_cols) {
            lines.push(Line::from(Span::styled(chunk, style)));
        }
    }

    // Lethal-trifecta confirmation reason — why this otherwise-auto call is
    // held. Most prominent (red/bold), so it reads first.
    if let Some(reason) = request.risk_reason.as_deref() {
        lines.push(Line::from(""));
        let warn = Style::default()
            .fg(if request.person_only {
                config.palette.warning
            } else {
                config.palette.danger
            })
            .add_modifier(Modifier::BOLD);
        for (index, chunk) in wrap_plain(reason, wrap_cols).into_iter().enumerate() {
            let text = if index == 0 {
                format!("\u{26a0} {chunk}")
            } else {
                format!("  {chunk}")
            };
            lines.push(Line::from(Span::styled(text, warn)));
        }
    }

    // Rug-pull warning: an MCP server changed this tool since first approval.
    if request.tool_schema_changed {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate(
                "\u{26a0} This tool's description changed since you approved it.",
            )
            .to_string(),
            Style::default()
                .fg(config.palette.warning)
                .add_modifier(Modifier::BOLD),
        )));
    }

    // Detail body — a scrollable window over the diff/command preview. A body
    // taller than `DETAIL_MAX_LINES` can be paged with Ctrl+PgUp/PgDn instead of
    // being approved blind past the clip; `↑ N above` / `↓ N below` markers show
    // how much is out of view in each direction.
    let mut detail_overflows = false;
    let mut all: Vec<Line<'static>> = Vec::new();
    for context in &request.execution_context {
        let (label, value) = context.display_parts();
        all.push(Line::from(Span::styled(
            format!("{label}:"),
            Style::default().add_modifier(Modifier::BOLD),
        )));
        all.extend(detail_rows(value, wrap_cols, config));
    }
    if let Some(detail) = request
        .detail
        .as_deref()
        .filter(|detail| !detail.is_empty())
    {
        all.extend(detail.split('\n').flat_map(|raw| {
            if question {
                plain_rows(raw, wrap_cols)
            } else {
                detail_rows(raw, wrap_cols, config)
            }
        }));
    }
    if !all.is_empty() {
        lines.push(Line::from(""));
        let total = all.len();
        state.detail_rows.set(total);
        detail_overflows = total > detail_limit;
        let max_scroll = total.saturating_sub(detail_limit);
        let scroll = state.detail_scroll().min(max_scroll);
        if detail_overflows {
            lines.push(if scroll > 0 {
                Line::from(Span::styled(
                    burin_tui_util::localized_format!("↑ {scroll} above", scroll = scroll),
                    dim_style_with(config.palette.subtle),
                ))
            } else {
                Line::from("")
            });
        }
        lines.extend(all.into_iter().skip(scroll).take(detail_limit));
        let below = total.saturating_sub(scroll + detail_limit);
        if detail_overflows {
            lines.push(if below > 0 {
                let overflow = if below == 1 {
                    burin_tui_util::localized_format!("↓ {below} more line below", below = below)
                } else {
                    burin_tui_util::localized_format!("↓ {below} more lines below", below = below)
                };
                Line::from(Span::styled(
                    overflow,
                    dim_style_with(config.palette.subtle),
                ))
            } else {
                Line::from("")
            });
        }
    }

    // Static model-visible prose follows the concrete proposal and stays
    // collapsed by default. The description remains available for security
    // review without pushing the target/diff below the first screen.
    let has_description = request
        .tool_description
        .as_deref()
        .is_some_and(|description| !description.is_empty());
    if let Some(description) = request
        .tool_description
        .as_deref()
        .filter(|description| !description.is_empty())
    {
        lines.push(Line::from(""));
        if state.description_expanded() {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localization::translate(
                    if is_access_setup_card(&request.request_id) {
                        "Details (Tab to hide):"
                    } else {
                        "Tool description (Tab to hide):"
                    },
                ),
                dim_style_with(config.palette.subtle),
            )));
            let wrapped = wrap_plain(description, wrap_cols.saturating_sub(2).max(1));
            for raw in wrapped.iter().take(DETAIL_MAX_LINES) {
                lines.push(payload_line(
                    raw.clone(),
                    dim_style_with(config.palette.subtle),
                    config,
                ));
            }
            let hidden = wrapped.len().saturating_sub(DETAIL_MAX_LINES);
            if hidden > 0 {
                let overflow = if hidden == 1 {
                    burin_tui_util::localized_format!("… {hidden} more line", hidden = hidden)
                } else {
                    burin_tui_util::localized_format!("… {hidden} more lines", hidden = hidden)
                };
                lines.push(Line::from(Span::styled(
                    overflow,
                    dim_style_with(config.palette.subtle),
                )));
            }
        } else {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localization::translate(
                    if is_access_setup_card(&request.request_id) {
                        "Details hidden, Tab to show"
                    } else {
                        "Tool description hidden, Tab to show"
                    },
                ),
                dim_style_with(config.palette.subtle),
            )));
        }
    }

    // Options.
    lines.push(Line::from(""));
    let selected = state.selected_in(request.options.len());
    for (index, option) in request.options.iter().enumerate() {
        if question {
            let label = format!("{}. {}", index + 1, option.label);
            let chosen = state.chosen.contains(&index);
            for (row, text) in wrap_plain(&label, wrap_cols.saturating_sub(2).max(1))
                .into_iter()
                .enumerate()
            {
                let caret = if chosen && row == 0 { "> " } else { "  " };
                let line = Line::from(format!("{caret}{text}"));
                lines.push(if chosen {
                    line.style(selected_style(config))
                } else {
                    line
                });
            }
        } else {
            lines.push(option_line(option, index == selected, config));
        }
    }

    if !state.typed.is_empty() {
        lines.push(Line::from(""));
        for raw in state.typed.split('\n') {
            lines.extend(plain_rows(raw, wrap_cols));
        }
    }

    // Footer hint. When the detail body overflows its window, keep both scroll
    // targets named in one width-bounded line so the detail
    // key stays visible in an 80-column terminal's narrower modal without
    // pushing the choices off a 24-row screen.
    lines.push(Line::from(""));
    let footer = if owns_navigation {
        let keys = match (detail_overflows, has_description) {
            // Esc on the folder card asks again next launch; it denies nothing.
            (false, _) if request.request_id == FOLDER_CONSENT_REQUEST => {
                "\u{2191}/\u{2193} select, Enter toggle or answer, Esc ask later"
            }
            (false, _) if question && request.options.is_empty() => {
                "Type an answer, Enter send, Esc no answer"
            }
            (false, _) if question && request.takes_only_choices() => {
                "Choose with \u{2191}/\u{2193} or a number, Enter send, Esc no answer"
            }
            (false, _) if question => {
                "Choose with \u{2191}/\u{2193} or a number, or type an answer, Enter send, Esc no answer"
            }
            (true, _) => "PgUp/Dn transcript, Ctrl+PgUp/Dn detail, Enter/Esc",
            (false, true) => "\u{2191}/\u{2193} select, Tab description, Enter confirm, Esc deny",
            (false, false) => "\u{2191}/\u{2193} select, Enter confirm, Esc deny",
        };
        burin_tui_util::localization::translate(keys).to_string()
    } else {
        accelerator_footer(&request.options)
    };
    if !footer.is_empty() {
        for chunk in wrap_hints(&footer, wrap_cols) {
            lines.push(styled_hint(&chunk, config));
        }
    }

    lines
}

/// The footer for a card that does not hold the navigation keys: only the
/// option accelerators, which answer it whatever the composer holds.
fn accelerator_footer(options: &[ApprovalOption]) -> String {
    let keys: Vec<String> = options
        .iter()
        .filter_map(|option| option.accelerator)
        .map(|key| burin_tui_util::localized_format!("Ctrl+{}", key.to_ascii_uppercase()))
        .collect();
    if keys.is_empty() {
        String::new()
    } else {
        burin_tui_util::localized_format!("{} answer", keys.join("/"))
    }
}

/// Build a styled option row. Semantic green/red distinguishes unselected
/// choices; the active row uses the theme's canonical selection pair so every
/// child span stays legible on the highlight background.
fn option_line(option: &ApprovalOption, is_selected: bool, config: &RenderConfig) -> Line<'static> {
    let caret = if is_selected { "> " } else { "  " };
    let base_color = if option.grants {
        config.palette.success
    } else {
        config.palette.danger
    };
    let foreground = if is_selected {
        config.palette.selected_text
    } else {
        base_color
    };
    let mut spans = vec![Span::raw(caret)];
    // Show the required modifier in the badge so the approving shortcut cannot
    // be mistaken for ordinary composer input.
    if let Some(key) = option.accelerator {
        spans.push(Span::styled(
            burin_tui_util::localized_format!("[Ctrl+{}] ", key.to_ascii_uppercase()),
            Style::default().fg(foreground).add_modifier(Modifier::BOLD),
        ));
    }
    spans.push(Span::styled(
        visible_approval_text(&option.label),
        Style::default().fg(foreground).add_modifier(Modifier::BOLD),
    ));
    if option.remember {
        let remembered = if is_selected {
            Style::default().fg(foreground)
        } else {
            dim_style_with(config.palette.subtle)
        };
        spans.push(Span::styled(
            burin_tui_util::localization::translate(", remembered"),
            remembered,
        ));
    }
    let mut line = Line::from(spans);
    if is_selected {
        line = line.style(selected_style(config));
    }
    line
}

fn selected_style(config: &RenderConfig) -> Style {
    Style::default()
        .fg(config.palette.selected_text)
        .bg(config.palette.selected_background)
        .add_modifier(Modifier::BOLD)
}

/// Build the `harn.hitl.respond` params for the option `option_id` of
/// `request`, or `None` when no option carries that id.
///
/// The returned object matches `harn_vm::HitlHostResponse` (snake_case):
///
/// ```json
/// { "request_id": "hitl_approval_…", "approved": true }
/// { "request_id": "hitl_approval_…", "approved": false, "reason": "Denied by user" }
/// ```
///
/// `remember` options additionally carry a `metadata.remember = true` flag so
/// host policy can persist the rule (the TS "session"/"workspace" approvals).
///
/// **Deviation from the brief's `{granted}` parenthetical:** harn's
/// `harn.hitl.respond` reads `approved`, not `granted` (that key belongs to the
/// synchronous `session/request_permission` *response*). We match what harn
/// actually parses. A host that needs the synchronous shape can trivially remap
/// `approved` → `granted`; [`permission_response`] does exactly that.
pub fn decision_response(request: &ApprovalRequest, option_id: &str) -> Option<Value> {
    let option = request.options.iter().find(|o| o.id == option_id)?;
    let mut obj = serde_json::Map::new();
    obj.insert("request_id".to_string(), json!(request.request_id));
    obj.insert("approved".to_string(), json!(option.grants));
    if !option.grants {
        let reason = option
            .reason
            .clone()
            .unwrap_or_else(|| "Denied by user".to_string());
        obj.insert("reason".to_string(), json!(reason));
    } else if let Some(reason) = option.reason.clone() {
        obj.insert("reason".to_string(), json!(reason));
    }
    if option.remember {
        obj.insert("metadata".to_string(), json!({ "remember": true }));
    }
    Some(Value::Object(obj))
}

/// Build the canonical ACP `session/request_permission` response for the chosen
/// option. As of harn v0.8.51 (#2639) this is the **nested**
/// `RequestPermissionOutcome` envelope: `{ outcome: { outcome: "selected",
/// optionId } }`. The identifier is the exact option Harn offered. Any
/// explicit choice is a *selected* option; only a dismissal (Esc) is `cancelled`
/// (see [`permission_cancelled`]). Returns `None` when no option carries
/// `option_id`. Delegates the wire-shape construction to the protocol crate
/// (the single owner of the permission envelope).
pub fn permission_response(request: &ApprovalRequest, option_id: &str) -> Option<Value> {
    let option = request.options.iter().find(|o| o.id == option_id)?;
    Some(burin_tui_protocol::permission_selected_outcome(
        &option.response_id,
    ))
}

/// Build a selected response for the first grant option offered by Harn.
/// Returns `None` when the request contains no validated grant, allowing
/// callers to fail closed with a cancelled outcome.
pub fn permission_grant_response(request: &ApprovalRequest) -> Option<Value> {
    permission_response(request, permission_grant_option_id(request)?)
}

/// Return the offered one-shot grant id suitable for an automatic decision.
/// Persistent grants require an explicit user selection and are never chosen
/// by policy, session memory, remote shorthand, or headless automation.
pub fn permission_grant_option_id(request: &ApprovalRequest) -> Option<&str> {
    request
        .options
        .iter()
        .find(|option| option.grants && !option.remember)
        .map(|option| option.id.as_str())
}

/// Return the offered one-shot rejection id suitable for an automatic denial.
pub fn permission_reject_option_id(request: &ApprovalRequest) -> Option<&str> {
    request
        .options
        .iter()
        .find(|option| !option.grants && !option.remember)
        .map(|option| option.id.as_str())
}

/// The canonical ACP `cancelled` permission outcome (#2639 nested form) — the
/// user dismissed the prompt (Esc) without choosing an option.
pub fn permission_cancelled() -> Value {
    burin_tui_protocol::permission_cancelled_outcome()
}

#[cfg(test)]
mod tests;
