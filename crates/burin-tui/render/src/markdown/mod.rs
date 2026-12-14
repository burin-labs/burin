//! Markdown -> ratatui [`Text`] rendering (`#1375`, part of epic `#1364`).
//!
//! A pure, allocation-only function: feed it a markdown string, get back an
//! owned [`MarkdownDocument`] (text plus hyperlink ranges) you can drop into a
//! `Paragraph` and paint with [`crate::hyperlink`]. No I/O, no harn dependency,
//! no panics on weird input.
//!
//! Parsing is `pulldown-cmark` in event-stream mode. We walk the events and
//! fold inline runs into [`Span`]s, block structure into [`Line`]s. Styling is
//! intentionally simple: a handful of colors/modifiers chosen to read well on a
//! dark terminal.
//!
//! Syntax highlighting (`#1375`): fenced code blocks are highlighted by
//! language through `syntect` (pure-Rust, `fancy-regex` engine — no C
//! toolchain), mapping highlight spans onto ratatui fg colors. Unknown
//! languages and any highlight failure fall back to the dim gutter rendering.
//!
//! GFM tables (`#1375`): pipe tables are parsed (`ENABLE_TABLES`) and laid out
//! as an aligned, box-drawn grid with a header separator, respecting per-column
//! `Left`/`Center`/`Right` alignment. Cells are truncated to a per-column width
//! budget derived from the panel width so the table never overflows.
//!
//! Deferred (kept out to stay light): footnotes, math, and raw HTML rendering
//! degrade to plain text. We enable GFM strikethrough + tables; other GFM
//! extensions pass through as plain text.
//!
//! The renderer is split across focused submodules: [`style`] (palette-derived
//! styles and heading styling), [`highlight`] (syntect code-block coloring),
//! [`blocks`] (code-block emission), [`tables`] (GFM table layout), and
//! [`inline`] (hyperlink range recording). This module owns the [`Renderer`]
//! state and the public [`markdown_to_document`] event walk.
//!
//! OSC-8 hyperlinks are recorded as [`TextHyperlink`] ranges, not embedded in
//! span content — ratatui 0.30 strips control characters from spans.

mod blocks;
mod highlight;
mod inline;
mod style;
mod tables;

use pulldown_cmark::{CodeBlockKind, Event, HeadingLevel, Options, Parser, Tag, TagEnd};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use unicode_width::UnicodeWidthStr;

use blocks::emit_code_block;
use inline::{record_pending_link, resolve_pending_links, PendingLink};
use style::{heading_marker, heading_style, palette, GUTTER, INDENT_UNIT};
use tables::{emit_table, TableState};

use crate::hyperlink::TextHyperlink;

/// Owned markdown render result: styled lines plus hyperlink ranges that the
/// render path paints into cell symbols via [`crate::hyperlink`].
#[derive(Clone, Debug, Default)]
pub struct MarkdownDocument {
    pub text: Text<'static>,
    pub links: Vec<TextHyperlink>,
}

/// One enclosing list context: ordered lists track the next item number.
#[derive(Clone, Copy)]
enum ListKind {
    Unordered,
    Ordered(u64),
}

/// Mutable rendering state threaded through the event walk.
struct Renderer {
    /// Completed lines, in order.
    lines: Vec<Line<'static>>,
    /// Spans accumulating into the current (not-yet-flushed) line.
    pending: Vec<Span<'static>>,
    /// Inline style modifiers currently in effect (bold/italic/strike nesting).
    inline: Style,
    /// Stack of active lists (for indentation + ordered numbering).
    lists: Vec<ListKind>,
    /// Blockquote nesting depth.
    quote_depth: usize,
    /// When inside a link, its destination URL (for range recording).
    link_url: Option<String>,
    /// Index into `pending` where the current link's spans begin, so we record
    /// exactly that run at `TagEnd::Link` rather than guessing it by color.
    link_start: Option<usize>,
    /// Links closed on the current pending line; resolved at flush.
    pending_links: Vec<PendingLink>,
    /// Links resolved onto completed lines.
    links: Vec<TextHyperlink>,
    /// Fence info string of the active code block (`Some` only inside a fenced
    /// block with a language), used to pick a `syntect` syntax at block end.
    code_lang: Option<String>,
    /// Accumulated body of the active code block. Buffered so the whole block
    /// is highlighted in one pass (syntect carries state across lines).
    code_buf: String,
    /// Per-table layout: column alignments and the rows collected so far.
    table: Option<TableState>,
}

