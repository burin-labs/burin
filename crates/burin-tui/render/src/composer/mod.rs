//! Prompt composer — the multiline input editor and its rendering
//! (`#1370`, part of epic `#1364`).
//!
//! A Rust port of the TUI's prompt input, scoped to the *edit + render* core:
//! - `tui/src/components/prompt-input.tsx` (edit ops, slash/mention triggers,
//!   placeholder + cursor rendering)
//! - `tui/src/util/large-paste.ts` (paste coalescing thresholds)
//! - `tui/src/util/composer-chips.ts` (chip label form for coalesced pastes)
//!
//! Boundary: this module owns the prompt-specific metadata and exposes edit
//! methods the app calls *after* it resolves a key (via the `input` crate). The
//! buffer, cursor, word movement, and undo/redo mechanics are delegated to
//! `ratatui-textarea`; the composer does NOT depend on `input`, read the keyboard,
//! or own a clock. Likewise the actual slash/mention *pickers* live in the
//! `widgets` crate; the composer only emits the lightweight
//! [`Composer::slash_trigger`] / [`Composer::mentions`] signals that drive them.
//!
//! Parity notes / deviations from the TS source:
//! - The TS composer state is `Array<ChipPart>` with rich inline chips for
//!   @-mentions and pastes that round-trip across history. This Rust port keeps
//!   a `ratatui-textarea` editor plus prompt metadata for accepted chips. The
//!   inline labels remain ordinary editable text.
//! - Coalesced pastes are kept **in memory** on the [`Composer`] (a
//!   [`PasteChip`] carrying the full text), not spooled to
//!   `<projectRoot>/.burin/composer-paste/<id>.txt` as `large-paste.ts` does.
//!   Spooling is an fs concern that belongs to the app/engine layer; `render`
//!   stays pure. The full text is exposed via [`Composer::pastes`] so the app
//!   can spool + serialize it at submit time.
//! - Cursor columns are **char** offsets because that is `ratatui-textarea`'s public
//!   model, but the caret only ever *rests* on a grapheme-cluster boundary:
//!   every movement and deletion op routes its column through
//!   [`crate::text_cursor`], which owns the definition of a legal caret
//!   position (`#5748`). Rendering converts the prefix before the cursor to
//!   terminal cell width so wide glyphs do not shift the caret.
//! - `slash_trigger()` mirrors `findActiveSlashCommand`: a single-line buffer
//!   that starts with `/` and contains no whitespace. `mentions()` mirrors
//!   `findActiveMention`'s "`@` not preceded by a word char" rule but reports
//!   *all* mention spans (the app decides which one the cursor is in).

use ratatui::layout::{Position, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;
use ratatui::Frame;
use ratatui_textarea::{CursorMove, DataCursor, TextArea};
use unicode_width::UnicodeWidthChar;

mod caret;

use crate::input_highlight::{slice_chars, styled_input_chunk};
use crate::RenderConfig;

use burin_tui_util::format::format_bytes;
use burin_tui_widgets::{dim_style_with, panel};

/// Width of the "> " prompt gutter on the first interior column.
const COMPOSER_GUTTER: u16 = 2;

/// Byte size at or above which a paste coalesces into a chip. Mirrors
/// `LARGE_PASTE_THRESHOLD_BYTES` in `large-paste.ts` (32 KiB).
pub const LARGE_PASTE_THRESHOLD_BYTES: usize = 32 * 1024;

/// Default line count at or above which a paste coalesces into a chip. Mirrors
/// `DEFAULT_LARGE_PASTE_THRESHOLD_LINES` (1000). Overridable per call to
/// [`Composer::insert_str_with_threshold`].
pub const DEFAULT_LARGE_PASTE_THRESHOLD_LINES: usize = 1000;

/// A coalesced large paste. The full text stays here so the app can spool +
/// serialize it at submit time; the composer renders only a compact chip
/// label so a huge paste never bloats the visible buffer (the TS
/// `PastedBlob` chip + `large-paste.ts` spool, collapsed into one in-memory
/// value for the pure render layer).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PasteChip {
    /// Stable id, used in the chip label and for the app to address a paste.
    pub id: String,
    /// The full pasted payload. Exposed so the app can spool + ship it.
    pub full_text: String,
    /// Byte length of `full_text` (UTF-8), cached for the label.
    pub byte_len: usize,
    /// Line count of `full_text`, cached for the label.
    pub line_count: usize,
}

