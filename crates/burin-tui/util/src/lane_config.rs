//! Machine-global policy for autonomous TUI lane sessions.
//!
//! The policy lives under the top-level `lane` key in `~/.burin/config.json`.
//! Lane execution is intentionally opt-in and fail-closed: malformed or absent
//! configuration loads as disabled, while `/lane start` persists one complete,
//! typed policy before arming the runtime.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config_file::{self, ConfigFileError};
use crate::paths;

const CONFIG_FILE: &str = "config.json";
const LANE_KEY: &str = "lane";

pub const DEFAULT_INTERVAL_SECONDS: u64 = 300;
pub const DEFAULT_MAX_CONTINUATIONS_PER_HOUR: u32 = 12;
pub const DEFAULT_SPEND_CAP_USD: f64 = 50.0;

/// Persisted lane policy. Unknown future fields are ignored on read.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LaneConfig {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub charter_path: String,
    #[serde(default = "default_interval_seconds")]
    pub interval_seconds: u64,
    #[serde(default = "default_max_continuations_per_hour")]
    pub max_continuations_per_hour: u32,
    #[serde(default = "default_spend_cap_usd")]
    pub spend_cap_usd: f64,
    /// Optional canonical peer/session recipient for a deterministic offboard
    /// receipt. Local-only lanes may omit it and still retain the durable lane
    /// receipt plus desktop notification.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offboard_recipient: Option<String>,
}

impl Default for LaneConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            charter_path: String::new(),
            interval_seconds: DEFAULT_INTERVAL_SECONDS,
            max_continuations_per_hour: DEFAULT_MAX_CONTINUATIONS_PER_HOUR,
            spend_cap_usd: DEFAULT_SPEND_CAP_USD,
            offboard_recipient: None,
        }
    }
}

impl LaneConfig {
    pub fn validate(&self) -> Result<(), String> {
        if self.enabled && self.charter_path.trim().is_empty() {
            return Err("lane charter path is empty".to_string());
        }
        if self.interval_seconds == 0 {
            return Err("lane interval must be greater than zero".to_string());
        }
        if self.max_continuations_per_hour == 0 {
            return Err("lane continuation limit must be greater than zero".to_string());
        }
        if !self.spend_cap_usd.is_finite() || self.spend_cap_usd <= 0.0 {
            return Err("lane spend cap must be a finite positive number".to_string());
        }
        Ok(())
    }
}

pub struct ConfigMutation {
    pub config: LaneConfig,
    pub path: PathBuf,
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> LaneConfig {
    config_path()
        .as_deref()
        .map(load_from_path)
        .unwrap_or_default()
}

pub fn load_from_path(path: &Path) -> LaneConfig {
    let parsed = burin_tui_durable_file::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok());
    parsed
        .and_then(|value| value.get(LANE_KEY).cloned())
        .and_then(|value| serde_json::from_value(value).ok())
        .filter(|config: &LaneConfig| config.validate().is_ok())
        .unwrap_or_default()
}

pub fn update_at_path(
    path: &Path,
    mutate: impl FnOnce(&mut LaneConfig),
) -> Result<ConfigMutation, ConfigFileError> {
    let config = config_file::update_subtree(path, &[LANE_KEY], mutate)?;
    Ok(ConfigMutation {
        config,
        path: path.to_path_buf(),
    })
}

fn default_interval_seconds() -> u64 {
    DEFAULT_INTERVAL_SECONDS
}

fn default_max_continuations_per_hour() -> u32 {
    DEFAULT_MAX_CONTINUATIONS_PER_HOUR
}

fn default_spend_cap_usd() -> f64 {
    DEFAULT_SPEND_CAP_USD
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn partial_config_uses_safe_defaults() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            r#"{"lane":{"enabled":true,"charterPath":"/tmp/charter.md"}}"#,
        )
        .expect("write");

        let config = load_from_path(&path);
        assert!(config.enabled);
        assert_eq!(config.interval_seconds, DEFAULT_INTERVAL_SECONDS);
        assert_eq!(config.spend_cap_usd, DEFAULT_SPEND_CAP_USD);
    }

    #[test]
    fn invalid_enabled_policy_fails_closed() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            r#"{"lane":{"enabled":true,"charterPath":"","intervalSeconds":0}}"#,
        )
        .expect("write");

        assert_eq!(load_from_path(&path), LaneConfig::default());
    }

    #[test]
    fn mutation_preserves_unrelated_config() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(&path, r#"{"notifications":{"enabled":true}}"#).expect("write");

        update_at_path(&path, |config| {
            config.enabled = true;
            config.charter_path = "/tmp/charter.md".to_string();
        })
        .expect("update");

        let root: Value =
            serde_json::from_str(&std::fs::read_to_string(path).expect("read")).expect("json");
        assert_eq!(root["notifications"]["enabled"], true);
        assert_eq!(root["lane"]["charterPath"], "/tmp/charter.md");
    }
}