impl Renderer {
    fn new() -> Self {
        Self {
            lines: Vec::new(),
            pending: Vec::new(),
            inline: Style::default(),
            lists: Vec::new(),
            quote_depth: 0,
            link_url: None,
            link_start: None,
            pending_links: Vec::new(),
            links: Vec::new(),
            code_lang: None,
            code_buf: String::new(),
            table: None,
        }
    }

    /// Indentation prefix for the current block nesting (lists + quotes).
    fn block_prefix(&self) -> Vec<Span<'static>> {
        let mut spans = Vec::new();
        // List indentation: indent by (depth - 1) so the outermost list sits at
        // the left margin and nested items step in.
        let list_indent = self.lists.len().saturating_sub(1);
        if list_indent > 0 {
            spans.push(Span::raw(INDENT_UNIT.repeat(list_indent)));
        }
        // Blockquote gutter: one `│ ` per level, styled dim (palette `subtle`).
        for _ in 0..self.quote_depth {
            spans.push(Span::styled(GUTTER, Style::default().fg(palette().subtle)));
        }
        spans
    }

    /// Push inline text using the currently-active inline style.
    fn push_text(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        self.pending
            .push(Span::styled(text.to_string(), self.inline));
    }

    /// Push an inline code span (own style, ignores bold/italic nesting color
    /// but keeps any active modifiers like being inside a heading is handled by
    /// callers via `inline`).
    fn push_code(&mut self, text: &str) {
        self.pending
            .push(Span::styled(text.to_string(), style::code_style()));
    }

    /// Finish the current line: prepend the block prefix and move `pending`
    /// into `lines`. Always emits a line, even when empty (callers decide when
    /// to flush, so an explicit empty flush yields a blank line).
    fn flush_line(&mut self) {
        let prefix = self.block_prefix();
        let prefix_width = prefix.iter().map(|span| span.content.width()).sum();
        let line_idx = self.lines.len();
        self.links.extend(resolve_pending_links(
            &self.pending_links,
            line_idx,
            prefix_width,
        ));
        self.pending_links.clear();
        let mut spans = prefix;
        spans.append(&mut self.pending);
        self.lines.push(Line::from(spans));
    }

    /// Flush only if there is pending inline content; used between blocks so we
    /// don't emit a spurious trailing blank.
    fn flush_if_pending(&mut self) {
        if !self.pending.is_empty() {
            self.flush_line();
        }
    }

    /// Add a blank separator line, but never two in a row and never as the very
    /// first line.
    fn blank_line(&mut self) {
        let last_is_blank = self
            .lines
            .last()
            .map(|l| l.spans.iter().all(|s| s.content.trim().is_empty()))
            .unwrap_or(true);
        if !last_is_blank {
            self.lines.push(Line::default());
        }
    }
}

