//! Screen-reader detection and persisted accessibility config.
//!
//! The TUI auto-detects when it is running under a screen reader so the linear
//! layout ([`render_linear`](crate::linear)) and static spinner/ASCII glyphs
//! can take over without a manual flag.
//!
//! Detection precedence, highest first:
//!
//! 1. `BURIN_TUI_ACCESSIBLE` truthy (`1` / `true` / `yes` / `on`) forces screen
//!    reader mode on.
//! 2. `~/.burin/config.json` `tui.accessibilityMode` can be `on`, `off`, or
//!    `auto`.
//! 3. In `auto`, ambient screen-reader env signals are honored:
//!    `SCREENREADER`, `NVDA_*`, `VOICEOVER_RUNNING`, and `ORCA_RUNNING`.
//!
//! The config file is the cross-surface user config, intentionally separate
//! from private TUI state. Missing or malformed config resolves to `auto`.

use std::path::{Path, PathBuf};

use burin_tui_util::config_file::{self, ConfigFileError};
#[cfg(test)]
use serde_json::Value;

/// Persisted accessibility mode from `~/.burin/config.json`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum AccessibilityMode {
    /// Force screen-reader mode on.
    On,
    /// Force screen-reader mode off, even if SR env vars are present.
    Off,
    /// Defer to ambient SR env signals (the default when unset).
    #[default]
    Auto,
}

impl AccessibilityMode {
    /// Parse a persisted config value.
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "on" => Some(Self::On),
            "off" => Some(Self::Off),
            "auto" => Some(Self::Auto),
            _ => None,
        }
    }

    /// Persisted/user-facing spelling.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::On => "on",
            Self::Off => "off",
            Self::Auto => "auto",
        }
    }
}

/// True if the env var is a truthy `1` / `true` / `yes` / `on` value. Empty
/// string and `0` resolve to `false` so a stale `BURIN_TUI_ACCESSIBLE=` shell
/// export does not accidentally turn screen-reader mode on.
fn is_truthy_env(value: Option<&str>) -> bool {
    match value {
        None => false,
        Some(raw) => {
            let normalized = raw.trim().to_ascii_lowercase();
            matches!(normalized.as_str(), "1" | "true" | "yes" | "on")
        }
    }
}

/// True iff any common screen reader leaves a fingerprint in the environment.
/// Covers NVDA, VoiceOver helpers, Orca, and the generic `SCREENREADER`
/// convention some launchers set.
pub fn has_screen_reader_env_signal() -> bool {
    has_screen_reader_env_signal_in(&EnvProbe::from_process())
}

/// True iff a screen reader fingerprint is present in the supplied env snapshot.
/// Split out from [`has_screen_reader_env_signal`] so tests can drive it with a
/// synthetic env rather than mutating process-global state.
pub fn has_screen_reader_env_signal_in(env: &EnvProbe) -> bool {
    if env.non_empty("SCREENREADER") {
        return true;
    }
    if env.non_empty("VOICEOVER_RUNNING") {
        return true;
    }
    if env.non_empty("ORCA_RUNNING") {
        return true;
    }
    env.any_nvda()
}

/// A tolerant env snapshot for screen-reader detection. Built from the process
/// environment in production ([`EnvProbe::from_process`]); tests construct one
/// directly so detection is exercised without touching process-global vars.
#[derive(Clone, Debug, Default)]
pub struct EnvProbe {
    screenreader: Option<String>,
    voiceover_running: Option<String>,
    orca_running: Option<String>,
    burin_tui_accessible: Option<String>,
    /// Whether any `NVDA_*` var is set to a non-empty value.
    nvda_signal: bool,
}

impl EnvProbe {
    /// Snapshot the live process environment.
    pub fn from_process() -> Self {
        let nvda_signal = std::env::vars()
            .any(|(key, value)| key.starts_with("NVDA_") && !value.trim().is_empty());
        Self {
            screenreader: std::env::var("SCREENREADER").ok(),
            voiceover_running: std::env::var("VOICEOVER_RUNNING").ok(),
            orca_running: std::env::var("ORCA_RUNNING").ok(),
            burin_tui_accessible: std::env::var("BURIN_TUI_ACCESSIBLE").ok(),
            nvda_signal,
        }
    }

    fn non_empty(&self, key: &str) -> bool {
        let value = match key {
            "SCREENREADER" => self.screenreader.as_deref(),
            "VOICEOVER_RUNNING" => self.voiceover_running.as_deref(),
            "ORCA_RUNNING" => self.orca_running.as_deref(),
            _ => None,
        };
        value.map(|v| !v.trim().is_empty()).unwrap_or(false)
    }

    fn any_nvda(&self) -> bool {
        self.nvda_signal
    }