impl PasteChip {
    pub fn new(id: impl Into<String>, text: &str) -> Self {
        Self {
            id: id.into(),
            byte_len: text.len(),
            line_count: count_lines(text),
            full_text: text.to_string(),
        }
    }

    /// The compact label rendered in the buffer, mirroring the TS
    /// `partToLabel` pasted-blob form:
    /// `[ pasted #<id>: <n> lines, <size> ]`.
    pub fn label(&self) -> String {
        burin_tui_util::localized_format!(
            "[ pasted #{}: {} lines, {} ]",
            self.id,
            self.line_count,
            format_bytes(self.byte_len as u64)
        )
    }
}

/// A file mention accepted from the `@` picker. The label lives inline in the
/// editable text buffer; this metadata lets the app attach the live file
/// contents as ACP prompt blocks at submit time.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileMentionChip {
    /// Stable id, used by the app to de-duplicate prompt attachments.
    pub id: String,
    /// Project-relative display path.
    pub relative_path: String,
    /// Absolute path resolved when the picker accepted the mention.
    pub absolute_path: String,
    /// Directories serialize as resource links; files may embed their text.
    pub is_dir: bool,
    /// File size in bytes when the chip was accepted.
    pub byte_len: Option<u64>,
}

impl FileMentionChip {
    /// The compact label rendered inline in the composer.
    pub fn label(&self) -> String {
        format!("[ {} ]", self.relative_path)
    }
}

/// An image attached to the next prompt (clipboard paste or `/attach <path>`).
///
/// Mirrors the Swift app's `attachedImages` strip (`ImageAttachmentStrip`):
/// the bytes are held base64-encoded so the app can ship them as an ACP
/// `image` content block at submit time without re-reading the source. Unlike
/// the editable text chips, image attachments have no inline label in the
/// buffer — they live as out-of-band metadata and surface only as the
/// `[ N image(s) attached ]` strip rendered above the prompt.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImageAttachment {
    /// Stable id, used by the app to address an attachment.
    pub id: String,
    /// IANA media type, e.g. `image/png` (clipboard pastes normalize to PNG).
    pub mime_type: String,
    /// Base64-encoded image bytes (standard alphabet, no data: prefix).
    pub data_base64: String,
    /// Decoded byte length, cached for the strip label.
    pub byte_len: usize,
    /// Display source: a file name for `/attach`, or `clipboard` for a paste.
    pub source: String,
}

/// True iff `text` should coalesce into a chip: at or above the byte bound, OR
/// at or above the line bound. Mirrors `shouldCollapsePaste`.
fn should_collapse_paste(text: &str, threshold_lines: usize) -> bool {
    if text.len() >= LARGE_PASTE_THRESHOLD_BYTES {
        return true;
    }
    count_lines(text) >= threshold_lines
}

/// Line count, mirroring `countLines` in `large-paste.ts`: empty string is 0,
/// otherwise `1 + (number of '\n')`.
fn count_lines(text: &str) -> usize {
    if text.is_empty() {
        return 0;
    }
    1 + text.bytes().filter(|&b| b == b'\n').count()
}

/// A span of an `@…` mention token within the buffer. Offsets are
/// **char** offsets into the line, matching the cursor model.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MentionSpan {
    /// 0-based line index.
    pub row: usize,
    /// Char offset of the `@` within the line.
    pub start: usize,
    /// Char offset one past the end of the token (exclusive).
    pub end: usize,
}

/// The `@...` mention token currently under the cursor.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ActiveMention {
    /// Span to replace when a picker entry is accepted.
    pub span: MentionSpan,
    /// Query text between `@` and the cursor.
    pub query: String,
}

