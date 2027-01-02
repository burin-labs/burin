//! Shared inference destination ceiling from `~/.burin/config.json`.
//! The native host reads and writes the same top-level `privacy` block.
//! Before a person saves a destination choice, inference stays local.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::config_file::{self, ConfigFileError};
use crate::paths;

const ROOT_KEY: &str = "privacy";

// The destination and its disclosure are owned by the first-run contract both
// hosts share; this module owns only how the profile is stored.
pub use burin_host_core::first_run::{InferenceReach, INFERENCE_DISCLOSURE};

/// One explicit preference edit; concurrent changes to other leaves survive.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PrivacyProfileEdit {
    Destination(InferenceReach),
    TrainingDiscounts(bool),
    DiscloseHostedProviders(Vec<String>),
    /// The change is already saved, by another window or another Burin app.
    AlreadySaved,
}

impl PrivacyProfileEdit {
    pub fn apply(self, profile: &mut PrivacyProfile) {
        match self {
            Self::Destination(reach) => {
                profile.inference_reach = reach;
            }
            Self::TrainingDiscounts(allow) => profile.allow_training_discounts = allow,
            Self::DiscloseHostedProviders(_) => {
                profile.inference_reach = InferenceReach::AnyHosted;
            }
            Self::AlreadySaved => {}
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct PrivacyProfile {
    pub inference_reach: InferenceReach,
    pub allow_training_discounts: bool,
}

const DISCLOSURE_KEY: &str = "hostedProviderDisclosure";

pub fn load_disclosed_providers(path: &Path) -> Result<Option<Vec<String>>, InvalidPrivacyProfile> {
    config_file::read_subtree(path, &[DISCLOSURE_KEY]).map_err(|_| InvalidPrivacyProfile)
}

pub fn save_disclosed_providers(
    path: &Path,
    providers: Vec<String>,
) -> Result<Vec<String>, ConfigFileError> {
    config_file::update_subtree(path, &[DISCLOSURE_KEY], |saved: &mut Vec<String>| {
        saved.extend(providers);
        saved.sort();
        saved.dedup();
    })
}

pub fn record_disclosed_providers(
    path: Option<&Path>,
    providers: Vec<String>,
) -> Result<Vec<String>, ConfigFileError> {
    let path = path
        .map(Path::to_path_buf)
        .or_else(config_path)
        .ok_or_else(|| config_file::missing_path_error("could not resolve ~/.burin/config.json"))?;
    save_disclosed_providers(&path, providers)
}

pub const HOST_BOUNDARY_ENV: &str = "HARN_INFERENCE_BOUNDARY_JSON";

#[derive(Clone, Copy, Debug)]
pub struct InvalidPrivacyProfile;

impl std::fmt::Display for InvalidPrivacyProfile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Burin's privacy settings could not be read. Repair the privacy profile before starting model requests.")
    }
}

impl std::error::Error for InvalidPrivacyProfile {}

impl PrivacyProfile {
    /// Whether this forbids something that `other` allows.
    pub fn is_tighter_than(&self, other: &Self) -> bool {
        let reach = |profile: &Self| {
            InferenceReach::ALL
                .iter()
                .position(|reach| *reach == profile.inference_reach)
        };
        reach(self) < reach(other)
            || (other.allow_training_discounts && !self.allow_training_discounts)
    }

    pub fn host_boundary_json(&self) -> String {
        let reach = match self.inference_reach {
            InferenceReach::LocalOnly => "local_only",
            InferenceReach::HostedOpenWeight => "hosted_open_weight",
            InferenceReach::AnyHosted => "any_hosted",
        };
        format!(
            "{{\"reach\":\"{reach}\",\"allow_training_discounts\":{}}}",
            self.allow_training_discounts
        )
    }
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join("config.json"))
}

/// The saved ceiling, or `None` when no choice was ever saved. A supplied
/// damaged profile is an error, never read as absent.
pub fn load() -> Result<Option<PrivacyProfile>, InvalidPrivacyProfile> {
    let path = config_path().ok_or(InvalidPrivacyProfile)?;
    load_from_path(&path)
}

