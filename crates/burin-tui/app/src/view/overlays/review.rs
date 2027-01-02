//! Post-turn edit review overlay and semantic changeset presentation.

use ratatui::text::{Line, Span};
use ratatui::widgets::{Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_protocol::ReviewChangeset;
use burin_tui_render::{render_review, RenderConfig};
use burin_tui_widgets::{dim_style_with, panel};

use super::super::ViewModel;

/// `/review` (#2218): the post-turn edit review pane. The two-pane body
/// (file list + per-hunk diff) is the pure `burin_tui_render::render_review`
/// surface over the app's [`crate::core::ReviewPane`]; this wrapper adds the
/// outer panel, the empty state, and the key-hint footer the keyboard
/// resolver's review branch mirrors.
pub(in crate::view) fn draw_review_overlay(
    frame: &mut Frame,
    area: ratatui::layout::Rect,
    model: &ViewModel,
    config: &RenderConfig,
) {
    let review = &model.overlay_data.review;
    let block = panel(burin_tui_util::localization::translate(
        "Review, agent edits this turn",
    ));
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let notes: Vec<Line> = review.notes().into_iter().map(Line::from).collect();
    if review.staged_file_count() == 0 {
        let mut lines = notes;
        if lines.is_empty() {
            lines.push(Line::from(burin_tui_util::localization::translate(
                "No agent edits are staged for review this turn.",
            )));
        }
        lines.extend([
            Line::from(Span::styled(
                burin_tui_util::localization::translate(
                    "The review covers changes made since this chat was opened.",
                ),
                dim_style_with(config.palette.subtle),
            )),
            Line::from(""),
            Line::from(Span::styled(
                burin_tui_util::localization::translate("Press Esc to close."),
                dim_style_with(config.palette.subtle),
            )),
        ]);
        frame.render_widget(Paragraph::new(lines).wrap(Wrap { trim: true }), inner);
        return;
    }

    let note_rows: usize = notes
        .iter()
        .map(|note| note.width().div_ceil(usize::from(inner.width.max(1))))
        .sum();
    // The list and the diff come first when many files are only named.
    let note_rows = note_rows.min(usize::from(inner.height) / 3) as u16;
    let footer_height = note_rows + 1 + u16::from(review.run_checkpoint_id().is_some());
    let changeset_lines = review
        .changeset()
        .map(|summary| review_changeset_lines(summary, config));
    let constraints = if let Some(lines) = &changeset_lines {
        vec![
            ratatui::layout::Constraint::Length(lines.len().saturating_add(2) as u16),
            ratatui::layout::Constraint::Min(1),
            ratatui::layout::Constraint::Length(footer_height),
        ]
    } else {
        vec![
            ratatui::layout::Constraint::Min(1),
            ratatui::layout::Constraint::Length(footer_height),
        ]
    };
    let chunks = ratatui::layout::Layout::vertical(constraints).split(inner);
    let (review_index, footer_index) = if let Some(lines) = changeset_lines {
        frame.render_widget(
            Paragraph::new(lines)
                .block(panel(burin_tui_util::localization::translate("Changeset")))
                .wrap(Wrap { trim: true }),
            chunks[0],
        );
        (1, 2)
    } else {
        (0, 1)
    };
    render_review(
        frame,
        chunks[review_index],
        &review.store,
        &review.diffs,
        &review.view,
        config,
    );
    let mut footer_lines = vec![Line::from(Span::styled(
            burin_tui_util::localization::translate("\u{2190}/\u{2192} file, \u{2191}/\u{2193} hunk, Space mark, s structural, Enter apply, Esc"),
            dim_style_with(config.palette.subtle),
        ))];
    if let Some(checkpoint_id) = review.run_checkpoint_id() {
        footer_lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!(
                "Revert entire run: /checkpoint revert {checkpoint_id}",
                checkpoint_id = checkpoint_id
            ),
            dim_style_with(config.palette.subtle),
        )));
    }
    footer_lines.extend(notes);
    frame.render_widget(
        Paragraph::new(footer_lines).wrap(Wrap { trim: true }),
        chunks[footer_index],
    );
}

