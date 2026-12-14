use std::path::PathBuf;

use burin_tui_render::{
    detect_screen_reader, persist_accessibility_mode, AccessibilityMode, EnvProbe,
};

use super::App;

/// Persist an accessibility choice before exposing it as live UI state.
/// A failed write therefore leaves the runtime on the last committed value.
pub(crate) fn commit_accessibility_mode(
    app: &mut App,
    next: AccessibilityMode,
) -> Result<PathBuf, String> {
    let path = persist_accessibility_mode(next, app.settings_config_path.as_deref())
        .map_err(|error| error.to_string())?;
    app.accessibility_mode = next;
    app.accessible = detect_screen_reader(&EnvProbe::from_process(), next);
    Ok(path)
}
