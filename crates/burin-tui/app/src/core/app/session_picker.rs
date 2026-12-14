//! Sessions picker rows: hide unused launch leftovers, drop protocol jargon.

use burin_tui_util::session_catalog;
use burin_tui_widgets::PickerItem;

pub(crate) fn sessions_picker_items(
    project_root: &str,
    active: Option<&str>,
) -> (Vec<PickerItem>, Option<String>) {
    let catalog = match session_catalog::load_project_sessions(
        project_root,
        session_catalog::DEFAULT_SESSION_LIMIT,
    ) {
        Ok(catalog) => catalog,
        Err(error) => {
            let items = active
                .map(active_unsaved_session_item)
                .into_iter()
                .collect::<Vec<_>>();
            return (
                items,
                Some(format!("Could not read saved conversations: {error}.")),
            );
        }
    };

    let mut entries = catalog.entries;
    let mut items = Vec::new();
    if let Some(active_id) = active {
        if let Some(index) = entries.iter().position(|entry| entry.id == active_id) {
            let entry = entries.remove(index);
            items.push(session_picker_item(&entry, true));
        } else {
            items.push(active_unsaved_session_item(active_id));
        }
    }
    items.extend(
        entries
            .iter()
            .filter(|entry| active != Some(entry.id.as_str()) && !unused_picker_sibling(entry))
            .map(|entry| session_picker_item(entry, false)),
    );

    let notice = if items.is_empty() && catalog.skipped > 0 {
        Some(burin_tui_util::localized_format!(
            "No readable saved conversations found; skipped {} unreadable file(s).",
            catalog.skipped
        ))
    } else if items.is_empty() {
        Some(
            burin_tui_util::localization::translate(
                "No saved conversations found for this project.",
            )
            .to_string(),
        )
    } else if catalog.skipped > 0 {
        Some(burin_tui_util::localized_format!(
            "Skipped {} unreadable saved conversation file(s).",
            catalog.skipped
        ))
    } else {
        None
    };
    (items, notice)
}

fn active_unsaved_session_item(id: &str) -> PickerItem {
    PickerItem::with_detail(
        id,
        id,
        burin_tui_util::localization::translate("active session - not saved yet"),
    )
}

fn unused_picker_sibling(entry: &session_catalog::SessionCatalogEntry) -> bool {
    let events = entry.message_count.unwrap_or(0);
    if events == 0 {
        return true;
    }
    let title = entry.title.as_deref().map(str::trim).unwrap_or("");
    events <= 1 && burin_tui_util::session_title::is_unnamed(title)
}

fn session_picker_item(entry: &session_catalog::SessionCatalogEntry, active: bool) -> PickerItem {
    PickerItem::with_detail(
        entry.id.clone(),
        session_picker_label(entry),
        session_picker_detail(entry, active),
    )
}

fn session_picker_label(entry: &session_catalog::SessionCatalogEntry) -> String {
    match entry
        .title
        .as_deref()
        .map(str::trim)
        .filter(|title| !burin_tui_util::session_title::is_unnamed(title))
    {
        Some(title) => format!("{title} ({})", short_session_id(&entry.id)),
        None => entry.id.clone(),
    }
}

fn session_picker_detail(entry: &session_catalog::SessionCatalogEntry, active: bool) -> String {
    let mut parts = Vec::new();
    if active {
        parts.push("active".to_string());
    }
    if let Some(updated_at) = entry.updated_at.as_deref() {
        parts.push(format!("updated {updated_at}"));
    }
    match (entry.provider.as_deref(), entry.model.as_deref()) {
        (Some(provider), Some(model)) => parts.push(format!("{provider}/{model}")),
        (None, Some(model)) => parts.push(model.to_string()),
        (Some(provider), None) => parts.push(provider.to_string()),
        (None, None) => {}
    }
    if let Some(message_count) = entry.message_count {
        parts.push(format!("{message_count} msg"));
    }
    if parts.is_empty() {
        "saved conversation".to_string()
    } else {
        parts.join(" - ")
    }
}

fn short_session_id(id: &str) -> &str {
    id.get(..8).unwrap_or(id)
}