/// Render markdown `input` into styled text plus hyperlink ranges.
///
/// Pure and panic-free: unknown or malformed constructs degrade to plain text.
/// Callers that draw into a ratatui buffer should paint `links` with
/// [`crate::hyperlink::paint_text_hyperlinks`] after laying out `text`.
pub fn markdown_to_document(input: &str) -> MarkdownDocument {
    let mut options = Options::empty();
    // GFM strikethrough maps to a modifier; GFM pipe tables are laid out as an
    // aligned grid (see `emit_table`).
    options.insert(Options::ENABLE_STRIKETHROUGH);
    options.insert(Options::ENABLE_TABLES);

    let parser = Parser::new_ext(input, options);
    let mut r = Renderer::new();

    // Track the heading style so inline text inside a heading inherits it.
    let mut heading_level: Option<HeadingLevel> = None;
    // Track whether we're inside a fenced/indented code block.
    let mut in_code_block = false;

    for event in parser {
        match event {
            Event::Start(tag) => match tag {
                Tag::Paragraph => {
                    r.blank_line();
                }
                Tag::Heading { level, .. } => {
                    r.blank_line();
                    heading_level = Some(level);
                    r.inline = heading_style(level);
                    r.pending
                        .push(Span::styled(heading_marker(level), heading_style(level)));
                }
                Tag::BlockQuote(_) => {
                    r.flush_if_pending();
                    r.blank_line();
                    r.quote_depth += 1;
                }
                Tag::CodeBlock(kind) => {
                    r.flush_if_pending();
                    r.blank_line();
                    in_code_block = true;
                    r.code_buf.clear();
                    r.code_lang = None;
                    // Remember the fence language so the body can be syntax-highlighted
                    // and the header can share the final line-number gutter width.
                    if let CodeBlockKind::Fenced(lang) = kind {
                        let lang = lang.trim();
                        if !lang.is_empty() {
                            r.code_lang = Some(lang.to_string());
                        }
                    }
                }
                Tag::List(start) => {
                    r.flush_if_pending();
                    // A top-level list gets a leading blank; nested lists don't.
                    if r.lists.is_empty() {
                        r.blank_line();
                    }
                    match start {
                        Some(n) => r.lists.push(ListKind::Ordered(n)),
                        None => r.lists.push(ListKind::Unordered),
                    }
                }
                Tag::Item => {
                    r.flush_if_pending();
                    // Marker depends on the enclosing list kind.
                    let marker = match r.lists.last_mut() {
                        Some(ListKind::Ordered(n)) => {
                            let m = format!("{n}. ");
                            *n += 1;
                            m
                        }
                        Some(ListKind::Unordered) => "\u{2022} ".to_string(),
                        None => "\u{2022} ".to_string(),
                    };
                    r.pending
                        .push(Span::styled(marker, Style::default().fg(palette().warning)));
                }
                Tag::Emphasis => r.inline = r.inline.add_modifier(Modifier::ITALIC),
                Tag::Strong => r.inline = r.inline.add_modifier(Modifier::BOLD),
                Tag::Strikethrough => r.inline = r.inline.add_modifier(Modifier::CROSSED_OUT),
                Tag::Link { dest_url, .. } => {
                    r.inline = r
                        .inline
                        .fg(palette().info)
                        .add_modifier(Modifier::UNDERLINED);
                    r.link_url = Some(dest_url.to_string());
                    r.link_start = Some(r.pending.len());
                }
                Tag::Image { dest_url, .. } => {
                    // Render images as their alt text (collected from inner
                    // Text events) prefixed with a marker; keep the URL noted.
                    r.push_text("\u{1f5bc} ");
                    r.link_url = Some(dest_url.to_string());
                }
                Tag::Table(alignments) => {
                    r.flush_if_pending();
                    r.blank_line();
                    r.table = Some(TableState::new(alignments));
                }
                Tag::TableHead => {
                    if let Some(t) = r.table.as_mut() {
                        t.in_header = true;
                        t.current.clear();
                    }
                }
                Tag::TableRow => {
                    if let Some(t) = r.table.as_mut() {
                        t.current.clear();
                    }
                }
                Tag::TableCell => {
                    if let Some(t) = r.table.as_mut() {
                        t.cell.clear();
                    }
                }
                // Constructs we don't specially render: let their inner Text
                // events flow through as plain inline text.
                _ => {}
            },
            Event::End(end) => match end {
                TagEnd::Paragraph => {
                    r.flush_if_pending();
                }
                TagEnd::Heading(_) => {
                    r.flush_if_pending();
                    heading_level = None;
                    r.inline = Style::default();
                }
                TagEnd::BlockQuote(_) => {
                    r.flush_if_pending();
                    r.quote_depth = r.quote_depth.saturating_sub(1);
                }
                TagEnd::CodeBlock => {
                    r.flush_if_pending();
                    in_code_block = false;
                    let body = std::mem::take(&mut r.code_buf);
                    let lang = r.code_lang.take();
                    emit_code_block(&mut r, lang.as_deref(), &body);
                }
                TagEnd::List(_) => {
                    r.flush_if_pending();
                    r.lists.pop();
                }
                TagEnd::Item => {
                    r.flush_if_pending();
                }
                TagEnd::Emphasis => r.inline = r.inline.remove_modifier(Modifier::ITALIC),
                TagEnd::Strong => r.inline = r.inline.remove_modifier(Modifier::BOLD),
                TagEnd::Strikethrough => r.inline = r.inline.remove_modifier(Modifier::CROSSED_OUT),
                TagEnd::Link => {
                    // Record the display-column range of spans pushed since
                    // `Tag::Link`. OSC-8 is painted into cell symbols later —
                    // span content must stay free of control characters on
                    // ratatui 0.30+.
                    if let Some(url) = r.link_url.take() {
                        let start = r.link_start.unwrap_or(0);
                        if let Some(link) = record_pending_link(&r.pending, &url, start) {
                            r.pending_links.push(link);
                        }
                    }
                    r.link_start = None;
                    // Restore inherited (heading or default) inline style.
                    r.inline = heading_level.map(heading_style).unwrap_or_default();
                }
                TagEnd::Image => {
                    r.link_url = None;
                }
                TagEnd::TableCell => {
                    if let Some(t) = r.table.as_mut() {
                        // Collapse internal whitespace/newlines so a cell stays
                        // one line in the grid.
                        let cell = t.cell.split_whitespace().collect::<Vec<_>>().join(" ");
                        t.current.push(cell);
                        t.cell.clear();
                    }
                }
                TagEnd::TableHead => {
                    if let Some(t) = r.table.as_mut() {
                        t.header = std::mem::take(&mut t.current);
                        t.in_header = false;
                    }
                }
                TagEnd::TableRow => {
                    if let Some(t) = r.table.as_mut() {
                        if !t.in_header {
                            let row = std::mem::take(&mut t.current);
                            t.rows.push(row);
                        }
                    }
                }
                TagEnd::Table => {
                    if let Some(table) = r.table.take() {
                        emit_table(&mut r, &table);
                    }
                }
                _ => {}
            },
            Event::Text(text) => {
                if in_code_block {
                    // Buffer the body so the whole block is highlighted in one
                    // pass at `TagEnd::CodeBlock` (syntect threads parser state
                    // across lines; per-event highlighting would lose it).
                    r.code_buf.push_str(&text);
                } else if let Some(table) = r.table.as_mut() {
                    // Inside a table cell: fold inline text into the cell buffer
                    // as plain text (cells are laid out as a fixed-width grid,
                    // so inline styling can't survive the alignment pass).
                    table.cell.push_str(&text);
                } else {
                    r.push_text(&text);
                }
            }
            Event::Code(text) => {
                if let Some(table) = r.table.as_mut() {
                    table.cell.push_str(&text);
                } else {
                    r.push_code(&text);
                }
            }
            Event::Html(text) | Event::InlineHtml(text) => {
                // Render raw HTML as dim literal text rather than interpreting.
                r.pending.push(Span::styled(
                    text.replace('\n', " "),
                    Style::default().fg(palette().subtle),
                ));
            }
            Event::SoftBreak => {
                // Soft breaks join with a space within a paragraph.
                r.push_text(" ");
            }
            Event::HardBreak => {
                r.flush_line();
            }
            Event::Rule => {
                r.flush_if_pending();
                r.blank_line();
                r.lines.push(Line::from(Span::styled(
                    "\u{2500}".repeat(40),
                    Style::default().fg(palette().subtle),
                )));
            }
            Event::TaskListMarker(checked) => {
                let mark = if checked { "[x] " } else { "[ ] " };
                r.pending
                    .push(Span::styled(mark, Style::default().fg(palette().warning)));
            }
            // Math/footnote refs: render their label verbatim as plain text.
            Event::InlineMath(t) | Event::DisplayMath(t) => r.push_text(&t),
            Event::FootnoteReference(label) => {
                r.push_text(&format!("[^{label}]"));
            }
        }
    }

    // Flush any trailing inline content (e.g. input without a trailing newline).
    r.flush_if_pending();

    // Drop a single trailing blank line if present. Links on a dropped blank
    // line cannot exist (flush already resolved them onto non-blank lines).
    if let Some(last) = r.lines.last() {
        if last.spans.iter().all(|s| s.content.trim().is_empty()) {
            r.lines.pop();
        }
    }

    MarkdownDocument {
        text: Text::from(r.lines),
        links: r.links,
    }
}

