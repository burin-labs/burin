//! Fenced/indented code-block emission. A buffered block body becomes one
//! numbered row per source line, syntax-highlighted when the fence names a
//! language `syntect` knows, otherwise the dim `code_style` fallback.

use ratatui::style::Modifier;
use ratatui::text::{Line, Span};

use crate::gutter::{expand_tabs, expand_tabs_in_spans, LineNumberGutter};

use super::highlight::highlight_code;
use super::style::{code_style, dim_chrome};
use super::Renderer;

/// Emit a buffered code-block body, one numbered row per source line. A trailing
/// newline does not produce a spurious empty line. When `lang` names a syntax
/// `syntect` knows, the body is syntax-highlighted; unknown languages, missing
/// `lang`, or any highlight failure fall back to the dim `code_style`.
pub(super) fn emit_code_block(r: &mut Renderer, lang: Option<&str>, body: &str) {
    let trimmed = body.strip_suffix('\n').unwrap_or(body);
    let source_line_count = trimmed.split('\n').count();
    let gutter = LineNumberGutter::for_line_count(source_line_count);

    if let Some(lang) = lang {
        let mut spans = r.block_prefix();
        spans.push(gutter.span(None, dim_chrome()));
        let label = if lang.eq_ignore_ascii_case("mermaid") {
            burin_tui_util::localization::translate("Mermaid diagram source (terminal fallback)")
        } else {
            lang
        };
        spans.push(Span::styled(
            label.to_string(),
            dim_chrome().add_modifier(Modifier::ITALIC),
        ));
        r.lines.push(Line::from(spans));
    }

    // Try highlighting; on any miss/failure fall through to the plain renderer.
    let highlighted = lang.and_then(|l| highlight_code(l, trimmed));

    match highlighted {
        Some(rows) => {
            for (index, spans_for_line) in rows.into_iter().enumerate() {
                let mut spans = r.block_prefix();
                spans.push(gutter.span(Some(index + 1), dim_chrome()));
                spans.extend(expand_tabs_in_spans(spans_for_line));
                r.lines.push(Line::from(spans));
            }
        }
        None => {
            for (index, raw_line) in trimmed.split('\n').enumerate() {
                let mut spans = r.block_prefix();
                spans.push(gutter.span(Some(index + 1), dim_chrome()));
                spans.push(Span::styled(expand_tabs(raw_line), code_style()));
                r.lines.push(Line::from(spans));
            }
        }
    }
}
