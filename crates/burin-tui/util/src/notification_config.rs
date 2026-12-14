//! Machine-global turn-end / needs-input notification settings for the TUI.
//!
//! These preferences let a user know when a TUI session finished a turn or is
//! waiting for input. They persist under a TOP-LEVEL `notifications` key in
//! `~/.burin/config.json` (a sibling of the existing `tui` key), because the
//! preference is machine-global rather than per-session. The macOS app reads the
//! same file and key shape, so the schema here is the single source of truth:
//! `camelCase` keys, `#[serde(default)]` on every field, and lenient decoding of
//! partial/unknown JSON.
//!
//! Load/persist mirrors [`crate::session_config`]: `load_from_path`,
//! `persist_at_path`, and `update_at_path` merge into the existing config root
//! so unrelated keys are preserved.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config_file::{self, ConfigFileError};
use crate::paths;

const CONFIG_FILE: &str = "config.json";
const NOTIFICATIONS_KEY: &str = "notifications";

/// A single notifiable moment in the agent loop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotificationEvent {
    /// A turn completed successfully.
    TurnComplete,
    /// A turn ended in an error / engine failure.
    Failed,
    /// The agent parked waiting for the user (e.g. a permission prompt).
    NeedsInput,
}

impl NotificationEvent {
    /// Human-facing label used in confirmation messages.
    pub fn label(self) -> &'static str {
        match self {
            Self::TurnComplete => "turn complete",
            Self::Failed => "failed",
            Self::NeedsInput => "needs input",
        }
    }
}

/// Which lifecycle events may fire a notification.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NotificationEvents {
    #[serde(default = "default_true")]
    pub turn_complete: bool,
    #[serde(default = "default_true")]
    pub needs_input: bool,
    #[serde(default = "default_true")]
    pub failed: bool,
}

impl Default for NotificationEvents {
    fn default() -> Self {
        Self {
            turn_complete: true,
            needs_input: true,
            failed: true,
        }
    }
}

impl NotificationEvents {
    fn enabled_for(&self, event: NotificationEvent) -> bool {
        match event {
            NotificationEvent::TurnComplete => self.turn_complete,
            NotificationEvent::Failed => self.failed,
            NotificationEvent::NeedsInput => self.needs_input,
        }
    }
}

/// Which delivery channels are permitted.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NotificationChannels {
    /// A desktop toast (OSC 9 over the terminal, falling back to a native OS
    /// notification).
    #[serde(default = "default_true")]
    pub desktop: bool,
    /// A sound hint alongside the desktop toast.
    #[serde(default = "default_true")]
    pub sound: bool,
    /// The terminal bell (`\x07`).
    #[serde(default)]
    pub bell: bool,
}

impl Default for NotificationChannels {
    fn default() -> Self {
        Self {
            desktop: true,
            sound: true,
            bell: false,
        }
    }
}

/// The optional LLM turn-summary feature. When `enabled`, a fired notification's
/// generic body is replaced with a one-line headline from the shared
/// `oneshot/notification-summary` pipeline (routed via `model`, `auto` = resolve
/// in Harn). Any failure degrades silently to the plain notification.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NotificationSummary {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default = "default_summary_model")]
    pub model: String,
}

impl Default for NotificationSummary {
    fn default() -> Self {
        Self {
            enabled: false,
            model: default_summary_model(),
        }
    }
}

/// The full `notifications` config block. Default is disabled so nothing changes
/// for existing users until they opt in.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NotificationConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub events: NotificationEvents,
    #[serde(default)]
    pub channels: NotificationChannels,
    #[serde(default = "default_true")]
    pub only_when_unfocused: bool,
    #[serde(default)]
    pub min_turn_seconds: u64,
    #[serde(default)]
    pub summary: NotificationSummary,
}

impl Default for NotificationConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            events: NotificationEvents::default(),
            channels: NotificationChannels::default(),
            only_when_unfocused: true,
            min_turn_seconds: 0,
            summary: NotificationSummary::default(),
        }
    }
}

