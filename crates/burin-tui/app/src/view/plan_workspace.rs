//! Collaborative plan workspace rendering. The canonical document and mutation
//! policy live in Harn; this module is only Burin's terminal projection.

use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_render::{markdown_to_text, RenderConfig};
use burin_tui_widgets::dim_style_with;

use crate::core::{PlanWorkspace, PlanWorkspaceTab};

pub(super) fn draw(
    frame: &mut Frame,
    area: Rect,
    workspace: &PlanWorkspace,
    config: &RenderConfig,
) {
    let outer = Block::default()
        .borders(Borders::ALL)
        .title(burin_tui_util::localization::translate(
            " Collaborative plan workspace ",
        ))
        .border_style(Style::default().fg(config.palette.accent));
    let inner = outer.inner(area);
    frame.render_widget(outer, area);
    let rows = Layout::vertical([
        Constraint::Length(2),
        Constraint::Length(1),
        Constraint::Min(4),
        Constraint::Length(2),
    ])
    .split(inner);

    draw_document_status(frame, rows[0], workspace, config);
    draw_tabs(frame, rows[1], workspace, config);
    match workspace.tab {
        PlanWorkspaceTab::Edit => {
            workspace.editor.render(
                frame,
                rows[2],
                burin_tui_util::localization::translate("Edit canonical plan Markdown…"),
                false,
                config,
            );
        }
        PlanWorkspaceTab::Preview => {
            let preview = markdown_to_text(&workspace.editor.text());
            frame.render_widget(
                Paragraph::new(preview)
                    .wrap(Wrap { trim: false })
                    .scroll((workspace.preview_scroll, 0)),
                rows[2],
            );
        }
        PlanWorkspaceTab::Comments => draw_comments(frame, rows[2], workspace, config),
    }
    draw_hints(frame, rows[3], workspace, config);
}

