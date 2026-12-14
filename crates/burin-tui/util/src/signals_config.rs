//! Machine-global signal settings: whether this machine's sessions take
//! ambient signals (main went red, a production alert fired) and which ones.
//!
//! The block lives under a TOP-LEVEL `signals` key in `~/.burin/config.json`.
//! The macOS app decodes the same shape (`SignalsSettings.swift`), and both
//! decoders load `test-fixtures/signals-config.canonical.json` so a field one
//! side adds cannot be dropped when the other re-encodes the file.
//!
//! Hosts resolve this block outside the Harn sandbox and inject it as the typed
//! `signals` pipeline input; the pipeline owns validation (quiet-hours syntax)
//! and maps it onto the session registry's acceptance policy.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

use crate::paths;

const CONFIG_FILE: &str = "config.json";
const SIGNALS_KEY: &str = "signals";

fn default_dispatch_interval() -> u32 {
    60
}

/// The least severe signal a session takes.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SignalSeverity {
    #[default]
    Info,
    Warning,
    Urgent,
}

impl SignalSeverity {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Info => "info",
            Self::Warning => "warning",
            Self::Urgent => "urgent",
        }
    }
}

/// Where a signal goes when no running session works in its repository.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SignalFallback {
    #[default]
    MostRecentSession,
    None,
}

impl SignalFallback {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::MostRecentSession => "mostRecentSession",
            Self::None => "none",
        }
    }
}

/// Local `HH:MM` bounds. Kept as strings: the pipeline validates them once.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuietHours {
    #[serde(default)]
    pub start: Option<String>,
    #[serde(default)]
    pub end: Option<String>,
}

/// The full `signals` config block.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SignalsConfig {
    #[serde(default = "default_dispatch_interval")]
    pub dispatch_interval_seconds: u32,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub show_in_transcript: bool,
    #[serde(default)]
    pub minimum_severity: SignalSeverity,
    #[serde(default)]
    pub muted_monitors: Vec<String>,
    #[serde(default)]
    pub quiet_hours: QuietHours,
    #[serde(default)]
    pub fallback: SignalFallback,
}

impl Default for SignalsConfig {
    fn default() -> Self {
        Self {
            dispatch_interval_seconds: default_dispatch_interval(),
            enabled: true,
            show_in_transcript: false,
            minimum_severity: SignalSeverity::default(),
            muted_monitors: Vec::new(),
            quiet_hours: QuietHours::default(),
            fallback: SignalFallback::default(),
        }
    }
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> SignalsConfig {
    config_path()
        .map(|path| load_from_path(&path))
        .unwrap_or_default()
}

pub fn load_from_path(path: &Path) -> SignalsConfig {
    let Ok(raw) = burin_tui_durable_file::read_to_string(path) else {
        return SignalsConfig::default();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(&raw) else {
        return SignalsConfig::default();
    };
    parsed
        .get(SIGNALS_KEY)
        .cloned()
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default()
}

/// The `runtime.pipeline_input` overlay: one `signals` object with the
/// `llm_pipeline_input.json` field names. Swift's `SignalsSettings` emits the
/// same object; the canonical fixture test holds both to one projection.
pub fn signals_pipeline_input_overlay(config: &SignalsConfig) -> Map<String, Value> {
    let mut overlay = Map::new();
    overlay.insert(
        "signals".to_string(),
        json!({
            "enabled": config.enabled,
            "show_in_transcript": config.show_in_transcript,
            "minimum_severity": config.minimum_severity.as_str(),
            "muted_monitors": config.muted_monitors,
            "quiet_hours": {
                "start": config.quiet_hours.start,
                "end": config.quiet_hours.end,
            },
            "fallback": config.fallback.as_str(),
        }),
    );
    overlay
}

fn default_true() -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../test-fixtures/signals-config.canonical.json"
    );

    #[test]
    fn absent_or_unreadable_config_takes_signals_with_defaults() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        assert_eq!(load_from_path(&path), SignalsConfig::default());
        std::fs::write(&path, "{ not json").expect("write");
        assert_eq!(load_from_path(&path), SignalsConfig::default());
        std::fs::write(
            &path,
            json!({"signals": {"showInTranscript": true}}).to_string(),
        )
        .expect("write");
        let partial = load_from_path(&path);
        assert!(partial.enabled && partial.show_in_transcript);
    }

    /// Rust and Swift decode the same block but cannot share code. Both load
    /// this fixture, assert every field is non-default, and re-encode it
    /// byte-for-byte, so a rename or dropped field fails here instead of in a
    /// person's config file. The projected pipeline input is pinned the same way.
    #[test]
    fn canonical_fixture_round_trips_and_projects_every_field() {
        let raw = std::fs::read_to_string(FIXTURE).expect("read fixture");
        let fixture: Value = serde_json::from_str(&raw).expect("parse fixture");
        let config: SignalsConfig =
            serde_json::from_value(fixture["config"].clone()).expect("decode fixture");
        assert!(!config.enabled);
        assert!(config.show_in_transcript);
        assert_eq!(config.minimum_severity, SignalSeverity::Warning);
        assert_eq!(config.fallback, SignalFallback::None);
        assert_eq!(serde_json::to_value(&config).unwrap(), fixture["config"]);
        assert_eq!(
            Value::Object(signals_pipeline_input_overlay(&config)),
            fixture["pipelineInput"]
        );
    }
}