/// The multiline prompt composer: an editor plus prompt-specific chip metadata.
/// Pure edit/render state — no I/O, no clock, no key handling.
#[derive(Clone, Debug)]
pub struct Composer {
    /// The underlying editor. It owns the line buffer, cursor movement,
    /// selection-ready state, and undo/redo history.
    editor: TextArea<'static>,
    /// Coalesced large pastes, newest last. The chip label lives inline in the
    /// buffer text; this carries the full payload for submit.
    pastes: Vec<PasteChip>,
    /// Accepted file-mention chips, newest last. The labels remain editable
    /// plain text; submit filters this metadata against the labels still
    /// present in the buffer so deleted chips do not leak into prompts.
    file_mentions: Vec<FileMentionChip>,
    /// Monotonic counter for paste-chip ids.
    paste_counter: usize,
    /// Monotonic counter for file-mention chip ids.
    file_counter: usize,
    /// Images attached to the next prompt, newest last. Surfaced as the
    /// `[ N image(s) attached ]` strip and shipped as ACP `image` blocks.
    images: Vec<ImageAttachment>,
    /// Monotonic counter for image-attachment ids.
    image_counter: usize,
}

impl Default for Composer {
    fn default() -> Self {
        Self::new()
    }
}

impl Composer {
    /// A fresh, empty composer: one empty line, cursor at the origin.
    pub fn new() -> Self {
        Self {
            editor: TextArea::default(),
            pastes: Vec::new(),
            file_mentions: Vec::new(),
            paste_counter: 0,
            file_counter: 0,
            images: Vec::new(),
            image_counter: 0,
        }
    }

    // --- Inspection ---

    /// The buffer lines (read-only).
    pub fn lines(&self) -> &[String] {
        self.editor.lines()
    }

    /// Cursor position as `(row, col)` with `col` a char offset.
    pub fn cursor(&self) -> (usize, usize) {
        let DataCursor(row, col) = self.editor.cursor();
        (row, col)
    }

    /// The coalesced large pastes captured so far (read-only). The app reads
    /// these at submit time to spool + serialize the full payloads.
    pub fn pastes(&self) -> &[PasteChip] {
        &self.pastes
    }

    /// The accepted file mentions captured so far (read-only).
    pub fn file_mentions(&self) -> &[FileMentionChip] {
        &self.file_mentions
    }

    /// The images attached to the next prompt (read-only). The app reads these
    /// at submit time to build ACP `image` content blocks.
    pub fn images(&self) -> &[ImageAttachment] {
        &self.images
    }

    /// Attach an image to the next prompt. `data_base64` is the standard-alphabet
    /// base64 of the image bytes; `byte_len` is the decoded length (for the
    /// strip label). Returns the assigned attachment id.
    pub fn attach_image(
        &mut self,
        mime_type: impl Into<String>,
        data_base64: impl Into<String>,
        byte_len: usize,
        source: impl Into<String>,
    ) -> String {
        self.image_counter += 1;
        let id = format!("img-{}", self.image_counter);
        self.images.push(ImageAttachment {
            id: id.clone(),
            mime_type: mime_type.into(),
            data_base64: data_base64.into(),
            byte_len,
            source: source.into(),
        });
        id
    }

    /// Drop every attached image (without clearing the text buffer).
    pub fn clear_images(&mut self) {
        self.images.clear();
    }

    /// Extra interior rows the attachment strip occupies (0 or 1). The app's
    /// layout adds this to the composer height so the strip never clips the
    /// editable text.
    pub fn image_strip_rows(&self) -> usize {
        if self.images.is_empty() {
            0
        } else {
            1
        }
    }