fn draw_document_status(
    frame: &mut Frame,
    area: Rect,
    workspace: &PlanWorkspace,
    config: &RenderConfig,
) {
    let revision = &workspace.document.current_revision.revision_id;
    let revision_short = revision.get(..revision.len().min(12)).unwrap_or(revision);
    let status = if workspace.remote_changed_while_editing {
        "remote revision changed, draft preserved"
    } else if workspace.dirty {
        "unsaved edits"
    } else {
        "canonical"
    };
    frame.render_widget(
        Paragraph::new(vec![
            Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("Document "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(&workspace.document.document_id),
                Span::styled(
                    burin_tui_util::localization::translate("  revision "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(revision_short),
            ]),
            Line::from(vec![
                Span::styled(
                    burin_tui_util::localization::translate("State "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(status),
                Span::styled(
                    burin_tui_util::localization::translate("  unresolved "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(workspace.document.unresolved_comments().count().to_string()),
                Span::styled(
                    burin_tui_util::localization::translate("  receipts "),
                    dim_style_with(config.palette.subtle),
                ),
                Span::raw(workspace.document.resolution_receipts.len().to_string()),
            ]),
        ]),
        area,
    );
}

fn draw_tabs(frame: &mut Frame, area: Rect, workspace: &PlanWorkspace, config: &RenderConfig) {
    let tabs = [
        PlanWorkspaceTab::Edit,
        PlanWorkspaceTab::Preview,
        PlanWorkspaceTab::Comments,
    ]
    .into_iter()
    .flat_map(|tab| {
        let style = if workspace.tab == tab {
            Style::default()
                .fg(config.palette.accent)
                .add_modifier(Modifier::BOLD | Modifier::UNDERLINED)
        } else {
            dim_style_with(config.palette.subtle)
        };
        [
            Span::styled(format!(" {} ", tab.label()), style),
            Span::raw("  "),
        ]
    })
    .collect::<Vec<_>>();
    frame.render_widget(Paragraph::new(Line::from(tabs)), area);
}

fn draw_comments(frame: &mut Frame, area: Rect, workspace: &PlanWorkspace, config: &RenderConfig) {
    if let Some(draft) = workspace.comment_draft.as_ref() {
        draft.render(
            frame,
            area,
            burin_tui_util::localization::translate("Comment anchored at the edit cursor…"),
            false,
            config,
        );
        return;
    }
    if workspace.comments().is_empty() {
        frame.render_widget(
            Paragraph::new(burin_tui_util::localization::translate(
                "No comments yet. Press c to add one at the edit cursor.",
            ))
            .style(dim_style_with(config.palette.subtle)),
            area,
        );
        return;
    }
    let mut lines = Vec::new();
    for (index, comment) in workspace.comments().iter().enumerate() {
        let selected = index == workspace.selected_comment;
        let marker = if selected { "▸" } else { " " };
        let state = crate::core::plan_workspace::comment_state_label(&comment.state);
        let anchor = crate::core::plan_workspace::anchor_label(&comment.anchor);
        let style = if selected {
            Style::default()
                .fg(config.palette.accent)
                .add_modifier(Modifier::BOLD)
        } else {
            Style::default()
        };
        lines.push(Line::from(vec![
            Span::styled(format!("{marker} {} ", comment.comment_id), style),
            Span::styled(format!("[{state}]"), dim_style_with(config.palette.subtle)),
            Span::styled(format!(", {anchor}"), dim_style_with(config.palette.subtle)),
        ]));
        lines.push(Line::from(format!("  {}", comment.body)));
        for receipt in workspace
            .document
            .resolution_receipts
            .iter()
            .filter(|receipt| receipt.comment_id == comment.comment_id)
        {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localized_format!(
                    "  receipt {}: {} → {} (run {})",
                    receipt.receipt_id,
                    receipt.input_revision_id,
                    receipt.output_revision_id,
                    receipt.agent_run_id
                ),
                dim_style_with(config.palette.subtle),
            )));
        }
        lines.push(Line::default());
    }
    frame.render_widget(Paragraph::new(lines).wrap(Wrap { trim: false }), area);
}

fn draw_hints(frame: &mut Frame, area: Rect, workspace: &PlanWorkspace, config: &RenderConfig) {
    let compact = area.width < 90;
    let hints = match (workspace.tab, compact) {
        (PlanWorkspaceTab::Edit, true) => "Tab: tabs  ^S: save  ^G: editor  Esc: close",
        (PlanWorkspaceTab::Preview, true) => "Tab: tabs  ↑/↓: scroll  a: approve  Esc: close",
        (PlanWorkspaceTab::Comments, true) if workspace.comment_draft.is_some() => {
            "Type comment  Enter: submit  Esc: cancel"
        }
        (PlanWorkspaceTab::Comments, true) => {
            "↑/↓: select  c: comment  r: reopen  s: send  a: approve"
        }
        (PlanWorkspaceTab::Edit, false) => {
            "Tab preview/comments  Ctrl+S save revision  Ctrl+G external editor  Esc close"
        }
        (PlanWorkspaceTab::Preview, false) => {
            "Tab tabs  ↑/↓ scroll  a approve exact revision  Esc close"
        }
        (PlanWorkspaceTab::Comments, false) if workspace.comment_draft.is_some() => {
            "Type comment  Enter submit  Esc cancel"
        }
        (PlanWorkspaceTab::Comments, false) => {
            "↑/↓ select  c comment at edit cursor  r reopen  s submit unresolved to agent  a approve"
        }
    };
    let safety = if compact {
        "Apply pins the approved revision, HTML is literal text"
    } else {
        "/apply approves this explicit revision; raw HTML is displayed literally and never executed"
    };
    frame.render_widget(
        Paragraph::new(vec![
            Line::from(Span::styled(hints, dim_style_with(config.palette.subtle))),
            Line::from(Span::styled(safety, dim_style_with(config.palette.subtle))),
        ]),
        area,
    );
}
