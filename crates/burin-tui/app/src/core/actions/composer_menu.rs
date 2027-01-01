use std::path::Path;

use burin_tui_widgets::{ListPicker, PickerItem};

use crate::core::app::{App, ComposerMenu, ComposerMenuKind};

const FILE_PICKER_VISIBLE_ROWS: usize = 6;
const SLASH_PICKER_VISIBLE_ROWS: usize = 6;

pub(super) fn refresh_composer_menu(app: &mut App) {
    if app.pending_credential_entry.is_some() || app.draft_behind_question.is_some() {
        app.composer_menu = None;
        return;
    }
    if let Some(active) = app.composer.active_mention() {
        // List the project once per mention (so files the agent just created
        // appear), then narrow that same picker as the query grows.
        let mut picker = match app.composer_menu.take() {
            Some(menu) if menu.kind == ComposerMenuKind::FileMention => menu.picker,
            _ => {
                let files = burin_tui_host::project_files(Path::new(&app.project_root));
                let items = files
                    .into_iter()
                    .map(|path| PickerItem::new(path.clone(), path));
                ListPicker::new(items.collect()).with_visible_window(FILE_PICKER_VISIBLE_ROWS)
            }
        };
        picker.set_query(active.query);
        app.composer_menu = Some(ComposerMenu {
            kind: ComposerMenuKind::FileMention,
            picker,
            mention_span: Some(active.span),
        });
        return;
    }

    if let Some(query) = app.composer.slash_query() {
        let mut picker = ListPicker::new(slash_picker_items(&app.custom_commands))
            .with_visible_window(SLASH_PICKER_VISIBLE_ROWS);
        picker.set_query(query);
        app.composer_menu = Some(ComposerMenu {
            kind: ComposerMenuKind::SlashCommand,
            picker,
            mention_span: None,
        });
        return;
    }

    app.composer_menu = None;
}

fn slash_picker_items(custom: &[burin_tui_commands::CustomSlashCommand]) -> Vec<PickerItem> {
    burin_tui_commands::visible_commands()
        .into_iter()
        .map(|command| {
            PickerItem::with_badge_detail(
                command.name,
                command.picker_label(),
                command.category().label(),
                command.picker_detail(),
            )
        })
        .chain(custom.iter().map(|command| {
            let mut detail_parts = vec![
                command.summary.clone(),
                format!("custom ({})", command.scope.label()),
            ];
            if let Some(argument_hint) = &command.argument_hint {
                detail_parts.push(format!("args: {argument_hint}"));
            }
            detail_parts.extend(burin_tui_commands::command_metadata_labels(command));
            PickerItem::with_badge_detail(
                command.name.clone(),
                command.name.clone(),
                "Custom",
                burin_tui_util::metadata_line::join_metadata(&detail_parts),
            )
        }))
        .collect()
}

pub(super) fn confirm_composer_menu(app: &mut App) {
    let Some(menu) = app.composer_menu.clone() else {
        return;
    };
    let Some(selected) = menu.picker.selected() else {
        return;
    };
    match menu.kind {
        ComposerMenuKind::SlashCommand => {
            app.composer.set_text(&slash_replacement(&selected.id));
            refresh_composer_menu(app);
        }
        ComposerMenuKind::FileMention => {
            let Some(span) = menu.mention_span else {
                return;
            };
            let absolute = Path::new(&app.project_root).join(&selected.id);
            let byte_len = std::fs::metadata(&absolute)
                .ok()
                .map(|metadata| metadata.len());
            app.composer.insert_file_mention(
                span,
                selected.id.clone(),
                absolute.to_string_lossy().into_owned(),
                false,
                byte_len,
            );
            refresh_composer_menu(app);
        }
    }
}

fn slash_replacement(command: &str) -> String {
    if matches!(
        command,
        "/model"
            | "/mode"
            | "/theme"
            | "/plan"
            | "/ask"
            | "/approve"
            | "/limit"
            | "/mcp"
            | "/connectors"
            | "/keys"
            | "/session"
            | "/attach"
            | "/add-root"
            | "/reanchor"
            | "/show-paste"
    ) {
        format!("{command} ")
    } else {
        command.to_string()
    }
}
