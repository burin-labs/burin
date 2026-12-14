//! The persisted half of mouse capture: `tui.mouse` in `~/.burin/config.json`.
//!
//! With mouse capture on, the terminal hands wheel and drag events to Burin,
//! which is what makes wheel-scrolling the transcript work and what stops the
//! terminal's own drag-to-select from working (dogfood 2026-09-01 item 4). The
//! user picks which they want with `/mouse on|off`; this module remembers the
//! choice so the next launch honors it, and [`crate::termcaps`] folds it into
//! the startup decision behind the `BURIN_TUI_MOUSE` / `BURIN_TUI_NO_MOUSE`
//! environment overrides.
//!
//! The key is a plain boolean. Absent means on, which is what every launch did
//! before the key existed, so an untouched config keeps its behavior.

use std::path::{Path, PathBuf};

use burin_tui_util::config_file::{self, ConfigFileError};

use crate::accessibility::accessibility_config_path;

/// Read `tui.mouse` from `~/.burin/config.json` or the supplied path. Missing,
/// unreadable, malformed, or non-boolean resolves to `true`.
pub fn load_mouse_config(path: Option<&Path>) -> bool {
    let resolved = match path {
        Some(p) => p.to_path_buf(),
        None => match accessibility_config_path() {
            Some(p) => p,
            None => return true,
        },
    };
    let Ok(raw) = std::fs::read_to_string(&resolved) else {
        return true;
    };
    let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return true;
    };
    parsed
        .get("tui")
        .and_then(|tui| tui.get("mouse"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(true)
}

/// Persist `tui.mouse` without disturbing unrelated config keys.
pub fn persist_mouse_mode(enabled: bool, path: Option<&Path>) -> Result<PathBuf, ConfigFileError> {
    let resolved = match path {
        Some(p) => p.to_path_buf(),
        None => accessibility_config_path().ok_or_else(|| {
            config_file::missing_path_error("could not resolve ~/.burin/config.json")
        })?,
    };
    config_file::update_subtree(&resolved, &["tui", "mouse"], |value: &mut bool| {
        *value = enabled;
    })?;
    Ok(resolved)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn the_leaf_is_listed_in_the_config_registry() {
        assert!(
            burin_tui_util::config_schema::registry_leaf_paths("tui").contains("tui.mouse"),
            "tui.mouse needs a row in spec/config-schema.json"
        );
    }

    #[test]
    fn absent_missing_and_malformed_all_read_as_on() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        assert!(load_mouse_config(Some(&path)), "missing file");
        std::fs::write(&path, "{not json").unwrap();
        assert!(load_mouse_config(Some(&path)), "malformed");
        std::fs::write(&path, r#"{"tui":{"accessibilityMode":"auto"}}"#).unwrap();
        assert!(load_mouse_config(Some(&path)), "absent key");
        std::fs::write(&path, r#"{"tui":{"mouse":"off"}}"#).unwrap();
        assert!(load_mouse_config(Some(&path)), "non-boolean");
    }

    #[test]
    fn persisted_off_reads_back_off_and_keeps_neighbors() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            r#"{"tui":{"accessibilityMode":"on"},"providers":{"keep":true}}"#,
        )
        .unwrap();
        persist_mouse_mode(false, Some(&path)).unwrap();
        assert!(!load_mouse_config(Some(&path)));
        let reloaded: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(reloaded["tui"]["accessibilityMode"], "on");
        assert_eq!(reloaded["providers"]["keep"], true);
        persist_mouse_mode(true, Some(&path)).unwrap();
        assert!(load_mouse_config(Some(&path)));
    }
}
