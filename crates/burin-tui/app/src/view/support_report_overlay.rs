//! The `/report` overlay: the problem-report form and its transcript preview.

use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_render::RenderConfig;
use burin_tui_util::format::format_bytes;
use burin_tui_util::support_report_contract_generated::SUPPORT_ATTACHMENT_KINDS;
use burin_tui_widgets::{content_modal_rect, dim_style_with, modal_block};

use crate::core::{SupportReportField, SupportReportPane};

/// The box hugs the form; the transcript preview keeps the full area.
pub(super) fn overlay_area(full: Rect, report: &SupportReportPane, config: &RenderConfig) -> Rect {
    if report.preview_scroll.is_some() {
        return full;
    }
    let available = content_modal_rect(full, 88, full.height);
    let inner_width = available.width.saturating_sub(4).max(1) as usize;
    let rows: usize = form_lines(report, config)
        .iter()
        .map(|line| line.width().div_ceil(inner_width).max(1))
        .sum();
    content_modal_rect(available, 88, u16::try_from(rows).unwrap_or(u16::MAX))
}

/// `/report`: the draft, the transcript opt-in, and the disclosure of what
/// the saved report holds. With the preview open, the exact attachment text.
pub(super) fn draw_support_report_overlay(
    frame: &mut Frame,
    area: Rect,
    report: &SupportReportPane,
    config: &RenderConfig,
) {
    let dim = dim_style_with(config.palette.subtle);
    if let Some(scroll) = report.preview_scroll {
        let inner_height = area.height.saturating_sub(6) as usize;
        let mut lines: Vec<Line> = report
            .transcript
            .lines()
            .skip(scroll)
            .take(inner_height.max(1))
            .map(|line| Line::from(line.to_string()))
            .collect();
        lines.push(Line::from(Span::styled(
            burin_tui_util::localized_format!(
                "Line {} of {}. Up/Down and PgUp/PgDn scroll. Esc returns to the report.",
                scroll + 1,
                report.transcript.lines().count()
            ),
            dim,
        )));
        frame.render_widget(
            Paragraph::new(lines).block(modal_block(burin_tui_util::localization::translate(
                "Transcript that will be attached",
            ))),
            area,
        );
        return;
    }

    frame.render_widget(
        Paragraph::new(form_lines(report, config))
            .block(modal_block(burin_tui_util::localization::translate(
                "Report a problem",
            )))
            .wrap(Wrap { trim: false }),
        area,
    );
}

/// The form: fields first, then one collapsed disclosure line that Ctrl+D
/// expands to every field the saved report holds.
fn form_lines(report: &SupportReportPane, config: &RenderConfig) -> Vec<Line<'static>> {
    let dim = dim_style_with(config.palette.subtle);
    let identity = &report.identity;
    let transcript_size = format_bytes(report.transcript.len() as u64);
    let field = |label: &str, value: &str, placeholder: &str, focused: bool| {
        let label_style = if focused {
            Style::default()
                .fg(config.palette.accent)
                .add_modifier(Modifier::BOLD)
        } else {
            dim
        };
        let mut spans = vec![Span::styled(format!("{label}: "), label_style)];
        if value.is_empty() {
            spans.push(Span::styled(
                placeholder.to_string(),
                Style::default().fg(config.palette.placeholder),
            ));
        } else {
            spans.push(Span::raw(value.to_string()));
        }
        if focused {
            spans.push(Span::styled("\u{258f}", label_style));
        }
        Line::from(spans)
    };
    let mut lines = vec![
        field(
            "Problem",
            &report.message,
            "Describe what went wrong",
            report.focus == SupportReportField::Message,
        ),
        field(
            "Reply email",
            &report.reply_email,
            "optional",
            report.focus == SupportReportField::ReplyEmail,
        ),
    ];
    if report.has_transcript() {
        lines.push(Line::from(Span::styled(
            if report.include_transcript {
                burin_tui_util::localized_format!(
                    "Transcript: included ({transcript_size}), Ctrl+T exclude, Ctrl+P preview",
                    transcript_size = transcript_size
                )
            } else {
                burin_tui_util::localization::translate(
                    "Transcript: not included, Ctrl+T include, Ctrl+P preview",
                )
                .to_string()
            },
            dim,
        )));
    }
    if let Some(error) = &report.error {
        lines.push(Line::from(Span::styled(
            error.clone(),
            Style::default().fg(config.palette.danger),
        )));
    }
    lines.push(Line::from(""));
    if report.details_open {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate("Also includes (Ctrl+D hides)"),
            Style::default().add_modifier(Modifier::BOLD),
        )));
        let reply = if !report.reply_email.trim().is_empty() {
            report.reply_email.trim().to_string()
        } else {
            "none".to_string()
        };
        let attachment = if report.include_transcript && report.has_transcript() {
            let filename = SUPPORT_ATTACHMENT_KINDS
                .iter()
                .find(|kind| kind.kind == burin_tui_util::support_report::TRANSCRIPT_KIND)
                .map_or("transcript.txt", |kind| kind.filename);
            format!("{filename} ({transcript_size})")
        } else {
            "none".to_string()
        };
        let build = identity
            .build
            .as_deref()
            .map(|sha| {
                burin_tui_util::localized_format!(
                    " (build {})",
                    sha.chars().take(7).collect::<String>()
                )
            })
            .unwrap_or_default();
        for (label, value) in [
            ("App version", format!("{}{build}", identity.app_version)),
            ("OS", identity.os.clone()),
            ("Surface", "tui".to_string()),
            (
                "Session",
                report
                    .session_id
                    .clone()
                    .unwrap_or_else(|| "none".to_string()),
            ),
            ("Reply email", reply),
            ("Attachments", attachment),
        ] {
            lines.push(Line::from(vec![
                Span::styled(format!("  {label}: "), dim),
                Span::raw(value),
            ]));
        }
    } else {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate(
                "Also includes: app version, OS, session ID, Ctrl+D shows details",
            ),
            dim,
        )));
    }
    lines.push(Line::from(""));
    lines.push(Line::from(Span::styled(
        burin_tui_util::localization::translate("Enter save, Tab next field, Esc cancel"),
        dim,
    )));
    lines
}
