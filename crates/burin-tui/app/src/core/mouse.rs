use std::path::PathBuf;

use burin_tui_render::persist_mouse_mode;

use super::App;

/// What `/mouse on|off` did to the running session, separate from whether the
/// preference was saved. The command turns this into one sentence.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum MouseCaptureChange {
    /// The terminal will switch on the next frame.
    Applied,
    /// The terminal was already in the requested mode.
    Unchanged,
    /// This terminal cannot capture the mouse (not a TTY, `TERM=dumb`, or an
    /// env override), so only the saved preference moved.
    Unavailable,
}

/// Persist a mouse-capture choice, then expose it as live UI state so the UI
/// loop flips the terminal mode on its next frame. A failed write still
/// changes the live session: the user asked for drag-select *now*, and the
/// notice tells them the choice will not survive a restart.
pub(crate) fn commit_mouse_capture(
    app: &mut App,
    enabled: bool,
) -> (MouseCaptureChange, Result<PathBuf, String>) {
    let saved = persist_mouse_mode(enabled, app.settings_config_path.as_deref())
        .map_err(|error| error.to_string());
    let change = if !app.mouse_available {
        MouseCaptureChange::Unavailable
    } else if app.mouse_capture == enabled {
        MouseCaptureChange::Unchanged
    } else {
        MouseCaptureChange::Applied
    };
    if app.mouse_available {
        app.mouse_capture = enabled;
    }
    (change, saved)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn app_with_config(dir: &TempDir) -> App {
        let mut app = App::new();
        app.settings_config_path = Some(dir.path().join("config.json"));
        app
    }

    #[test]
    fn turning_capture_off_in_a_capable_terminal_flips_live_state_and_saves() {
        let dir = TempDir::new().unwrap();
        let mut app = app_with_config(&dir);
        app.mouse_available = true;
        app.mouse_capture = true;

        let (change, saved) = commit_mouse_capture(&mut app, false);

        assert_eq!(change, MouseCaptureChange::Applied);
        assert!(saved.is_ok());
        assert!(!app.mouse_capture);
        assert!(!burin_tui_render::load_mouse_config(
            app.settings_config_path.as_deref()
        ));
    }

    #[test]
    fn repeating_the_current_mode_is_reported_as_unchanged() {
        let dir = TempDir::new().unwrap();
        let mut app = app_with_config(&dir);
        app.mouse_available = true;
        app.mouse_capture = true;

        let (change, _) = commit_mouse_capture(&mut app, true);

        assert_eq!(change, MouseCaptureChange::Unchanged);
        assert!(app.mouse_capture);
    }

    #[test]
    fn an_incapable_terminal_saves_the_preference_but_never_claims_capture() {
        let dir = TempDir::new().unwrap();
        let mut app = app_with_config(&dir);
        app.mouse_available = false;
        app.mouse_capture = false;

        let (change, saved) = commit_mouse_capture(&mut app, true);

        assert_eq!(change, MouseCaptureChange::Unavailable);
        assert!(saved.is_ok());
        assert!(
            !app.mouse_capture,
            "live state must not lie about the terminal"
        );
        assert!(burin_tui_render::load_mouse_config(
            app.settings_config_path.as_deref()
        ));
    }

    #[test]
    fn a_failed_save_still_changes_the_live_session() {
        let dir = TempDir::new().unwrap();
        let mut app = app_with_config(&dir);
        // A directory where the config file should be makes the write fail.
        std::fs::create_dir_all(app.settings_config_path.as_ref().unwrap()).unwrap();
        app.mouse_available = true;
        app.mouse_capture = true;

        let (change, saved) = commit_mouse_capture(&mut app, false);

        assert_eq!(change, MouseCaptureChange::Applied);
        assert!(saved.is_err());
        assert!(!app.mouse_capture);
    }
}
