//! Machine-global session-naming settings.
//!
//! Sessions get a name so a person can tell one tab from another. Who writes
//! that name is a user preference, and it persists under a TOP-LEVEL
//! `sessionTitles` key in `~/.burin/config.json`, a sibling of `notifications`
//! and `tui`, because the preference is machine-global rather than per-session.
//!
//! The macOS app reads the same file and the same key shape, so this schema is
//! the single source of truth: `camelCase` keys, `#[serde(default)]` on every
//! field, and lenient decoding of partial or unknown JSON. A committed fixture
//! locks both decoders together (see the test at the bottom), because
//! `config.json` is re-encoded whole by both surfaces: a field one side adds and
//! the other does not know about is dropped on the other side's next write.
//!
//! Load and persist mirror [`crate::notification_config`]: `load_from_path`,
//! `persist_at_path`, and `update_at_path` merge into the existing config root
//! so unrelated keys survive.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config_file::{self, ConfigFileError};
use crate::paths;

const CONFIG_FILE: &str = "config.json";
const SESSION_TITLES_KEY: &str = "sessionTitles";

/// Who names a session.
///
/// The names are the user's vocabulary, not the mechanism's: the settings UI
/// renders these as "Name sessions from the work", "Name sessions on this
/// device", and "Use my first line".
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionTitleMode {
    /// Name the session from what the work turned out to be, once it settles,
    /// keeping the name different from its siblings. Runs the shared
    /// `oneshot/title-gen` pipeline on the cheap-model ladder.
    #[default]
    Smart,
    /// Name the session using an on-device model only, so nothing leaves the
    /// machine. Only macOS ships one; every other surface has no on-device
    /// model and therefore keeps the deterministic first-line name. See
    /// [`SessionTitleMode::generates_via_pipeline`].
    Instant,
    /// Never generate a name. The session keeps the deterministic name derived
    /// from the opening message.
    Off,
}

impl SessionTitleMode {
    /// Whether this mode runs the shared `oneshot/title-gen` pipeline.
    ///
    /// `Instant` returns false here deliberately. It promises the name never
    /// leaves the device, and this crate has no on-device model, so running the
    /// pipeline would break the promise rather than honor the setting. On a
    /// surface with no on-device namer, `Instant` and `Off` produce the same
    /// deterministic name, which is what the setting's help text says.
    pub fn generates_via_pipeline(self) -> bool {
        matches!(self, Self::Smart)
    }
}

/// The full `sessionTitles` config block.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionTitleConfig {
    #[serde(default)]
    pub mode: SessionTitleMode,
    /// Model alias for the naming call. `auto` lets Harn resolve the cheapest
    /// reachable route; a concrete alias pins it.
    #[serde(default = "default_model")]
    pub model: String,
}

/// Hand-written rather than derived: `#[serde(default = "default_model")]` only
/// fills a field ABSENT FROM JSON. A derived `Default` would hand in-process
/// callers an empty model string, which resolves to no route at all.
impl Default for SessionTitleConfig {
    fn default() -> Self {
        Self {
            mode: SessionTitleMode::default(),
            model: default_model(),
        }
    }
}

impl SessionTitleConfig {
    /// Whether a generated name should be requested for a session at all.
    pub fn generates_via_pipeline(&self) -> bool {
        self.mode.generates_via_pipeline()
    }
}