fn review_changeset_lines(summary: &ReviewChangeset, config: &RenderConfig) -> Vec<Line<'static>> {
    let counts = &summary.counts;
    let semantic = counts.symbols_added
        + counts.symbols_removed
        + counts.symbols_moved
        + counts.symbols_renamed
        + counts.signatures_changed;
    let headline = if semantic == 0 {
        burin_tui_util::localized_format!(
            "No symbol-level behavior changes; reshaped files: {count}",
            count = counts.files_reshaped_only,
        )
    } else {
        burin_tui_util::localized_format!(
            "Changed signatures: {signatures} ({exported} public/exported), +{added} −{removed}, renamed: {renamed}, moved: {moved}",
            signatures = counts.signatures_changed,
            exported = counts.exported_signatures_changed,
            added = counts.symbols_added,
            removed = counts.symbols_removed,
            renamed = counts.symbols_renamed,
            moved = counts.symbols_moved,
        )
    };
    let mut lines = vec![Line::from(headline)];
    lines.push(Line::from(Span::styled(
        burin_tui_util::localized_format!(
            "{} structural, {} reshaped-only{}",
            counts.files_structural,
            counts.files_reshaped_only,
            if counts.files_degraded > 0 {
                burin_tui_util::localized_format!(
                    ", degraded: {count}",
                    count = counts.files_degraded
                )
            } else {
                String::new()
            }
        ),
        dim_style_with(config.palette.subtle),
    )));
    for change in summary.changes.iter().take(4) {
        let before = change.before.as_ref();
        let after = change.after.as_ref();
        let label = match change.kind.as_str() {
            "renamed" => burin_tui_util::localized_format!(
                "renamed {} → {}",
                before.map(|symbol| symbol.name.as_str()).unwrap_or("?"),
                after.map(|symbol| symbol.name.as_str()).unwrap_or("?")
            ),
            "signature_changed" => burin_tui_util::localized_format!(
                "signature changed: {} {}",
                after.map(|symbol| symbol.kind.as_str()).unwrap_or("symbol"),
                after.map(|symbol| symbol.name.as_str()).unwrap_or("?")
            ),
            "moved" => burin_tui_util::localized_format!(
                "moved {}",
                after.map(|symbol| symbol.name.as_str()).unwrap_or("?")
            ),
            "added" => burin_tui_util::localized_format!(
                "added {} {}",
                after.map(|symbol| symbol.kind.as_str()).unwrap_or("symbol"),
                after.map(|symbol| symbol.name.as_str()).unwrap_or("?")
            ),
            "removed" => burin_tui_util::localized_format!(
                "removed {} {}",
                before
                    .map(|symbol| symbol.kind.as_str())
                    .unwrap_or("symbol"),
                before.map(|symbol| symbol.name.as_str()).unwrap_or("?")
            ),
            other => other.replace('_', " "),
        };
        lines.push(Line::from(format!("• {label}")));
    }
    let candidate_count: usize = summary
        .candidate_callers
        .iter()
        .map(|entry| entry.callers.len())
        .sum();
    if candidate_count > 0 {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!(
                "Candidate callers: {candidate_count} (name-matched CALLS heuristic)",
                candidate_count = candidate_count
            ),
            dim_style_with(config.palette.subtle),
        )));
        let mut shown = 0usize;
        for candidate in &summary.candidate_callers {
            for caller in candidate.callers.iter().take(3usize.saturating_sub(shown)) {
                lines.push(Line::from(Span::styled(
                    format!(
                        "↳ {} → {}:{} {}",
                        candidate.symbol_name, caller.path, caller.line, caller.signature
                    ),
                    dim_style_with(config.palette.subtle),
                )));
                shown += 1;
            }
            if shown == 3 {
                break;
            }
        }
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn changeset_header_names_symbols_and_labels_callers_as_heuristic() {
        let summary: ReviewChangeset = serde_json::from_value(serde_json::json!({
            "schema": "harn.review_changeset.v1",
            "status": "complete",
            "changes": [{
                "kind": "signature_changed",
                "after": {
                    "name": "greet",
                    "kind": "function",
                    "path": "src/lib.rs",
                    "line": 1,
                    "signature": "fn greet(name: &str, loud: bool)",
                    "exported": true
                }
            }],
            "candidate_callers": [{
                "symbol_name": "greet",
                "relation": "CALLS",
                "match_kind": "name_matched_call",
                "precision": "heuristic",
                "callers": [{
                    "path": "src/main.rs",
                    "line": 3,
                    "signature": "greet(…)"
                }]
            }],
            "counts": {
                "files_structural": 1,
                "files_reshaped_only": 0,
                "files_unchanged": 0,
                "files_degraded": 1,
                "symbols_added": 0,
                "symbols_removed": 0,
                "symbols_moved": 0,
                "symbols_renamed": 0,
                "signatures_changed": 1,
                "exported_signatures_changed": 1
            }
        }))
        .expect("typed changeset");

        let rendered = review_changeset_lines(&summary, &RenderConfig::default())
            .iter()
            .map(|line| {
                line.spans
                    .iter()
                    .map(|span| span.content.as_ref())
                    .collect::<String>()
            })
            .collect::<Vec<_>>()
            .join("\n");
        assert!(rendered.contains("signature changed: function greet"));
        assert!(rendered.contains(", degraded: 1"));
        assert!(rendered.contains("Candidate callers: 1 (name-matched CALLS heuristic)"));
        assert!(rendered.contains("greet → src/main.rs:3 greet(…)"));
    }
}
