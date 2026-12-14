use burin_tui_commands::CommandResult;
use burin_tui_render::AccessibilityMode;

use crate::core::{commit_accessibility_mode, App};

pub(super) fn set_mode(app: &mut App, mode: Option<&str>) -> CommandResult {
    let Some(raw_mode) = mode else {
        return Ok(Some(format_status(app.accessibility_mode, app.accessible)));
    };
    let next = AccessibilityMode::parse(raw_mode.trim().to_ascii_lowercase().as_str()).ok_or_else(
        || {
            burin_tui_util::localization::translate("Usage: /accessibility [on|off|auto]")
                .to_string()
        },
    )?;
    let saved = match commit_accessibility_mode(app, next) {
        Ok(path) => burin_tui_util::localized_format!(" Saved to {}.", path.display()),
        Err(error) => burin_tui_util::localized_format!(
            " Could not save accessibility config: {error}.",
            error = error
        ),
    };
    Ok(Some(format!(
        "{}{saved}",
        format_status(app.accessibility_mode, app.accessible)
    )))
}

fn format_status(mode: AccessibilityMode, screen_reader: bool) -> String {
    let effective = if screen_reader { "on" } else { "off" };
    if mode == AccessibilityMode::Auto {
        burin_tui_util::localized_format!(
            "Accessibility mode: auto (currently {effective} based on env).",
            effective = effective
        )
    } else {
        burin_tui_util::localized_format!(
            "Accessibility mode: {} (currently {effective}).",
            mode.as_str(),
            effective = effective
        )
    }
}