    /// Builder for tests: set the generic `SCREENREADER` signal.
    pub fn with_screenreader(mut self, value: &str) -> Self {
        self.screenreader = Some(value.to_string());
        self
    }

    /// Builder for tests: set `VOICEOVER_RUNNING`.
    pub fn with_voiceover(mut self, value: &str) -> Self {
        self.voiceover_running = Some(value.to_string());
        self
    }

    /// Builder for tests: set `ORCA_RUNNING`.
    pub fn with_orca(mut self, value: &str) -> Self {
        self.orca_running = Some(value.to_string());
        self
    }

    /// Builder for tests: mark an NVDA fingerprint present.
    pub fn with_nvda(mut self) -> Self {
        self.nvda_signal = true;
        self
    }

    /// Builder for tests: set the `BURIN_TUI_ACCESSIBLE` override.
    pub fn with_accessible_env(mut self, value: &str) -> Self {
        self.burin_tui_accessible = Some(value.to_string());
        self
    }
}

/// Resolve screen-reader mode given an env snapshot + persisted config mode.
///
/// Precedence:
///   - `BURIN_TUI_ACCESSIBLE` truthy → on.
///   - config `On` → on; config `Off` → off.
///   - config `Auto` → on iff [`has_screen_reader_env_signal_in`].
pub fn detect_screen_reader(env: &EnvProbe, mode: AccessibilityMode) -> bool {
    if is_truthy_env(env.burin_tui_accessible.as_deref()) {
        return true;
    }
    match mode {
        AccessibilityMode::On => true,
        AccessibilityMode::Off => false,
        AccessibilityMode::Auto => has_screen_reader_env_signal_in(env),
    }
}

/// The cross-surface user config path: `$BURIN_HOME/config.json`, defaulting to
/// `~/.burin/config.json`. Returns `None` only when no home directory can be
/// resolved and `BURIN_HOME` is unset.
pub fn accessibility_config_path() -> Option<PathBuf> {
    burin_tui_util::paths::burin_home().map(|home| home.join("config.json"))
}

/// Read `tui.accessibilityMode` from `~/.burin/config.json` or the supplied
/// path. Missing, unreadable, or malformed config resolves to
/// [`AccessibilityMode::Auto`].
pub fn load_accessibility_config(path: Option<&Path>) -> AccessibilityMode {
    let resolved = match path {
        Some(p) => p.to_path_buf(),
        None => match accessibility_config_path() {
            Some(p) => p,
            None => return AccessibilityMode::Auto,
        },
    };
    let raw = match burin_tui_durable_file::read_to_string(&resolved) {
        Ok(raw) => raw,
        Err(_) => return AccessibilityMode::Auto,
    };
    let parsed: serde_json::Value = match serde_json::from_str(&raw) {
        Ok(value) => value,
        Err(_) => return AccessibilityMode::Auto,
    };
    parsed
        .get("tui")
        .and_then(|tui| tui.get("accessibilityMode"))
        .and_then(serde_json::Value::as_str)
        .and_then(AccessibilityMode::parse)
        .unwrap_or_default()
}

