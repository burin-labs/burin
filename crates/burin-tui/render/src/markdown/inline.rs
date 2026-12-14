//! Inline-run post-processing: recording a link's display-column range so the
//! render path can paint OSC-8 into cell symbols after the label is laid out.
//!
//! OSC-8 must not travel as span content — ratatui 0.30 strips control
//! characters from [`Span`]s. See [`crate::hyperlink`].

use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

use crate::hyperlink::TextHyperlink;

/// Display-column range (within `pending`, before any block prefix) of the
/// spans that belong to an open link. Resolved onto a [`TextHyperlink`] when
/// the enclosing line is flushed.
#[derive(Clone, Debug)]
pub(super) struct PendingLink {
    pub url: String,
    pub start_col: usize,
    pub end_col: usize,
}

/// Record the display-column range of `pending[start..]` as a pending link.
///
/// `start` is the index recorded at `Tag::Link`, so `pending[start..]` is
/// exactly this link's span run. Measuring by index (rather than inferring the
/// run by color) keeps links intact when their text contains inline code or
/// sits inside a heading — both of which broke the old fg-heuristic.
pub(super) fn record_pending_link(
    pending: &[Span<'static>],
    url: &str,
    start: usize,
) -> Option<PendingLink> {
    if start >= pending.len() {
        return None; // empty link text — nothing to paint
    }
    let start_col = pending[..start]
        .iter()
        .map(|span| span.content.width())
        .sum();
    let end_col = start_col
        + pending[start..]
            .iter()
            .map(|span| span.content.width())
            .sum::<usize>();
    if start_col >= end_col {
        return None;
    }
    Some(PendingLink {
        url: url.to_string(),
        start_col,
        end_col,
    })
}

/// Lift pending links onto a flushed line by adding the block-prefix width and
/// the resolved line index.
pub(super) fn resolve_pending_links(
    pending: &[PendingLink],
    line: usize,
    prefix_width: usize,
) -> Vec<TextHyperlink> {
    pending
        .iter()
        .map(|link| TextHyperlink {
            url: link.url.clone(),
            line,
            start_col: prefix_width + link.start_col,
            end_col: prefix_width + link.end_col,
        })
        .collect()
}