    /// The `[ N image(s) attached ]` strip label, sized in bytes. Mirrors the
    /// minimal "[1 image attached]" indicator called for in #3219.
    pub fn image_strip_label(&self) -> String {
        let count = self.images.len();
        let total: usize = self.images.iter().map(|image| image.byte_len).sum();
        if count == 1 {
            burin_tui_util::localized_format!(
                "📎 {count} image attached ({})",
                format_bytes(total as u64),
                count = count
            )
        } else {
            burin_tui_util::localized_format!(
                "📎 {count} images attached ({})",
                format_bytes(total as u64),
                count = count
            )
        }
    }

    /// The full buffer text with `\n` between lines (chip labels included
    /// verbatim — they live inline in the buffer).
    pub fn text(&self) -> String {
        self.lines().join("\n")
    }

    /// True iff the buffer holds no characters at all.
    pub fn is_empty(&self) -> bool {
        self.editor.is_empty()
    }

    /// Number of chars in a line (helper; cursor cols are char offsets).
    fn line_chars(line: &str) -> usize {
        line.chars().count()
    }

    /// Wrap `rendered` into display chunks of at most `width` terminal cells,
    /// returning each chunk's `[start, end)` **char** bounds. Breaks prefer the
    /// last whitespace boundary that fits; when a single token is wider than the
    /// row, the fallback remains a hard cell wrap. A wide glyph is never split:
    /// one that would straddle the boundary starts the next chunk (and an
    /// over-wide glyph occupies its own chunk). An empty string yields a single
    /// empty chunk so a blank line still takes one display row. `width == 0`
    /// yields one unbroken chunk (degenerate; callers size the box so this only
    /// happens when the panel has no room to render anyway).
    pub(crate) fn wrap_char_bounds(rendered: &str, width: usize) -> Vec<(usize, usize)> {
        let widths = rendered
            .chars()
            .map(|ch| UnicodeWidthChar::width(ch).unwrap_or(0))
            .collect::<Vec<_>>();
        let chars = rendered.chars().collect::<Vec<_>>();
        let total = chars.len();
        if width == 0 {
            return vec![(0, total)];
        }
        let mut bounds = Vec::new();
        let mut start = 0usize;
        while start < total {
            let mut end = start;
            let mut cells = 0usize;
            let mut last_break = None;
            while end < total {
                let next = widths[end];
                if end > start && cells + next > width {
                    break;
                }
                if end == start && next > width {
                    end += 1;
                    break;
                }
                cells += next;
                end += 1;
                if chars[end - 1].is_whitespace() {
                    last_break = Some(end);
                }
            }
            if end >= total {
                bounds.push((start, total));
                break;
            }
            let break_at = last_break
                .filter(|break_at| *break_at > start)
                .unwrap_or(end);
            bounds.push((start, break_at));
            start = break_at;
        }
        if bounds.is_empty() {
            bounds.push((0, 0));
        }
        bounds
    }

    /// Number of display rows the buffer occupies inside a composer box
    /// `area_width` cells wide, wrapped exactly as [`Self::render_inner`] wraps
    /// it (the attachment strip is excluded — the app adds
    /// [`Composer::image_strip_rows`] separately). Always `>= 1`.
    pub fn wrapped_row_count(&self, area_width: u16) -> usize {
        let text_width = Self::text_width(area_width.saturating_sub(2));
        self.lines()
            .iter()
            .map(|line| Self::wrap_char_bounds(line, text_width).len())
            .sum::<usize>()
            .max(1)
    }

    /// Text cells inside the border: minus the "> " prompt gutter and one
    /// reserved right column (bc#8756) so the block cursor never covers the
    /// character just typed at the last column.
    fn text_width(inner_width: u16) -> usize {
        usize::from(inner_width.saturating_sub(COMPOSER_GUTTER + 1))
    }

    fn jump_arg(value: usize) -> u16 {
        u16::try_from(value).unwrap_or(u16::MAX)
    }

    fn move_cursor_to(&mut self, row: usize, col: usize) {
        self.editor
            .move_cursor(CursorMove::Jump(Self::jump_arg(row), Self::jump_arg(col)));
    }