/// Persist `tui.accessibilityMode` without disturbing unrelated config keys.
pub fn persist_accessibility_mode(
    mode: AccessibilityMode,
    path: Option<&Path>,
) -> Result<PathBuf, ConfigFileError> {
    let resolved = match path {
        Some(p) => p.to_path_buf(),
        None => accessibility_config_path().ok_or_else(|| {
            config_file::missing_path_error("could not resolve ~/.burin/config.json")
        })?,
    };
    config_file::update_subtree(
        &resolved,
        &["tui", "accessibilityMode"],
        |value: &mut String| {
            *value = mode.as_str().to_string();
        },
    )?;
    Ok(resolved)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn the_leaf_is_listed_in_the_config_registry() {
        assert!(
            burin_tui_util::config_schema::registry_leaf_paths("tui")
                .contains("tui.accessibilityMode"),
            "tui.accessibilityMode needs a row in spec/config-schema.json"
        );
    }

    #[test]
    fn truthy_env_parsing_matches_node() {
        assert!(is_truthy_env(Some("1")));
        assert!(is_truthy_env(Some("true")));
        assert!(is_truthy_env(Some("YES")));
        assert!(is_truthy_env(Some(" On ")));
        assert!(!is_truthy_env(Some("0")));
        assert!(!is_truthy_env(Some("")));
        assert!(!is_truthy_env(Some("false")));
        assert!(!is_truthy_env(None));
    }

    #[test]
    fn env_override_wins_over_everything() {
        // BURIN_TUI_ACCESSIBLE=1 forces on even when config says off.
        let env = EnvProbe::default().with_accessible_env("1");
        assert!(detect_screen_reader(&env, AccessibilityMode::Off));
        assert!(detect_screen_reader(&env, AccessibilityMode::Auto));
    }

    #[test]
    fn falsey_env_falls_through_to_config_and_ambient() {
        // A falsey BURIN_TUI_ACCESSIBLE does NOT force off — it falls through.
        let off = EnvProbe::default().with_accessible_env("0");
        assert!(detect_screen_reader(&off, AccessibilityMode::On));
        // Falls through to ambient: an NVDA signal under auto still wins.
        let ambient = EnvProbe::default().with_accessible_env("").with_nvda();
        assert!(detect_screen_reader(&ambient, AccessibilityMode::Auto));
        // ...but config off beats ambient.
        let ambient_off = EnvProbe::default().with_nvda();
        assert!(!detect_screen_reader(&ambient_off, AccessibilityMode::Off));
    }

    #[test]
    fn config_on_and_off_dominate_ambient() {
        let none = EnvProbe::default();
        assert!(detect_screen_reader(&none, AccessibilityMode::On));
        let voiceover = EnvProbe::default().with_voiceover("1");
        // Config off beats a VoiceOver fingerprint.
        assert!(!detect_screen_reader(&voiceover, AccessibilityMode::Off));
    }

    #[test]
    fn auto_defers_to_ambient_signals() {
        assert!(!detect_screen_reader(
            &EnvProbe::default(),
            AccessibilityMode::Auto
        ));
        assert!(detect_screen_reader(
            &EnvProbe::default().with_screenreader("nvda"),
            AccessibilityMode::Auto
        ));
        assert!(detect_screen_reader(
            &EnvProbe::default().with_voiceover("1"),
            AccessibilityMode::Auto
        ));
        assert!(detect_screen_reader(
            &EnvProbe::default().with_orca("1"),
            AccessibilityMode::Auto
        ));
        assert!(detect_screen_reader(
            &EnvProbe::default().with_nvda(),
            AccessibilityMode::Auto
        ));
    }

    #[test]
    fn ambient_signals_ignore_empty_values() {
        let blank = EnvProbe::default().with_screenreader("   ");
        assert!(!has_screen_reader_env_signal_in(&blank));
    }

    #[test]
    fn malformed_or_missing_config_is_auto() {
        // A path that does not exist.
        let missing = Path::new("/nonexistent/burin/config.json");
        assert_eq!(
            load_accessibility_config(Some(missing)),
            AccessibilityMode::Auto
        );
    }

    #[test]
    fn config_parses_known_modes() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");

        std::fs::write(&path, r#"{"tui":{"accessibilityMode":"on"}}"#).unwrap();
        assert_eq!(
            load_accessibility_config(Some(&path)),
            AccessibilityMode::On
        );

        std::fs::write(&path, r#"{"tui":{"accessibilityMode":"off"}}"#).unwrap();
        assert_eq!(
            load_accessibility_config(Some(&path)),
            AccessibilityMode::Off
        );

        std::fs::write(&path, r#"{"tui":{"accessibilityMode":"auto"}}"#).unwrap();
        assert_eq!(
            load_accessibility_config(Some(&path)),
            AccessibilityMode::Auto
        );

        // Unknown value / missing key → auto.
        std::fs::write(&path, r#"{"tui":{"accessibilityMode":"loud"}}"#).unwrap();
        assert_eq!(
            load_accessibility_config(Some(&path)),
            AccessibilityMode::Auto
        );
        std::fs::write(&path, r#"{"other":true}"#).unwrap();
        assert_eq!(
            load_accessibility_config(Some(&path)),
            AccessibilityMode::Auto
        );

        // Malformed JSON → auto (tolerant).
        std::fs::write(&path, "{not json").unwrap();
        assert_eq!(
            load_accessibility_config(Some(&path)),
            AccessibilityMode::Auto
        );
    }

    #[test]
    fn persist_preserves_unrelated_keys() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(&path, r#"{"other":{"keep":true},"tui":{"theme":"dark"}}"#).unwrap();

        let saved = persist_accessibility_mode(AccessibilityMode::On, Some(&path)).unwrap();
        assert_eq!(saved, path);

        let reloaded: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap())
            .expect("valid persisted JSON");
        assert_eq!(reloaded["other"]["keep"], Value::Bool(true));
        assert_eq!(reloaded["tui"]["theme"], Value::String("dark".to_string()));
        assert_eq!(
            reloaded["tui"]["accessibilityMode"],
            Value::String("on".to_string())
        );
    }

    #[test]
    fn persist_rejects_malformed_json_without_destroying_it() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        let before = b"{ not json";
        std::fs::write(&path, before).unwrap();

        let error = persist_accessibility_mode(AccessibilityMode::Off, Some(&path)).unwrap_err();
        assert_eq!(error.stage, config_file::ConfigFileStage::ValidateRoot);
        assert_eq!(std::fs::read(&path).unwrap(), before);
    }
}