/// Render markdown `input` into an owned [`Text`], discarding hyperlink ranges.
///
/// Prefer [`markdown_to_document`] when the result will be drawn into a TUI
/// buffer — without the ranges, OSC-8 hyperlinks cannot be painted.
pub fn markdown_to_text(input: &str) -> Text<'static> {
    markdown_to_document(input).text
}

#[cfg(test)]
mod tests {
    use super::tables::MAX_COL_WIDTH;
    use super::*;
    use crate::gutter::{display_width, LineNumberGutter};
    use ratatui::style::Color;
    // The shared leaf `TestBackend` snapshot helper (#1421); aliased to keep the
    // existing call sites unchanged.
    use crate::hyperlink::paint_text_hyperlinks;
    use burin_tui_util::test_backend::terminal as test_terminal;
    use proptest::prelude::*;
    use ratatui::backend::TestBackend;
    use ratatui::widgets::{Paragraph, Widget};
    use ratatui::Terminal;

    /// Render a markdown document into a TestBackend, painting OSC-8 onto the
    /// cells that display each recorded hyperlink.
    fn render_document(doc: MarkdownDocument, width: u16, height: u16) -> Terminal<TestBackend> {
        let mut term = test_terminal(width, height);
        term.draw(|frame| {
            let area = frame.area();
            Paragraph::new(doc.text.clone()).render(area, frame.buffer_mut());
            paint_text_hyperlinks(
                frame.buffer_mut(),
                area,
                &doc.text,
                &doc.links,
                0..doc.text.lines.len(),
            );
        })
        .expect("draw markdown document into TestBackend");
        term
    }