/// A persisted mutation result, mirroring `notification_config::ConfigMutation`.
pub struct ConfigMutation {
    pub config: SessionTitleConfig,
    pub path: PathBuf,
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> SessionTitleConfig {
    let Some(path) = config_path() else {
        return SessionTitleConfig::default();
    };
    load_from_path(&path)
}

pub fn load_from_path(path: &Path) -> SessionTitleConfig {
    let Ok(raw) = burin_tui_durable_file::read_to_string(path) else {
        return SessionTitleConfig::default();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
        return SessionTitleConfig::default();
    };
    parsed
        .get(SESSION_TITLES_KEY)
        .cloned()
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default()
}

pub fn update(
    mutate: impl FnOnce(&mut SessionTitleConfig),
) -> Result<ConfigMutation, ConfigFileError> {
    let path = config_path()
        .ok_or_else(|| config_file::missing_path_error("could not resolve ~/.burin/config.json"))?;
    update_at_path(&path, mutate)
}

pub fn update_at_path(
    path: &Path,
    mutate: impl FnOnce(&mut SessionTitleConfig),
) -> Result<ConfigMutation, ConfigFileError> {
    let config = config_file::update_subtree(path, &[SESSION_TITLES_KEY], mutate)?;
    Ok(ConfigMutation {
        config,
        path: path.to_path_buf(),
    })
}

pub fn persist_at_path(path: &Path, config: &SessionTitleConfig) -> Result<(), ConfigFileError> {
    config_file::update_subtree(path, &[SESSION_TITLES_KEY], |current| {
        *current = config.clone();
    })
    .map(|_| ())
}

fn default_model() -> String {
    "auto".to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn default_mode_names_sessions_from_the_work() {
        let config = SessionTitleConfig::default();
        assert_eq!(config.mode, SessionTitleMode::Smart);
        assert_eq!(config.model, "auto");
        assert!(config.generates_via_pipeline());
    }

    #[test]
    fn only_smart_mode_reaches_the_pipeline() {
        assert!(SessionTitleMode::Smart.generates_via_pipeline());
        // Instant promises the name never leaves the device, and this crate has
        // no on-device namer. Running the pipeline here would break that
        // promise, so it must not.
        assert!(!SessionTitleMode::Instant.generates_via_pipeline());
        assert!(!SessionTitleMode::Off.generates_via_pipeline());
    }

    #[test]
    fn absent_or_unreadable_config_falls_back_to_the_default() {
        let dir = tempfile::tempdir().expect("tempdir");
        let missing = dir.path().join("config.json");
        assert_eq!(load_from_path(&missing), SessionTitleConfig::default());
        std::fs::write(&missing, "{ not json").expect("write");
        assert_eq!(load_from_path(&missing), SessionTitleConfig::default());
        std::fs::write(&missing, json!({"tui": {}}).to_string()).expect("write");
        assert_eq!(load_from_path(&missing), SessionTitleConfig::default());
    }

    #[test]
    fn writing_the_block_preserves_unrelated_config_keys() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            json!({"tui": {"theme": "dark"}, "notifications": {"enabled": true}}).to_string(),
        )
        .expect("seed config");
        persist_at_path(
            &path,
            &SessionTitleConfig {
                mode: SessionTitleMode::Off,
                model: "auto".to_string(),
            },
        )
        .expect("persist");
        let raw: Value =
            serde_json::from_str(&std::fs::read_to_string(&path).expect("read")).expect("parse");
        assert_eq!(raw["tui"]["theme"], "dark");
        assert_eq!(raw["notifications"]["enabled"], true);
        assert_eq!(raw["sessionTitles"]["mode"], "off");
        assert_eq!(load_from_path(&path).mode, SessionTitleMode::Off);
    }

    /// Rust and Swift parity lock. `SessionTitleConfig` (here) and Swift's
    /// `SessionTitleSettings` decode the SAME top-level `sessionTitles`
    /// document but cannot share code. Both load this one committed fixture and
    /// assert every field decodes to its non-default canonical value, so a key
    /// rename or a dropped field on either side fails a test instead of
    /// silently drifting the next time that surface re-encodes `config.json`.
    #[test]
    fn canonical_fixture_round_trips_all_fields() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../test-fixtures/session-title-config.canonical.json"
        );
        let raw = std::fs::read_to_string(path).expect("read canonical session-title fixture");
        let config: SessionTitleConfig =
            serde_json::from_str(&raw).expect("decode canonical fixture");
        assert_eq!(config.mode, SessionTitleMode::Instant);
        assert_eq!(config.model, "claude-haiku");
        // Re-serializing must reproduce the fixture exactly (order-insensitive):
        // proves no field is lost on the wire and the fixture has no stray keys.
        let original: Value = serde_json::from_str(&raw).expect("reparse fixture as value");
        let round_tripped = serde_json::to_value(&config).expect("reserialize config");
        assert_eq!(round_tripped, original);
    }

    /// The wire spellings are the contract with Swift and with any config file a
    /// user hand-edits. Renaming a variant must fail here, not in the field.
    #[test]
    fn mode_wire_spellings_are_stable() {
        for (mode, wire) in [
            (SessionTitleMode::Smart, "smart"),
            (SessionTitleMode::Instant, "instant"),
            (SessionTitleMode::Off, "off"),
        ] {
            assert_eq!(serde_json::to_value(mode).expect("encode"), json!(wire));
            assert_eq!(
                serde_json::from_value::<SessionTitleMode>(json!(wire)).expect("decode"),
                mode
            );
        }
    }
}