pub fn load_from_path(path: &Path) -> Result<Option<PrivacyProfile>, InvalidPrivacyProfile> {
    // The decoder may quote supplied values; the launch refusal never does.
    config_file::read_subtree(path, &[ROOT_KEY]).map_err(|_| InvalidPrivacyProfile)
}

pub fn update(mutate: impl FnOnce(&mut PrivacyProfile)) -> Result<PrivacyProfile, ConfigFileError> {
    let path = config_path()
        .ok_or_else(|| config_file::missing_path_error("could not resolve ~/.burin/config.json"))?;
    update_at_path(&path, mutate)
}

pub fn update_at_path(
    path: &Path,
    mutate: impl FnOnce(&mut PrivacyProfile),
) -> Result<PrivacyProfile, ConfigFileError> {
    config_file::update_subtree(path, &[ROOT_KEY], mutate)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provider_disclosure_survives_an_independent_privacy_edit() {
        let directory = tempfile::tempdir().unwrap();
        let config = directory.path().join("config.json");
        std::fs::write(&config, r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":false},"hostedProviderDisclosure":["openai"]}"#).unwrap();
        update_at_path(&config, |profile| profile.allow_training_discounts = true).unwrap();
        let saved = load_from_path(&config).unwrap().unwrap();
        assert_eq!(
            load_disclosed_providers(&config).unwrap(),
            Some(vec!["openai".into()])
        );
        save_disclosed_providers(&config, vec!["anthropic".into()]).unwrap();
        assert_eq!(
            load_disclosed_providers(&config).unwrap(),
            Some(vec!["anthropic".into(), "openai".into()])
        );
        assert_eq!(saved.inference_reach, InferenceReach::AnyHosted);
        assert!(saved.allow_training_discounts);
    }

    #[test]
    fn shared_fixture_and_malformed_ceiling() {
        let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../test-fixtures/privacy-profile.canonical.json");
        assert_eq!(
            load_from_path(&fixture).expect("valid shared fixture"),
            Some(PrivacyProfile {
                inference_reach: InferenceReach::HostedOpenWeight,
                allow_training_discounts: false,
            })
        );

        let directory = tempfile::tempdir().expect("temporary config directory");
        let malformed = directory.path().join("config.json");
        std::fs::write(
            &malformed,
            r#"{"privacy":{"inferenceReach":"unknown","allowTrainingDiscounts":true}}"#,
        )
        .expect("write malformed profile");
        assert!(load_from_path(&malformed).is_err());
    }

    #[test]
    fn absent_profiles_stay_local_and_supplied_damaged_profiles_refuse() {
        let directory = tempfile::tempdir().expect("temporary config directory");
        let config = directory.path().join("config.json");
        assert_eq!(load_from_path(&config).unwrap(), None);
        std::fs::write(&config, r#"{"unrelated":true}"#).unwrap();
        assert_eq!(load_from_path(&config).unwrap(), None);
        assert_eq!(
            PrivacyProfile::default().inference_reach,
            InferenceReach::LocalOnly,
            "missing hosted consent keeps inference local"
        );
        for source in [
            "not-json",
            "[]",
            r#"{"privacy":null}"#,
            r#"{"privacy":{}}"#,
            r#"{"privacy":{"inferenceReach":"anyHosted"}}"#,
            r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":"secret-canary"}}"#,
            r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":true,"unknown":true}}"#,
        ] {
            std::fs::write(&config, source).unwrap();
            let error = load_from_path(&config).unwrap_err();
            assert!(!error.to_string().contains("secret-canary"));
        }
    }

    #[test]
    fn six_shared_boundary_projections_match_the_native_host() {
        let fixture = include_str!("../../../../test-fixtures/privacy-profile.boundaries.json");
        let rows: Vec<serde_json::Value> = serde_json::from_str(fixture).unwrap();
        assert_eq!(rows.len(), 6);
        let mut profiles = std::collections::BTreeSet::new();
        for row in rows {
            profiles.insert(row["profile"].to_string());
            let profile: PrivacyProfile = serde_json::from_value(row["profile"].clone()).unwrap();
            let actual: serde_json::Value =
                serde_json::from_str(&profile.host_boundary_json()).unwrap();
            assert_eq!(actual, row["boundary"]);
        }
        assert_eq!(profiles.len(), 6);
    }
}