    fn render_to_backend(text: Text<'static>, width: u16, height: u16) -> Terminal<TestBackend> {
        burin_tui_util::test_backend::render_text(text, width, height)
    }

    const SAMPLE: &str = r#"# Burin markdown

## Inline styles

A paragraph with **bold**, *italic*, ~~strike~~ and `code` words.

- first bullet
- second bullet
  - nested bullet

1. step one
2. step two

```rust
fn main() {
    println!("hi");
}
```

> a quoted line
> spanning two source lines

See the [Burin site](https://burincode.com) for more.

---

Done."#;

    #[test]
    fn does_not_panic_on_empty() {
        let text = markdown_to_text("");
        assert!(text.lines.is_empty());
    }

    #[test]
    fn does_not_panic_on_unterminated_constructs() {
        // Unbalanced emphasis, dangling fence, stray brackets — must not panic.
        let weird = "**bold without close\n```\nunterminated code\n[broken](";
        let _ = markdown_to_text(weird);
    }

    #[test]
    fn heading_carries_level_marker() {
        let text = markdown_to_text("# Title");
        let first = &text.lines[0];
        let joined: String = first.spans.iter().map(|s| s.content.as_ref()).collect();
        assert_eq!(joined, "# Title");
    }

    #[test]
    fn inline_code_uses_code_style() {
        let text = markdown_to_text("a `snippet` here");
        let code_span = text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            .find(|s| s.content.as_ref() == "snippet")
            .expect("code span present");
        assert_eq!(code_span.style.fg, Some(palette().code));
    }

    #[test]
    fn bold_sets_bold_modifier() {
        let text = markdown_to_text("**loud**");
        let span = text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            .find(|s| s.content.as_ref() == "loud")
            .expect("bold span present");
        assert!(span.style.add_modifier.contains(Modifier::BOLD));
    }

    #[test]
    fn ordered_list_numbers_increment() {
        let text = markdown_to_text("1. one\n2. two\n3. three");
        let markers: Vec<&str> = text
            .lines
            .iter()
            .filter_map(|l| l.spans.first())
            .map(|s| s.content.as_ref())
            .collect();
        assert_eq!(markers, vec!["1. ", "2. ", "3. "]);
    }

    #[test]
    fn nested_list_is_indented() {
        let text = markdown_to_text("- outer\n  - inner");
        // The inner item's first span should be the indent unit.
        let inner = text
            .lines
            .iter()
            .find(|l| l.spans.iter().any(|s| s.content.as_ref() == "inner"))
            .expect("inner item present");
        assert_eq!(inner.spans[0].content.as_ref(), INDENT_UNIT);
    }

    #[test]
    fn blockquote_has_gutter() {
        let text = markdown_to_text("> quoted");
        let line = &text.lines[0];
        assert_eq!(line.spans[0].content.as_ref(), "\u{2502} ");
    }

    #[test]
    fn code_block_lines_get_numbered_gutter() {
        let text = markdown_to_text("```\nlet x = 1;\nlet y = 2;\n```");
        let gutter = LineNumberGutter::for_line_count(2);
        assert_eq!(
            text.lines[0].spans[0].content.as_ref(),
            gutter.format(Some(1))
        );
        assert_eq!(
            text.lines[1].spans[0].content.as_ref(),
            gutter.format(Some(2))
        );
    }

    #[test]
    fn code_block_gutter_aligns_adversarial_unicode() {
        let lines = [
            "ascii",
            "\u{754c}wide",
            "\u{2714}\u{fe0f} check",
            "\u{1f469}\u{200d}\u{1f4bb} pair",
            "\tindent",
            "a\tb",
            "e\u{301} acute",
        ];
        let md = format!("```\n{}\n```", lines.join("\n"));
        let gutter = LineNumberGutter::for_line_count(lines.len());
        let content_x = gutter.content_column() as u16;

        let text = markdown_to_text(&md);
        let terminal = render_to_backend(text, 48, lines.len() as u16);

        for (row, _) in lines.iter().enumerate() {
            assert_eq!(
                row_prefix(&terminal, row as u16, content_x),
                gutter.format(Some(row + 1)),
                "row {row} gutter shifted"
            );
        }
        assert_eq!(cell_symbol(&terminal, content_x, 1), "\u{754c}");
        assert_eq!(cell_symbol(&terminal, content_x, 2), "\u{2714}\u{fe0f}");
        assert_eq!(cell_symbol(&terminal, content_x + 4, 4), "i");
        assert_eq!(cell_symbol(&terminal, content_x + 4, 5), "b");
    }

    #[test]
    fn code_block_gutter_width_grows_past_four_digits() {
        let body = std::iter::repeat_n("x", 10_000)
            .collect::<Vec<_>>()
            .join("\n");
        let text = markdown_to_text(&format!("```\n{body}\n```"));
        let gutter = LineNumberGutter::for_line_count(10_000);
        let content_x = gutter.content_column() as u16;
        let top = render_text_with_scroll(text.clone(), 16, 2, 0);
        let bottom = render_text_with_scroll(text, 16, 2, 9_999);

        assert_eq!(row_prefix(&top, 0, content_x), gutter.format(Some(1)));
        assert_eq!(cell_symbol(&top, content_x, 0), "x");
        assert_eq!(
            row_prefix(&bottom, 0, content_x),
            gutter.format(Some(10_000))
        );
        assert_eq!(cell_symbol(&bottom, content_x, 0), "x");
    }

    #[test]
    fn link_records_range_without_span_escapes() {
        let doc = markdown_to_document("[home](https://example.com)");
        assert!(
            doc.links.iter().any(|l| l.url == "https://example.com"),
            "link range should be recorded"
        );
        let has_escape = doc
            .text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            .any(|s| s.content.contains('\u{1b}'));
        assert!(
            !has_escape,
            "span content must not carry OSC-8 control characters"
        );
    }

    #[test]
    fn link_with_inline_code_still_records_one_range() {
        // Range recording follows parser boundaries so mixed-style link text
        // still gets one OSC-8 envelope when painted.
        let doc = markdown_to_document("[run `harn test`](https://example.com)");
        assert_eq!(doc.links.len(), 1);
        assert_eq!(doc.links[0].url, "https://example.com");
        let joined: String = doc
            .text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            .map(|s| s.content.as_ref())
            .collect();
        assert!(joined.contains("run "));
        assert!(joined.contains("harn test"));
        assert!(!joined.contains('\u{1b}'));
    }

    #[test]
    fn link_inside_heading_still_records_range() {
        // Heading styling must not pull the heading marker into the link
        // range; only the parsed link text should be covered.
        let doc = markdown_to_document("##### [home](https://example.com)");
        assert_eq!(doc.links.len(), 1);
        assert_eq!(doc.links[0].url, "https://example.com");
        // Heading marker is "##### " (6 cols); link text "home" follows.
        assert_eq!(doc.links[0].start_col, 6);
        assert_eq!(doc.links[0].end_col, 10);
    }

    #[test]
    fn painted_link_cells_carry_osc8_and_keep_layout() {
        // Falsifier for the ratatui 0.30 span-stripping regression: after paint,
        // the first/last link cells must carry OSC-8, and trailing text must
        // still occupy the columns immediately after the label (escapes must
        // not consume visible width the way span-embedded OSC-8 did).
        let doc = markdown_to_document("See the [Burin site](https://burincode.com) for more.");
        let terminal = render_document(doc, 60, 1);
        let buf = terminal.backend().buffer();
        // "See the " = 8 cols; "Burin site" = 10 cols; then " for more."
        let first = buf[(8, 0)].symbol();
        let last = buf[(17, 0)].symbol();
        assert!(
            first.contains("\x1b]8;;https://burincode.com"),
            "opener missing from first link cell: {first:?}"
        );
        assert!(
            last.ends_with("\x1b]8;;\x1b\\"),
            "closer missing from last link cell: {last:?}"
        );
        assert_eq!(buf[(18, 0)].symbol(), " ");
        assert_eq!(buf[(19, 0)].symbol(), "f");
        assert_eq!(buf[(22, 0)].symbol(), " ");
        assert_eq!(buf[(23, 0)].symbol(), "m");
    }

    #[test]
    fn rule_renders_horizontal_line() {
        let text = markdown_to_text("above\n\n---\n\nbelow");
        let has_rule = text.lines.iter().any(|l| {
            l.spans
                .iter()
                .any(|s| s.content.starts_with("\u{2500}\u{2500}"))
        });
        assert!(has_rule);
    }

    #[test]
    fn snapshot_full_document() {
        let doc = markdown_to_document(SAMPLE);
        let terminal = render_document(doc, 60, 30);
        insta::assert_snapshot!(terminal.backend());
    }

    // ---- Syntax highlighting (#1375) ----

    #[test]
    fn rust_fence_gets_colored_spans() {
        // A `rust` fence must yield spans with distinct (non-uniform) RGB
        // foregrounds — proof syntect coloring ran rather than the flat dim
        // fallback.
        let text = markdown_to_text("```rust\nfn main() {}\n```");
        let code_spans: Vec<&Span<'_>> = text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            // Skip the dim gutter + the italic `rust` label.
            .filter(|s| !s.content.contains('\u{2502}') && s.content.as_ref() != "rust")
            .filter(|s| !s.content.trim().is_empty())
            .collect();
        assert!(!code_spans.is_empty(), "expected highlighted code spans");
        // Every code span carries an RGB fg (syntect themes are truecolor).
        assert!(code_spans
            .iter()
            .all(|s| matches!(s.style.fg, Some(Color::Rgb(_, _, _)))));
        // The keyword `fn` and the identifier `main` should differ in color,
        // demonstrating real tokenization rather than one flat color.
        let colors: std::collections::HashSet<_> =
            code_spans.iter().filter_map(|s| s.style.fg).collect();
        assert!(
            colors.len() > 1,
            "expected multiple token colors, got {colors:?}"
        );
    }

    #[test]
    fn unknown_language_falls_back_to_dim_code_style() {
        // An unknown fence language must render with the flat `code_style`
        // (Cyan) fallback, never RGB highlight spans.
        let text = markdown_to_text("```zzznotalang\nsome code line\n```");
        let body = text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            .find(|s| s.content.as_ref().contains("some code line"))
            .expect("fallback body span present");
        assert_eq!(body.style.fg, Some(palette().code));
    }

    #[test]
    fn unlabeled_fence_falls_back_to_dim_code_style() {
        // No language at all -> plain dim rendering, gutter preserved.
        let text = markdown_to_text("```\nplain block\n```");
        let body = text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            .find(|s| s.content.as_ref() == "plain block")
            .expect("plain body span present");
        assert_eq!(body.style.fg, Some(palette().code));
    }

    #[test]
    fn mermaid_fence_is_labeled_as_textual_terminal_fallback() {
        let text = markdown_to_text("```mermaid\ngraph TD; A-->B\n```");
        let rendered = text
            .lines
            .iter()
            .flat_map(|line| line.spans.iter())
            .map(|span| span.content.as_ref())
            .collect::<String>();
        assert!(rendered.contains("Mermaid diagram source (terminal fallback)"));
        assert!(rendered.contains("graph TD; A-->B"));
    }

    #[test]
    fn raw_html_is_literal_text_and_control_sequences_are_not_introduced() {
        let text = markdown_to_text("<script>alert('no')</script><b>literal</b>");
        let rendered = text
            .lines
            .iter()
            .flat_map(|line| line.spans.iter())
            .map(|span| span.content.as_ref())
            .collect::<String>();
        assert!(rendered.contains("<script>"));
        assert!(rendered.contains("<b>literal</b>"));
        assert!(!rendered.contains('\u{1b}'));
    }

    // ---- GFM tables (#1375) ----

    #[test]
    fn table_renders_aligned_grid() {
        let md = "\
| Name | Status |
| :--- | -----: |
| build | ok |
| test  | fail |";
        let text = markdown_to_text(md);
        let rows: Vec<String> = text
            .lines
            .iter()
            .map(|l| l.spans.iter().map(|s| s.content.as_ref()).collect())
            .collect();
        // Header cells present and column-padded to a shared width.
        assert!(rows
            .iter()
            .any(|r| r.contains("Name") && r.contains("Status")));
        // A separator row of box-drawing dashes with a column junction.
        assert!(
            rows.iter()
                .any(|r| r.contains('\u{253c}') && r.contains('\u{2500}')),
            "rows: {rows:?}"
        );
        // Right-aligned `Status` column: `ok` is padded on the LEFT to the
        // width of `Status` (6) -> "    ok".
        assert!(
            rows.iter().any(|r| r.contains("    ok")),
            "right-aligned cell padding missing in {rows:?}"
        );
        // Body values present.
        assert!(rows.iter().any(|r| r.contains("build")));
        assert!(rows.iter().any(|r| r.contains("fail")));
    }

    #[test]
    fn table_truncates_overlong_cell_with_ellipsis() {
        let long = "x".repeat(MAX_COL_WIDTH + 20);
        let md = format!("| Col |\n| --- |\n| {long} |");
        let text = markdown_to_text(&md);
        let has_ellipsis = text
            .lines
            .iter()
            .flat_map(|l| l.spans.iter())
            .any(|s| s.content.contains('\u{2026}'));
        assert!(has_ellipsis, "overlong cell should be truncated with …");
        // No rendered cell content exceeds the column cap (+ borders/padding is
        // fixed-width, so the cell text itself is capped at MAX_COL_WIDTH).
        for line in &text.lines {
            for span in &line.spans {
                if span.content.contains('x') {
                    assert!(display_width(&span.content) <= MAX_COL_WIDTH);
                }
            }
        }
    }

    #[test]
    fn snapshot_table() {
        let md = "\
Results:

| Lang | Build  | Notes            |
| :--- | :----: | ---------------: |
| rust | ok     | fast             |
| go   | ok     | needs gofmt      |
| ts   | failed | type error in ui |";
        let text = markdown_to_text(md);
        let terminal = render_to_backend(text, 60, 16);
        insta::assert_snapshot!(terminal.backend());
    }

    proptest! {
        #![proptest_config(ProptestConfig::with_cases(128))]

        #[test]
        fn code_gutter_never_overlaps_random_unicode_lines(lines in prop::collection::vec(unicode_line(), 1..32)) {
            let md = format!("```\n{}\n```", lines.join("\n"));
            let gutter = LineNumberGutter::for_line_count(lines.len());
            let content_x = gutter.content_column() as u16;
            let text = markdown_to_text(&md);
            let terminal = render_to_backend(text, 160, lines.len() as u16);

            for row in 0..lines.len() {
                prop_assert_eq!(
                    row_prefix(&terminal, row as u16, content_x),
                    gutter.format(Some(row + 1))
                );
            }
        }
    }

    fn unicode_line() -> impl Strategy<Value = String> {
        prop::collection::vec(
            prop_oneof![
                Just("a"),
                Just(" "),
                Just("\t"),
                Just("\u{754c}"),
                Just("\u{2714}\u{fe0f}"),
                Just("\u{1f469}\u{200d}\u{1f4bb}"),
                Just("e\u{301}"),
            ],
            0..20,
        )
        .prop_map(|pieces| pieces.concat())
    }

    fn row_prefix(terminal: &Terminal<TestBackend>, y: u16, width: u16) -> String {
        (0..width)
            .map(|x| cell_symbol(terminal, x, y))
            .collect::<Vec<_>>()
            .join("")
    }

    fn cell_symbol(terminal: &Terminal<TestBackend>, x: u16, y: u16) -> &str {
        terminal.backend().buffer()[(x, y)].symbol()
    }

    fn render_text_with_scroll(
        text: Text<'static>,
        width: u16,
        height: u16,
        scroll: u16,
    ) -> Terminal<TestBackend> {
        let mut terminal = Terminal::new(TestBackend::new(width, height)).unwrap();
        terminal
            .draw(|frame| {
                frame.render_widget(Paragraph::new(text).scroll((scroll, 0)), frame.area());
            })
            .unwrap();
        terminal
    }
}
