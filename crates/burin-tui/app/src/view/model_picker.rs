//! Catalog-generic model picker rendering.

use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, BorderType, Borders, Paragraph};
use ratatui::Frame;

use burin_tui_render::RenderConfig;

use crate::core::ModelPickerState;

use super::overlays::truncate_label;

pub(super) fn render(
    frame: &mut Frame,
    area: Rect,
    state: &ModelPickerState,
    config: &RenderConfig,
) {
    let Some(family) = state.family() else {
        state
            .landing()
            .render(frame, area, "Select model", config.palette.subtle);
        return;
    };

    let block = Block::default()
        .title(burin_tui_util::localized_format!(
            "{} — choose a combination",
            family.label
        ))
        .borders(Borders::ALL)
        .border_type(BorderType::Rounded);
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let sections = Layout::vertical([
        Constraint::Length(2),
        Constraint::Min(3),
        Constraint::Length(3),
    ])
    .split(inner);
    frame.render_widget(
        Paragraph::new(vec![
            Line::raw(family.plain_description.clone()),
            Line::styled(
                burin_tui_util::localization::translate(
                    "Arrow keys move, Enter selects, Esc/Backspace returns",
                ),
                Style::default().add_modifier(Modifier::DIM),
            ),
        ]),
        sections[0],
    );

    let columns = state.column_values();
    let rows = state.row_values();
    let (row_label_width, cell_width) = grid_widths(sections[1].width, columns.len(), rows);
    let mut lines = Vec::new();
    let column_axis = &family.dimensions[0];
    lines.push(Line::from(vec![
        Span::styled(
            burin_tui_util::localized_format!("Columns — {}: ", column_axis.label),
            Style::default().add_modifier(Modifier::BOLD),
        ),
        Span::styled(
            column_axis.plain_description.clone(),
            Style::default().add_modifier(Modifier::DIM),
        ),
    ]));
    if let Some(row_axis) = family.dimensions.get(1) {
        lines.push(Line::from(vec![
            Span::styled(
                burin_tui_util::localized_format!("Rows — {}: ", row_axis.label),
                Style::default().add_modifier(Modifier::BOLD),
            ),
            Span::styled(
                row_axis.plain_description.clone(),
                Style::default().add_modifier(Modifier::DIM),
            ),
        ]));
    }
    lines.push(Line::from(
        std::iter::once(Span::raw(" ".repeat(row_label_width + 2)))
            .chain(columns.iter().map(|value| {
                Span::styled(
                    format!("{:^cell_width$}", truncate_label(&value.label, cell_width),),
                    Style::default().add_modifier(Modifier::BOLD),
                )
            }))
            .collect::<Vec<_>>(),
    ));

    for (row_index, cells) in state.cells().iter().enumerate() {
        let row_label = rows
            .get(row_index)
            .map(|value| value.label.as_str())
            .unwrap_or("");
        let mut spans = vec![Span::styled(
            format!(
                "{:>row_label_width$}  ",
                truncate_label(row_label, row_label_width),
            ),
            Style::default().add_modifier(Modifier::BOLD),
        )];
        for (column_index, cell) in cells.iter().enumerate() {
            let selected =
                row_index == state.selected_row() && column_index == state.selected_column();
            let mut style = Style::default();
            if selected {
                style = style.add_modifier(Modifier::REVERSED | Modifier::BOLD);
            } else if !cell.is_enabled() {
                style = style.add_modifier(Modifier::DIM | Modifier::CROSSED_OUT);
            }
            let shade = cell_shade(family, &cell.coordinates);
            let marker = if cell.is_enabled() { shade } else { "×" };
            spans.push(Span::styled(format!("{marker:^cell_width$}"), style));
        }
        lines.push(Line::from(spans));
    }
    frame.render_widget(Paragraph::new(lines), sections[1]);

    let selected = state
        .cells()
        .get(state.selected_row())
        .and_then(|row| row.get(state.selected_column()));
    let detail = selected
        .map(|cell| {
            if let Some(selection) = &cell.selection {
                let policy = format!(
                    "{}:{}{}",
                    selection.provider,
                    selection.model_id,
                    selection
                        .reasoning_effort
                        .as_deref()
                        .map(|effort| format!(", thinking {effort}"))
                        .unwrap_or_default()
                );
                match cell_hints(family, &cell.coordinates) {
                    Some((cost, speed)) => {
                        burin_tui_util::localized_format!(
                            "{policy}, relative cost {cost}/5, speed {speed}/5",
                            cost = cost,
                            policy = policy,
                            speed = speed
                        )
                    }
                    None => policy,
                }
            } else {
                "This combination is not supported by the selected model.".to_string()
            }
        })
        .unwrap_or_default();
    frame.render_widget(
        Paragraph::new(vec![
            Line::raw(detail),
            Line::styled(
                burin_tui_util::localization::translate(
                    "More filled blocks indicate a higher relative cost/depth.",
                ),
                Style::default().add_modifier(Modifier::DIM),
            ),
        ]),
        sections[2],
    );
}