    fn text_area_from_text(text: &str) -> TextArea<'static> {
        let lines: Vec<String> = text
            .split('\n')
            .map(|line| line.strip_suffix('\r').unwrap_or(line).to_string())
            .collect();
        let last_row = lines.len().saturating_sub(1);
        let last_col = lines
            .get(last_row)
            .map(|line| Self::line_chars(line))
            .unwrap_or(0);
        let mut editor = TextArea::new(lines);
        editor.move_cursor(CursorMove::Jump(
            Self::jump_arg(last_row),
            Self::jump_arg(last_col),
        ));
        editor
    }

    // --- Edit ops (the app calls these after resolving a key) ---

    /// Insert a single char at the cursor and advance the cursor past it.
    pub fn insert_char(&mut self, ch: char) {
        self.editor.insert_char(ch);
    }

    /// Insert a string at the cursor. A multi-line string splits the current
    /// line and threads the cursor to the end of the inserted text.
    ///
    /// Strings over the coalesce threshold collapse into a [`PasteChip`]: the
    /// chip's label is inserted into the buffer (as plain text) and the full
    /// payload is retained on the composer (see [`Composer::pastes`]). This is
    /// the paste path — small pastes insert literally. Mirrors
    /// `shouldCollapsePaste` + `makePastedBlob`.
    pub fn insert_str(&mut self, text: &str) {
        self.insert_str_with_threshold(text, DEFAULT_LARGE_PASTE_THRESHOLD_LINES);
    }

    /// [`Composer::insert_str`] with an explicit line threshold (the env knob
    /// `BURIN_TUI_LARGE_PASTE_THRESHOLD_LINES` is resolved by the app, which
    /// passes the result here so `render` stays free of env reads).
    pub fn insert_str_with_threshold(&mut self, text: &str, threshold_lines: usize) {
        if text.is_empty() {
            return;
        }
        if should_collapse_paste(text, threshold_lines) {
            self.paste_counter += 1;
            let chip = PasteChip::new(format!("pb-{}", self.paste_counter), text);
            let label = chip.label();
            self.pastes.push(chip);
            // Insert the label verbatim (single-line — labels never contain
            // newlines), advancing the cursor past it.
            self.insert_plain_str(&label);
            return;
        }
        self.insert_plain_str(text);
    }

    /// Insert `text` literally at the cursor, splitting on `\n`. No coalescing.
    pub fn insert_plain_str(&mut self, text: &str) {
        let _ = self.editor.insert_str(text);
    }

    /// Replace the given span with literal text and place the cursor after it.
    fn replace_span_with_text(&mut self, span: MentionSpan, text: &str) {
        if span.row >= self.lines().len() {
            return;
        }
        let line_len = Self::line_chars(&self.lines()[span.row]);
        let start_col = span.start.min(line_len);
        let end_col = span.end.min(line_len).max(start_col);
        self.move_cursor_to(span.row, start_col);
        let chars_to_delete = end_col.saturating_sub(start_col);
        if chars_to_delete > 0 {
            let _ = self.editor.delete_str(chars_to_delete);
        }
        let _ = self.editor.insert_str(text);
    }

    /// Replace an active `@...` mention with a file chip label plus a trailing
    /// space, matching the TS picker acceptance behavior.
    pub fn insert_file_mention(
        &mut self,
        span: MentionSpan,
        relative_path: impl Into<String>,
        absolute_path: impl Into<String>,
        is_dir: bool,
        byte_len: Option<u64>,
    ) {
        self.file_counter += 1;
        let mut relative_path = relative_path.into();
        if is_dir && !relative_path.ends_with('/') {
            relative_path.push('/');
        }
        let chip = FileMentionChip {
            id: format!("fm-{}", self.file_counter),
            relative_path,
            absolute_path: absolute_path.into(),
            is_dir,
            byte_len,
        };
        let replacement = format!("{} ", chip.label());
        self.replace_span_with_text(span, &replacement);
        self.file_mentions.push(chip);
    }

    // --- Buffer lifecycle ---

    /// Empty the buffer and reset the cursor + pastes.
    pub fn clear(&mut self) {
        self.editor = TextArea::default();
        self.pastes.clear();
        self.file_mentions.clear();
        self.images.clear();
        // `paste_counter` is intentionally *not* reset so ids stay unique
        // across the session even after a clear.
        // `file_counter` / `image_counter` follow the same rule.
    }

    /// Replace the prompt, discarding its attachments.
    pub fn set_text(&mut self, text: &str) {
        self.clear();
        self.edit_text(text);
    }

    /// Offer a starter prompt that typing replaces and submission preserves.
    pub fn set_suggested_text(&mut self, text: &str) {
        self.set_text(text);
        self.editor.select_all();
    }

    /// Edit the buffer while preserving attachments, including external edits.
    pub fn edit_text(&mut self, text: &str) {
        self.editor = Self::text_area_from_text(text);
    }

    /// Put an unsent message back in front of what is being written.
    pub fn put_back(&mut self, text: &str, pastes: Vec<PasteChip>, files: Vec<FileMentionChip>) {
        let draft = self.text();
        let both = !text.is_empty() && !draft.is_empty();
        let gap = if both { "\n\n" } else { "" };
        self.edit_text(&format!("{text}{gap}{draft}"));
        self.pastes.extend(pastes);
        self.file_mentions.extend(files);
    }

    /// Return the buffer text and clear the composer (submit).
    /// Callers must read attachment payloads before calling `take`.
    pub fn take(&mut self) -> String {
        let text = self.text();
        self.clear();
        text
    }

    /// Take the text and its chips, leaving attached images for the next message.
    /// A command line sends no image, so it must not use one up.
    pub fn take_command(&mut self) -> String {
        let images = std::mem::take(&mut self.images);
        let text = self.take();
        self.images = images;
        text
    }

    // --- Trigger detection (lightweight signals; the app drives the pickers) ---

    /// True iff the buffer is a single line starting with `/` and containing no
    /// whitespace — i.e. the user is partway through a slash command. Mirrors
    /// `findActiveSlashCommand`: once a space is typed (e.g. `/mcp `) this goes
    /// false so the menu hides. The app turns this into the actual menu.
    pub fn slash_trigger(&self) -> bool {
        self.slash_query().is_some()
    }

    /// The leading `/token` of the buffer's first line — the exact span the
    /// input highlighter paints — including the leading `/` and stopping at the
    /// first whitespace. Unlike [`Composer::slash_query`], this stays `Some`
    /// after arguments are typed (e.g. `/feedback hi` yields `/feedback`), so the
    /// app can classify the command word and drive the highlight's match state
    /// (bc#4838). `None` when the first line does not start with `/`.
    pub fn leading_slash_command(&self) -> Option<String> {
        let line = self.lines().first()?;
        if !line.starts_with('/') {
            return None;
        }
        let token: String = line.chars().take_while(|c| !c.is_whitespace()).collect();
        Some(token)
    }

    /// Active slash-command filter text, including the leading `/`.
    pub fn slash_query(&self) -> Option<String> {
        if self.lines().len() != 1 {
            return None;
        }
        let line = &self.lines()[0];
        if line.starts_with('/') && !line.chars().any(|c| c.is_whitespace()) {
            Some(line.clone())
        } else {
            None
        }
    }

    /// All `@…` mention spans in the buffer. A mention starts at an `@` that is
    /// at the start of a line or preceded by whitespace (so emails / decorators
    /// don't trigger) and runs until the next whitespace. Mirrors
    /// `findActiveMention`'s anchoring rule, but reports every mention rather
    /// than only the trailing in-progress one — the app picks the one the
    /// cursor sits in.
    pub fn mentions(&self) -> Vec<MentionSpan> {
        let mut spans = Vec::new();
        for (row, line) in self.lines().iter().enumerate() {
            let chars: Vec<char> = line.chars().collect();
            let mut i = 0;
            while i < chars.len() {
                if chars[i] == '@' {
                    let prev_ok = i == 0 || chars[i - 1].is_whitespace();
                    if prev_ok {
                        let mut end = i + 1;
                        while end < chars.len() && !chars[end].is_whitespace() {
                            end += 1;
                        }
                        // Only report a mention with at least one token char
                        // after the `@` (an isolated `@` is an empty query the
                        // picker would show, but we treat bare `@` as a span of
                        // length 1 so the app can still anchor the picker).
                        spans.push(MentionSpan { row, start: i, end });
                        i = end;
                        continue;
                    }
                }
                i += 1;
            }
        }
        spans
    }

    /// The mention token under the cursor, if any.
    pub fn active_mention(&self) -> Option<ActiveMention> {
        let (row, col) = self.cursor();
        for span in self.mentions() {
            if span.row == row && col > span.start && col <= span.end {
                let line = &self.lines()[row];
                let query_start = span.start + 1;
                let query_end = col.min(span.end);
                let query = slice_chars(line, query_start, query_end);
                return Some(ActiveMention { span, query });
            }
        }
        None
    }

    // --- Rendering ---

    /// Draw the input box into `area`: a rounded panel (reusing
    /// [`panel`]), a `>` prompt gutter, the buffer lines (or `placeholder`
    /// when empty), and a reported cursor position.
    ///
    /// The cursor position is *set on the frame* via
    /// [`Frame::set_cursor_position`] so the terminal draws a real caret, and
    /// is also returned so callers (and tests) can assert it without scraping
    /// the backend. Returns `None` when `area` is too small to hold the box
    /// interior.
    /// `slash_command_known` reflects whether the leading `/token` currently in
    /// the buffer matches a known command (see
    /// `burin_tui_commands::is_known_slash_input`). It drives the input
    /// highlight: a matched (or still-completing) command token is painted with
    /// the valid-command color, while a token that matches nothing is painted in
    /// the danger color so it never masquerades as a valid command (bc#4838).
    pub fn render(
        &self,
        frame: &mut Frame,
        area: Rect,
        placeholder: &str,
        slash_command_known: bool,
        config: &RenderConfig,
    ) -> Option<Position> {
        self.render_inner(frame, area, placeholder, false, slash_command_known, config)
    }

    /// Draw the input box while masking typed text one-for-one. Used for
    /// one-shot secret entry where the composer still owns editing/cursor state
    /// but the terminal must never paint the secret bytes. Masked entry never
    /// highlights a slash token, so the match state is irrelevant here.
    pub fn render_masked(
        &self,
        frame: &mut Frame,
        area: Rect,
        placeholder: &str,
        config: &RenderConfig,
    ) -> Option<Position> {
        self.render_inner(frame, area, placeholder, true, false, config)
    }

    fn render_inner(
        &self,
        frame: &mut Frame,
        area: Rect,
        placeholder: &str,
        masked: bool,
        slash_command_known: bool,
        config: &RenderConfig,
    ) -> Option<Position> {
        let block = panel("");
        let inner = block.inner(area);
        frame.render_widget(block, area);
        if inner.width == 0 || inner.height == 0 {
            return None;
        }

        let text_x = inner.x + COMPOSER_GUTTER;
        let text_width = Self::text_width(inner.width);

        let prompt_style = Style::default()
            .fg(config.palette.info)
            .add_modifier(Modifier::BOLD);

        let text_style = Style::default().fg(config.palette.text);
        // The leading slash token is only painted as a command once it matches
        // (or is still a prefix of) a known command; a token that matches nothing
        // gets the danger color so an invalid command never wears the
        // valid-command highlight (bc#4838).
        let slash_style = if slash_command_known {
            Style::default()
                .fg(config.palette.accent)
                .add_modifier(Modifier::BOLD)
        } else {
            Style::default()
                .fg(config.palette.danger)
                .add_modifier(Modifier::BOLD)
        };

        // Attachment strip (mirrors the Swift `ImageAttachmentStrip`): a single
        // dim line pinned to the top interior row summarizing attached images.
        // It is rendered on its own so the editable text below can scroll under
        // it without the strip scrolling away. The text area is the interior
        // minus that row.
        let text_area = if self.images.is_empty() {
            inner
        } else {
            frame.render_widget(
                Paragraph::new(Line::from(Span::styled(
                    self.image_strip_label(),
                    dim_style_with(config.palette.subtle),
                ))),
                Rect { height: 1, ..inner },
            );
            Rect {
                y: inner.y + 1,
                height: inner.height.saturating_sub(1),
                ..inner
            }
        };

        let (cur_row, cur_col) = self.cursor();
        let mut caret_display_row = 0usize;
        let mut caret_display_col = 0usize;

        let mut display_lines: Vec<Line<'static>> = Vec::new();
        if self.is_empty() {
            display_lines.push(Line::from(vec![
                Span::styled("> ", prompt_style),
                Span::styled(
                    placeholder.to_string(),
                    dim_style_with(config.palette.subtle),
                ),
            ]));
        } else {
            // Hard-wrap each logical line to the interior text width so long
            // lines flow onto more rows instead of clipping at the right edge.
            // The caret is mapped from its logical char offset to the wrapped
            // row/column under the exact same wrapping, so navigation stays
            // aligned with what is drawn. The first display row of the whole
            // buffer gets the `> ` prompt gutter; every other (including wrapped
            // continuations) gets an aligned two-space gutter.
            let mut text_row = 0usize;
            for (row, line) in self.lines().iter().enumerate() {
                let rendered = if masked {
                    "*".repeat(line.chars().count())
                } else {
                    line.clone()
                };
                let chars: Vec<char> = rendered.chars().collect();
                let bounds = Self::wrap_char_bounds(&rendered, text_width);
                for (chunk_idx, &(start, end)) in bounds.iter().enumerate() {
                    let gutter = if text_row == 0 { "> " } else { "  " };
                    let body_spans = if masked {
                        vec![Span::styled(
                            chars[start..end].iter().collect::<String>(),
                            text_style,
                        )]
                    } else {
                        styled_input_chunk(&rendered, start, end, text_style, slash_style)
                    };
                    let mut spans = vec![Span::styled(gutter, prompt_style)];
                    spans.extend(body_spans);
                    display_lines.push(Line::from(spans));
                    if row == cur_row {
                        let is_last = chunk_idx + 1 == bounds.len();
                        let in_chunk = if is_last {
                            cur_col >= start && cur_col <= end
                        } else {
                            cur_col >= start && cur_col < end
                        };
                        if in_chunk {
                            caret_display_row = text_row;
                            caret_display_col = chars[start..cur_col.min(end)]
                                .iter()
                                .map(|ch| UnicodeWidthChar::width(*ch).unwrap_or(0))
                                .sum();
                        }
                    }
                    text_row += 1;
                }
            }
        }

        // Scroll the text rows so the caret stays visible once the wrapped
        // content exceeds the box height (the box itself is capped by the app's
        // `composer_height`). Only whole rows above the caret are scrolled off.
        let visible_rows = usize::from(text_area.height).max(1);
        let scroll_y = caret_display_row.saturating_sub(visible_rows - 1);
        frame.render_widget(
            Paragraph::new(display_lines).scroll((u16::try_from(scroll_y).unwrap_or(u16::MAX), 0)),
            text_area,
        );

        // Cursor: gutter offset + rendered display cells before the caret,
        // adjusted for the applied scroll. The edit model still uses char
        // offsets for movement/splicing.
        let visible_row = caret_display_row.saturating_sub(scroll_y);
        let cursor_x = text_x
            .saturating_add(u16::try_from(caret_display_col).unwrap_or(u16::MAX))
            .min(inner.x + inner.width - 1);
        let cursor_y = text_area
            .y
            .saturating_add(u16::try_from(visible_row).unwrap_or(u16::MAX))
            .min(inner.y + inner.height - 1);
        let pos = Position::new(cursor_x, cursor_y);
        frame.set_cursor_position(pos);
        Some(pos)
    }
}

#[cfg(test)]
mod tests;
