use burin_tui_commands::CommandResult;

use crate::core::{commit_mouse_capture, App, MouseCaptureChange};

/// `/mouse [on|off]`: show or switch mouse capture. Capture is what makes the
/// wheel scroll Burin's transcript, and also what stops the terminal's own
/// drag-select from working (dogfood 2026-09-01 item 4), so the status text
/// always names the way to copy in the current mode.
pub(super) fn set_capture(app: &mut App, mode: Option<&str>) -> CommandResult {
    let Some(raw) = mode else {
        return Ok(Some(format_status(app)));
    };
    let enabled = match raw.trim().to_ascii_lowercase().as_str() {
        "on" | "1" | "true" => true,
        "off" | "0" | "false" => false,
        _ => {
            return Err(
                burin_tui_util::localization::translate("Usage: /mouse [on|off]").to_string(),
            )
        }
    };
    let (change, saved) = commit_mouse_capture(app, enabled);
    let saved = match saved {
        Ok(path) => burin_tui_util::localized_format!(" Saved to {}.", path.display()),
        Err(error) => burin_tui_util::localized_format!(
            " Could not save mouse config: {error}.",
            error = error
        ),
    };
    let change = match change {
        MouseCaptureChange::Applied | MouseCaptureChange::Unchanged => String::new(),
        MouseCaptureChange::Unavailable => {
            burin_tui_util::localization::translate(" This terminal cannot capture the mouse (not a TTY, TERM=dumb, or BURIN_TUI_NO_MOUSE); the choice applies to future launches.").to_string()
        }
    };
    Ok(Some(format!("{}{change}{saved}", format_status(app))))
}

fn format_status(app: &App) -> String {
    if app.mouse_capture {
        burin_tui_util::localization::translate(
            "Mouse capture: on. Wheel scrolls the transcript. To copy text, use /copy, \
         or hold Option (iTerm2) / Shift (most terminals) while dragging; \
         /mouse off hands drag-select back to the terminal.",
        )
        .to_string()
    } else {
        burin_tui_util::localization::translate(
            "Mouse capture: off. Drag-select and copy work in the terminal; the wheel \
         scrolls the terminal, not the transcript (PageUp/PageDown still do). \
         /mouse on restores wheel scrolling.",
        )
        .to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn app() -> (TempDir, App) {
        let dir = TempDir::new().unwrap();
        let mut app = App::new();
        app.settings_config_path = Some(dir.path().join("config.json"));
        app.mouse_available = true;
        app.mouse_capture = true;
        (dir, app)
    }

    #[test]
    fn status_names_the_copy_path_for_the_current_mode() {
        let (_dir, mut app) = app();
        let on = set_capture(&mut app, None).unwrap().unwrap();
        assert!(on.starts_with("Mouse capture: on."), "{on}");
        assert!(
            on.contains("/copy") && on.contains("Option") && on.contains("Shift"),
            "{on}"
        );

        app.mouse_capture = false;
        let off = set_capture(&mut app, None).unwrap().unwrap();
        assert!(off.starts_with("Mouse capture: off."), "{off}");
        assert!(off.contains("Drag-select and copy work"), "{off}");
    }

    #[test]
    fn off_flips_live_state_and_reports_the_save() {
        let (_dir, mut app) = app();
        let notice = set_capture(&mut app, Some("off")).unwrap().unwrap();
        assert!(!app.mouse_capture);
        assert!(notice.starts_with("Mouse capture: off."), "{notice}");
        assert!(notice.contains("Saved to"), "{notice}");
        assert!(!notice.contains("cannot capture"), "{notice}");
    }

    #[test]
    fn unavailable_terminal_says_so_instead_of_pretending() {
        let (_dir, mut app) = app();
        app.mouse_available = false;
        app.mouse_capture = false;
        let notice = set_capture(&mut app, Some("on")).unwrap().unwrap();
        assert!(!app.mouse_capture);
        assert!(notice.contains("cannot capture the mouse"), "{notice}");
        assert!(notice.contains("Saved to"), "{notice}");
    }

    #[test]
    fn a_bad_argument_is_a_usage_error() {
        let (_dir, mut app) = app();
        assert_eq!(
            set_capture(&mut app, Some("sideways")).unwrap_err(),
            "Usage: /mouse [on|off]"
        );
        assert!(app.mouse_capture, "a rejected argument changes nothing");
    }
}