fn grid_widths(
    total_width: u16,
    column_count: usize,
    rows: &[burin_tui_util::model_catalog::CatalogModelFamilyValue],
) -> (usize, usize) {
    if column_count == 0 {
        return (0, 0);
    }
    let total_width = usize::from(total_width);
    let desired_row_width = rows
        .iter()
        .map(|value| value.label.chars().count())
        .max()
        .unwrap_or(0)
        .min(13);
    let affordable_row_width = total_width.saturating_sub(column_count * 4 + 2);
    let row_width = desired_row_width.min(affordable_row_width);
    let cell_width = total_width
        .saturating_sub(row_width + 2)
        .checked_div(column_count)
        .unwrap_or(0)
        .max(1);
    (row_width, cell_width)
}

fn cell_shade(
    family: &burin_tui_util::model_catalog::CatalogModelFamily,
    coordinates: &std::collections::BTreeMap<String, String>,
) -> &'static str {
    match cell_hints(family, coordinates).map(|(cost, _)| cost) {
        None | Some(0 | 1) => "░",
        Some(2) => "▒",
        Some(3 | 4) => "▓",
        Some(_) => "█",
    }
}

fn cell_hints(
    family: &burin_tui_util::model_catalog::CatalogModelFamily,
    coordinates: &std::collections::BTreeMap<String, String>,
) -> Option<(u8, u8)> {
    let values = family.dimensions.iter().filter_map(|dimension| {
        let coordinate = coordinates.get(&dimension.key)?;
        dimension
            .ordered_values
            .iter()
            .find(|value| value.value == *coordinate)
    });
    values.fold(None, |hints, value| {
        Some(match hints {
            Some((cost, speed)) => (
                cost.max(value.relative_cost_hint),
                speed.min(value.relative_speed_hint),
            ),
            None => (value.relative_cost_hint, value.relative_speed_hint),
        })
    })
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use burin_tui_util::model_catalog::{
        CatalogModelFamily, CatalogModelFamilyDimension, CatalogModelFamilyValue,
    };

    use super::{cell_hints, cell_shade, grid_widths};

    #[test]
    fn cell_hints_combine_cost_and_speed_across_dimensions() {
        let family = CatalogModelFamily {
            dimensions: vec![
                dimension("variant", "sol", 5, 2),
                dimension("effort", "high", 3, 3),
            ],
            id: String::new(),
            label: String::new(),
            plain_description: String::new(),
            provider: String::new(),
            model_id: None,
            presets: vec![],
        };
        let coordinates = BTreeMap::from([
            ("variant".to_string(), "sol".to_string()),
            ("effort".to_string(), "high".to_string()),
        ]);

        assert_eq!(cell_hints(&family, &coordinates), Some((5, 2)));
        assert_eq!(cell_shade(&family, &coordinates), "█");
    }

    #[test]
    fn grid_widths_fit_three_columns_in_narrow_terminal() {
        let rows = vec![CatalogModelFamilyValue {
            label: "Extra high".to_string(),
            value: String::new(),
            plain_description: String::new(),
            relative_cost_hint: 0,
            relative_speed_hint: 0,
            model_id: None,
        }];

        let (row_width, cell_width) = grid_widths(52, 3, &rows);

        assert_eq!((row_width, cell_width), (10, 13));
        assert!(row_width + 2 + cell_width * 3 <= 52);
    }

    fn dimension(
        key: &str,
        value: &str,
        relative_cost_hint: u8,
        relative_speed_hint: u8,
    ) -> CatalogModelFamilyDimension {
        CatalogModelFamilyDimension {
            key: key.to_string(),
            ordered_values: vec![CatalogModelFamilyValue {
                value: value.to_string(),
                relative_cost_hint,
                relative_speed_hint,
                label: String::new(),
                plain_description: String::new(),
                model_id: None,
            }],
            label: String::new(),
            plain_description: String::new(),
            kind: burin_tui_util::model_catalog::ModelFamilyDimensionKind::Model,
        }
    }
}
