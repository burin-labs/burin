//! Shared machine-global model selection for IDE, TUI, and headless.
//!
//! This top-level `modelSelection` subtree is deliberately not TUI-owned. Swift
//! and Rust both mutate it through the shared locked typed-delta transaction so
//! sibling and future fields survive either writer.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config_file::{self, ConfigFileError};
use crate::paths;

pub const PROVIDER_ENV: &str = "HARN_LLM_PROVIDER";
pub const MODEL_ENV: &str = "HARN_LLM_MODEL";

const CONFIG_FILE: &str = "config.json";
const ROOT_KEY: &str = "modelSelection";

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ModelSelectionPreference {
    #[default]
    Automatic,
    User,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelSelectionConfig {
    pub provider: String,
    pub model_id: String,
    pub preference: ModelSelectionPreference,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_effort: Option<String>,
}

impl ModelSelectionConfig {
    pub fn new(
        provider: impl Into<String>,
        model_id: impl Into<String>,
        preference: ModelSelectionPreference,
        reasoning_effort: Option<&str>,
    ) -> Option<Self> {
        let provider = non_empty(provider.into())?;
        let model_id = non_empty(model_id.into())?;
        Some(Self {
            provider,
            model_id,
            preference,
            reasoning_effort: reasoning_effort.and_then(|value| non_empty(value.to_string())),
        })
    }

    pub fn explicit(
        provider: impl Into<String>,
        model_id: impl Into<String>,
        reasoning_effort: Option<&str>,
    ) -> Option<Self> {
        Self::new(
            provider,
            model_id,
            ModelSelectionPreference::User,
            reasoning_effort,
        )
    }

    fn normalized(self) -> Option<Self> {
        Self::new(
            self.provider,
            self.model_id,
            self.preference,
            self.reasoning_effort.as_deref(),
        )
    }

    pub fn explicit_selector(&self) -> Option<String> {
        (self.preference == ModelSelectionPreference::User)
            .then(|| format!("{}:{}", self.provider, self.model_id))
    }

    pub fn reasoning_effort_for(&self, provider: &str, model_id: &str) -> Option<&str> {
        (self.preference == ModelSelectionPreference::User
            && self.provider == provider
            && self.model_id == model_id)
            .then_some(self.reasoning_effort.as_deref())
            .flatten()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ModelSelectionLoadResult {
    Absent,
    Value(ModelSelectionConfig),
    Invalid,
}

impl ModelSelectionLoadResult {
    pub fn reasoning_effort(&self, provider: &str, model_id: &str) -> Option<&str> {
        match self {
            Self::Value(selection) => selection.reasoning_effort_for(provider, model_id),
            Self::Absent | Self::Invalid => None,
        }
    }
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> ModelSelectionLoadResult {
    let Some(path) = config_path() else {
        return ModelSelectionLoadResult::Absent;
    };
    load_from_path(&path)
}

pub fn load_from_path(path: &Path) -> ModelSelectionLoadResult {
    let raw = match burin_tui_durable_file::read_to_string(path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return ModelSelectionLoadResult::Absent;
        }
        Err(_) => return ModelSelectionLoadResult::Invalid,
    };
    let root = match serde_json::from_str::<Value>(&raw) {
        Ok(Value::Object(root)) => root,
        _ => return ModelSelectionLoadResult::Invalid,
    };
    let Some(value) = root.get(ROOT_KEY).cloned() else {
        return ModelSelectionLoadResult::Absent;
    };
    match serde_json::from_value::<ModelSelectionConfig>(value)
        .ok()
        .and_then(ModelSelectionConfig::normalized)
    {
        Some(selection) => ModelSelectionLoadResult::Value(selection),
        None => ModelSelectionLoadResult::Invalid,
    }
}

pub fn persist_at_path(
    path: &Path,
    selection: &ModelSelectionConfig,
) -> Result<ModelSelectionConfig, ConfigFileError> {
    config_file::update_subtree(path, &[ROOT_KEY], |current: &mut ModelSelectionConfig| {
        *current = selection.clone();
    })
}

pub fn apply_persisted_process_environment() {
    let ModelSelectionLoadResult::Value(selection) = load() else {
        return;
    };
    apply_process_environment(&selection);
}

pub fn load_and_apply_process_environment() -> ModelSelectionLoadResult {
    let selection = load();
    if let ModelSelectionLoadResult::Value(value) = &selection {
        apply_process_environment(value);
    }
    selection
}

/// Apply only an explicit saved choice. Existing environment pins win, and an
/// automatic preference leaves provider-catalog default resolution in charge.
pub fn apply_process_environment(selection: &ModelSelectionConfig) {
    let Some(selector) = selection.explicit_selector() else {
        return;
    };
    if non_empty_env(PROVIDER_ENV) || non_empty_env(MODEL_ENV) {
        return;
    }
    let Some((provider, model)) = selector.split_once(':') else {
        return;
    };
    std::env::set_var(PROVIDER_ENV, provider);
    std::env::set_var(MODEL_ENV, model);
}

pub fn persisted_reasoning_effort(provider: &str, model_id: &str) -> Option<String> {
    let ModelSelectionLoadResult::Value(selection) = load() else {
        return None;
    };
    selection
        .reasoning_effort_for(provider, model_id)
        .map(str::to_string)
}

fn non_empty(value: String) -> Option<String> {
    let value = value.trim().to_string();
    (!value.is_empty()).then_some(value)
}

fn non_empty_env(name: &str) -> bool {
    std::env::var(name)
        .ok()
        .is_some_and(|value| !value.trim().is_empty())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::test_env::EnvGuard;

    #[test]
    fn absent_and_invalid_are_distinct() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("config.json");
        assert_eq!(load_from_path(&path), ModelSelectionLoadResult::Absent);
        std::fs::write(&path, r#"{"modelSelection":{"provider":"openai"}}"#).unwrap();
        assert_eq!(load_from_path(&path), ModelSelectionLoadResult::Invalid);
    }

    #[test]
    fn typed_delta_preserves_siblings_and_future_fields() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("config.json");
        std::fs::write(
            &path,
            json!({
                "tui": { "session": { "conversationLanguage": "fr" } },
                "modelSelection": {
                    "provider": "ollama",
                    "modelId": "old",
                    "preference": "user",
                    "futureField": { "keep": true }
                }
            })
            .to_string(),
        )
        .unwrap();
        let selection =
            ModelSelectionConfig::explicit("openai", "gpt-5.6-sol", Some("high")).unwrap();

        persist_at_path(&path, &selection).unwrap();

        assert_eq!(
            load_from_path(&path),
            ModelSelectionLoadResult::Value(selection)
        );
        let root: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        assert_eq!(root["tui"]["session"]["conversationLanguage"], "fr");
        assert_eq!(root["modelSelection"]["futureField"]["keep"], true);
    }

    #[test]
    fn explicit_selection_applies_only_without_an_environment_pin() {
        let _guard = EnvGuard::new(&[PROVIDER_ENV, MODEL_ENV]);
        let selection =
            ModelSelectionConfig::explicit("openai", "gpt-5.6-sol", Some("high")).unwrap();
        apply_process_environment(&selection);
        assert_eq!(std::env::var(PROVIDER_ENV).as_deref(), Ok("openai"));
        assert_eq!(std::env::var(MODEL_ENV).as_deref(), Ok("gpt-5.6-sol"));

        std::env::set_var(PROVIDER_ENV, "anthropic");
        std::env::set_var(MODEL_ENV, "claude-opus-4-8");
        apply_process_environment(&selection);
        assert_eq!(std::env::var(PROVIDER_ENV).as_deref(), Ok("anthropic"));
        assert_eq!(std::env::var(MODEL_ENV).as_deref(), Ok("claude-opus-4-8"));
    }

    #[test]
    fn shared_fixture_round_trips_every_field() {
        let path = Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../Sources/BurinCore/Resources/model-selection-config.fixture.json"
        ));
        let expected =
            ModelSelectionConfig::explicit("openai", "gpt-5.6-sol", Some("high")).unwrap();
        assert_eq!(
            load_from_path(path),
            ModelSelectionLoadResult::Value(expected)
        );
    }
}