impl NotificationConfig {
    /// Whether `event` should fire a notification given the current terminal
    /// focus state.
    ///
    /// `focused` is whether the terminal currently has focus. When
    /// `only_when_unfocused` is set, `TurnComplete`/`Failed` are suppressed while
    /// focused (the user is already looking). `NeedsInput` is never suppressed by
    /// focus: a parked prompt blocks progress even if the user is looking
    /// elsewhere in the same window.
    pub fn should_notify(&self, event: NotificationEvent, focused: bool) -> bool {
        if !self.enabled || !self.events.enabled_for(event) {
            return false;
        }
        if self.only_when_unfocused
            && focused
            && matches!(
                event,
                NotificationEvent::TurnComplete | NotificationEvent::Failed
            )
        {
            return false;
        }
        true
    }

    /// Whether the elapsed turn duration clears the `min_turn_seconds` floor.
    /// Needs-input is exempt (a parked prompt is worth surfacing immediately).
    pub fn passes_min_turn(&self, event: NotificationEvent, elapsed_secs: u64) -> bool {
        if matches!(event, NotificationEvent::NeedsInput) {
            return true;
        }
        elapsed_secs >= self.min_turn_seconds
    }
}

/// A persisted mutation result, mirroring `session_config::ConfigMutation`.
pub struct ConfigMutation {
    pub config: NotificationConfig,
    pub path: PathBuf,
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> NotificationConfig {
    let Some(path) = config_path() else {
        return NotificationConfig::default();
    };
    load_from_path(&path)
}

pub fn load_from_path(path: &Path) -> NotificationConfig {
    let raw = match burin_tui_durable_file::read_to_string(path) {
        Ok(raw) => raw,
        Err(_) => return NotificationConfig::default(),
    };
    let parsed = match serde_json::from_str::<Value>(&raw) {
        Ok(value) => value,
        Err(_) => return NotificationConfig::default(),
    };
    parsed
        .get(NOTIFICATIONS_KEY)
        .cloned()
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default()
}

pub fn update(
    mutate: impl FnOnce(&mut NotificationConfig),
) -> Result<ConfigMutation, ConfigFileError> {
    let path = config_path()
        .ok_or_else(|| config_file::missing_path_error("could not resolve ~/.burin/config.json"))?;
    update_at_path(&path, mutate)
}

pub fn update_at_path(
    path: &Path,
    mutate: impl FnOnce(&mut NotificationConfig),
) -> Result<ConfigMutation, ConfigFileError> {
    let config = config_file::update_subtree(path, &[NOTIFICATIONS_KEY], mutate)?;
    Ok(ConfigMutation {
        config,
        path: path.to_path_buf(),
    })
}

pub fn persist_at_path(path: &Path, config: &NotificationConfig) -> Result<(), ConfigFileError> {
    config_file::update_subtree(path, &[NOTIFICATIONS_KEY], |current| {
        *current = config.clone();
    })
    .map(|_| ())
}

fn default_true() -> bool {
    true
}

fn default_summary_model() -> String {
    "auto".to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Rust ⇄ Swift parity lock. `NotificationConfig` (here) and Swift's
    /// `NotificationSettings` (`Sources/BurinCore/Settings/NotificationSettings.swift`)
    /// decode the SAME top-level `notifications` document but cannot share code.
    /// Both load this one committed fixture and assert every field decodes to its
    /// non-default canonical value, so a key rename / dropped field on either side
    /// fails a test instead of silently drifting. Keep the Swift-side loader
    /// pointed at the same path (see the follow-up noted in the DRY PR).
    #[test]
    fn canonical_fixture_round_trips_all_fields() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../test-fixtures/notification-config.canonical.json"
        );
        let raw = std::fs::read_to_string(path).expect("read canonical notification fixture");
        let config: NotificationConfig =
            serde_json::from_str(&raw).expect("decode canonical fixture");
        assert!(config.enabled);
        assert!(config.events.turn_complete);
        assert!(!config.events.needs_input);
        assert!(config.events.failed);
        assert!(config.channels.desktop);
        assert!(!config.channels.sound);
        assert!(config.channels.bell);
        assert!(!config.only_when_unfocused);
        assert_eq!(config.min_turn_seconds, 45);
        assert!(config.summary.enabled);
        assert_eq!(config.summary.model, "claude-haiku");
        // Re-serializing must reproduce the fixture exactly (order-insensitive):
        // proves no field is lost on the wire and the fixture has no stray keys.
        let original: serde_json::Value =
            serde_json::from_str(&raw).expect("reparse fixture as value");
        let round_tripped = serde_json::to_value(&config).expect("reserialize config");
        assert_eq!(round_tripped, original);
    }

    #[test]
    fn notification_event_labels_are_human_readable() {
        assert_eq!(NotificationEvent::TurnComplete.label(), "turn complete");
        assert_eq!(NotificationEvent::Failed.label(), "failed");
        assert_eq!(NotificationEvent::NeedsInput.label(), "needs input");
    }

    #[test]
    fn default_config_is_disabled_and_round_trips() {
        let config = NotificationConfig::default();
        assert!(!config.enabled);
        assert!(config.only_when_unfocused);
        assert_eq!(config.min_turn_seconds, 0);
        assert!(config.events.turn_complete);
        assert!(config.events.needs_input);
        assert!(config.events.failed);
        assert!(config.channels.desktop);
        assert!(config.channels.sound);
        assert!(!config.channels.bell);
        assert!(!config.summary.enabled);
        assert_eq!(config.summary.model, "auto");
        let serialized = serde_json::to_value(&config).expect("serialize defaults");
        assert_eq!(
            serialized["summary"],
            json!({"enabled": config.summary.enabled, "model": config.summary.model})
        );
        let restored: NotificationConfig =
            serde_json::from_value(serialized).expect("deserialize defaults");
        assert_eq!(restored, config);
    }

    #[test]
    fn partial_json_round_trips_with_defaults() {
        // Only `enabled` supplied; everything else falls back to defaults.
        let config: NotificationConfig =
            serde_json::from_value(json!({ "enabled": true })).unwrap();
        assert!(config.enabled);
        assert!(config.events.turn_complete);
        assert!(config.channels.desktop);
        assert!(!config.channels.bell);
        assert_eq!(config.summary.model, "auto");
    }

    #[test]
    fn full_json_round_trips() {
        let config = NotificationConfig {
            enabled: true,
            events: NotificationEvents {
                turn_complete: false,
                needs_input: true,
                failed: false,
            },
            channels: NotificationChannels {
                desktop: false,
                sound: false,
                bell: true,
            },
            only_when_unfocused: false,
            min_turn_seconds: 30,
            summary: NotificationSummary {
                enabled: true,
                model: "sonnet".to_string(),
            },
        };
        let serialized = serde_json::to_value(&config).unwrap();
        // Keys are camelCase and match the shared schema PR2 (Swift) reads.
        assert_eq!(serialized["onlyWhenUnfocused"], json!(false));
        assert_eq!(serialized["minTurnSeconds"], json!(30));
        assert_eq!(serialized["events"]["turnComplete"], json!(false));
        assert_eq!(serialized["channels"]["bell"], json!(true));
        let restored: NotificationConfig = serde_json::from_value(serialized).unwrap();
        assert_eq!(restored, config);
    }

    #[test]
    fn unknown_keys_are_lenient() {
        let config: NotificationConfig = serde_json::from_value(json!({
            "enabled": true,
            "somethingFromTheFuture": 42,
            "events": { "turnComplete": false, "somethingElse": true }
        }))
        .unwrap();
        assert!(config.enabled);
        assert!(!config.events.turn_complete);
        assert!(config.events.needs_input);
    }

    #[test]
    fn should_notify_gating_logic() {
        let mut config = NotificationConfig {
            enabled: true,
            only_when_unfocused: true,
            ..Default::default()
        };

        // Disabled globally -> nothing fires.
        config.enabled = false;
        assert!(!config.should_notify(NotificationEvent::TurnComplete, false));
        config.enabled = true;

        // turnComplete / failed suppressed when focused + onlyWhenUnfocused.
        assert!(!config.should_notify(NotificationEvent::TurnComplete, true));
        assert!(!config.should_notify(NotificationEvent::Failed, true));
        // ... but fire when unfocused.
        assert!(config.should_notify(NotificationEvent::TurnComplete, false));
        assert!(config.should_notify(NotificationEvent::Failed, false));

        // needsInput is NOT suppressed by focus.
        assert!(config.should_notify(NotificationEvent::NeedsInput, true));
        assert!(config.should_notify(NotificationEvent::NeedsInput, false));

        // With onlyWhenUnfocused off, focus no longer suppresses.
        config.only_when_unfocused = false;
        assert!(config.should_notify(NotificationEvent::TurnComplete, true));

        // Per-event flags gate independently.
        config.events.turn_complete = false;
        assert!(!config.should_notify(NotificationEvent::TurnComplete, false));
        assert!(config.should_notify(NotificationEvent::Failed, false));
    }

    #[test]
    fn min_turn_floor_exempts_needs_input() {
        let config = NotificationConfig {
            enabled: true,
            min_turn_seconds: 10,
            ..Default::default()
        };
        assert!(!config.passes_min_turn(NotificationEvent::TurnComplete, 5));
        assert!(config.passes_min_turn(NotificationEvent::TurnComplete, 10));
        // Needs-input ignores the floor.
        assert!(config.passes_min_turn(NotificationEvent::NeedsInput, 0));
    }

    #[test]
    fn persist_merges_into_existing_root_and_preserves_keys() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            json!({
                "other": true,
                "tui": { "accessibilityMode": "auto" }
            })
            .to_string(),
        )
        .unwrap();

        update_at_path(&path, |config| {
            config.enabled = true;
            config.channels.bell = true;
        })
        .unwrap();

        let raw: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        // Unrelated keys survive.
        assert_eq!(raw["other"], json!(true));
        assert_eq!(raw["tui"]["accessibilityMode"], json!("auto"));
        // notifications is a top-level sibling of `tui`, camelCase.
        assert_eq!(raw["notifications"]["enabled"], json!(true));
        assert_eq!(raw["notifications"]["channels"]["bell"], json!(true));
        assert_eq!(raw["notifications"]["onlyWhenUnfocused"], json!(true));

        // Round-trips back through load.
        let reloaded = load_from_path(&path);
        assert!(reloaded.enabled);
        assert!(reloaded.channels.bell);
    }

    #[test]
    fn load_from_missing_file_is_default() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("does-not-exist.json");
        assert_eq!(load_from_path(&path), NotificationConfig::default());
    }

    /// Cross-language schema drift guard. The shared fixture sets EVERY field to
    /// a non-default value and is decoded by BOTH hosts (this test and the Swift
    /// `NotificationSettingsTests.testSharedFixtureRoundTripsEveryFieldToNonDefaults`).
    /// If the Rust schema drifts from the fixture — or from the Swift twin that
    /// reads the same file — this round-trip fails until they are re-synced.
    #[test]
    fn shared_fixture_round_trips_every_field_to_non_defaults() {
        let path = std::path::Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../Sources/BurinCore/Resources/notifications-config.fixture.json"
        ));
        let config = load_from_path(path);
        assert!(config.enabled);
        assert!(!config.events.turn_complete);
        assert!(!config.events.needs_input);
        assert!(!config.events.failed);
        assert!(!config.channels.desktop);
        assert!(!config.channels.sound);
        assert!(config.channels.bell);
        assert!(!config.only_when_unfocused);
        assert_eq!(config.min_turn_seconds, 42);
        assert!(config.summary.enabled);
        assert_eq!(config.summary.model, "sonnet");
    }
}
