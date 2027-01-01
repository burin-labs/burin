//! Which connected services reach the agent's tool surface.
//!
//! Provider code and secrets stay in connector packages and the native secret
//! store. Harn's connector registry is the authority on whether a connector is
//! installed and credentialed; `~/.burin/config.json` records only the user's
//! explicit overrides on top of that. This module owns the one policy that
//! combines them, so every supported way of connecting a service — `harn
//! connect`, a Burin setup flow, or a manifest-declared environment variable —
//! reaches the agent identically (bc#6257).

use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config_file::{self, ConfigFileError};
use crate::paths;

const CONFIG_FILE: &str = "config.json";
const CONFIG_KEY: &str = "connectedServices";

#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub struct ConnectedService(String);

impl ConnectedService {
    pub fn parse(value: &str) -> Option<Self> {
        let value = value.trim().to_ascii_lowercase();
        (!value.is_empty()
            && value.len() <= 128
            && value.bytes().all(|byte| {
                byte.is_ascii_lowercase()
                    || byte.is_ascii_digit()
                    || matches!(byte, b'-' | b'.' | b'_')
            }))
        .then_some(Self(value))
    }

    pub fn id(&self) -> &str {
        &self.0
    }

    pub fn short_name(&self) -> &str {
        self.id()
    }
}

impl Serialize for ConnectedService {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        serializer.serialize_str(self.id())
    }
}

impl<'de> Deserialize<'de> for ConnectedService {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        Self::parse(&value)
            .ok_or_else(|| serde::de::Error::custom("invalid connected-service identifier"))
    }
}

/// Resolve Burin's short service names without hiding future Harn connector IDs.
pub fn canonical_connector_id(value: &str) -> &str {
    value.trim()
}

pub fn short_connector_name(value: &str) -> &str {
    value
}

/// The user's explicit choices. Absence from both lists is not a decision:
/// it means "whatever Harn reports", which is what [`admitted_ids`] resolves.
///
/// [`admitted_ids`]: ConnectedServicesConfig::admitted_ids
#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[serde(deny_unknown_fields)]
pub struct ConnectedServicesConfig {
    #[serde(default)]
    pub enabled: Vec<ConnectedService>,
    /// Services the user turned off. Recorded explicitly so a later `harn
    /// connect` cannot silently re-admit something the user declined.
    #[serde(default)]
    pub disabled: Vec<ConnectedService>,
}

impl ConnectedServicesConfig {
    fn normalize(&mut self) {
        self.enabled.sort();
        self.enabled.dedup();
        self.disabled.sort();
        self.disabled.dedup();
        self.enabled
            .retain(|service| !self.disabled.contains(service));
    }

    pub fn enabled_ids(&self) -> Vec<&str> {
        self.enabled.iter().map(|service| service.id()).collect()
    }

    pub fn enabled_names(&self) -> Vec<&str> {
        self.enabled
            .iter()
            .map(|service| service.short_name())
            .collect()
    }

    /// The services the agent may use, given what Harn reports as usable.
    ///
    /// A connector Harn can actually reach is admitted unless the user turned
    /// it off; `enabled` still force-admits anything Harn cannot vouch for, so
    /// an existing opt-in keeps working when the registry is unavailable.
    pub fn admitted_ids(&self, usable: &[ConnectedService]) -> Vec<String> {
        let mut admitted: Vec<&ConnectedService> = usable
            .iter()
            .chain(self.enabled.iter())
            .filter(|service| !self.disabled.contains(service))
            .collect();
        admitted.sort();
        admitted.dedup();
        admitted
            .into_iter()
            .map(|service| service.id().to_string())
            .collect()
    }
}

/// Connectors Harn reports as installed and credentialed right now.
///
/// Harn owns this fact; Burin never re-derives it from credential files. An
/// unreachable or failing registry yields an empty list, which leaves the
/// user's explicit `enabled` list as the only admission source — the behavior
/// Burin had before it consulted the registry at all.
pub fn usable_connectors(project_root: &str) -> Vec<ConnectedService> {
    let Ok(report) =
        crate::connectors::fetch_status(project_root, crate::connectors::StatusPurpose::Automatic)
    else {
        return Vec::new();
    };
    report
        .connectors
        .iter()
        .filter(|connector| connector.usable)
        .filter_map(|connector| ConnectedService::parse(&connector.id))
        .collect()
}

/// How long a session start will wait on the connector registry.
///
/// The read is a local `harn connect status` and normally finishes in tens of
/// milliseconds. It runs while a session is coming up, so it is bounded: a
/// wedged registry must cost the user their connector tools for that session,
/// never their session.
const REGISTRY_READ_TIMEOUT: Duration = Duration::from_secs(5);

/// Resolve the services this session may use, from Harn's registry and the
/// user's overrides together.
pub fn resolve_admitted(project_root: &str) -> Vec<String> {
    resolve_admitted_with_services(project_root).0
}

/// The admitted service ids together with what the reachable connectors
/// declare they can do.
///
/// One registry read serves both. They come from the same `harn connect
/// status` document by construction, so the tool surface a pipeline projects
/// can never describe a connector the admission list has already excluded —
/// which two reads, or a per-turn re-read, would eventually allow.
///
/// The service facts are bounded by the same timeout as admission: a wedged
/// registry costs this session its connector tools, never the session.
pub fn resolve_admitted_with_services(project_root: &str) -> (Vec<String>, Value, Value) {
    project_report(read_registry_report(project_root).as_ref())
}

/// Capture a bounded automatic report without inspecting persistent stores.
pub fn read_registry_report(project_root: &str) -> Option<crate::connectors::ConnectStatusReport> {
    // Every connected service is a network tool, which a data-only workspace
    // is refused anyway, and asking the registry starts `harn connect` against
    // the workspace's own manifest. Report none rather than ask.
    if !crate::workspace_authority::project_config_readable(project_root.as_ref()) {
        return None;
    }
    let (sender, receiver) = mpsc::channel();
    let root = project_root.to_string();
    std::thread::spawn(move || {
        let _ = sender.send(
            crate::connectors::fetch_status(&root, crate::connectors::StatusPurpose::Automatic)
                .ok(),
        );
    });
    receiver.recv_timeout(REGISTRY_READ_TIMEOUT).ok().flatten()
}

/// Project the captured report through current settings, without authentication.
/// A durable disable applies even when an explicit registry refresh fails.
pub fn project_report(
    report: Option<&crate::connectors::ConnectStatusReport>,
) -> (Vec<String>, Value, Value) {
    let config = load();
    let Some(report) = report else {
        return (
            config.admitted_ids(&[]),
            Value::Object(Default::default()),
            Value::Array(Vec::new()),
        );
    };
    let usable = report
        .connectors
        .iter()
        .filter(|connector| connector.usable)
        .filter_map(|connector| ConnectedService::parse(&connector.id))
        .collect::<Vec<_>>();
    (
        config.admitted_ids(&usable),
        crate::connectors::pipeline_service_facts(report),
        crate::connectors::pipeline_unavailable_facts(
            report,
            &config
                .disabled
                .iter()
                .map(ConnectedService::id)
                .collect::<Vec<_>>(),
        ),
    )
}

pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(CONFIG_FILE))
}

pub fn load() -> ConnectedServicesConfig {
    config_path()
        .as_deref()
        .map(load_from_path)
        .unwrap_or_default()
}

pub fn load_from_path(path: &Path) -> ConnectedServicesConfig {
    let parsed = burin_tui_durable_file::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok());
    let mut config: ConnectedServicesConfig = parsed
        .and_then(|value| value.get(CONFIG_KEY).cloned())
        .and_then(|value| serde_json::from_value(value).ok())
        .unwrap_or_default();
    config.normalize();
    config
}

pub fn set_enabled(
    service: ConnectedService,
    enabled: bool,
) -> Result<ConnectedServicesConfig, ConfigFileError> {
    let path = config_path()
        .ok_or_else(|| config_file::missing_path_error("could not resolve ~/.burin/config.json"))?;
    set_enabled_at_path(&path, service, enabled)
}

pub fn set_enabled_at_path(
    path: &Path,
    service: ConnectedService,
    enabled: bool,
) -> Result<ConnectedServicesConfig, ConfigFileError> {
    config_file::update_subtree(
        path,
        &[CONFIG_KEY],
        |config: &mut ConnectedServicesConfig| {
            config.enabled.retain(|candidate| candidate != &service);
            config.disabled.retain(|candidate| candidate != &service);
            // Record both directions. Dropping the service from `enabled` no
            // longer turns it off on its own, because Harn's registry can
            // admit it independently.
            if enabled {
                config.enabled.push(service);
            } else {
                config.disabled.push(service);
            }
            config.normalize();
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn update_preserves_other_config_and_sorts_services() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(&path, r#"{"theme":"dark","connectedServices":{}}"#).expect("seed");
        set_enabled_at_path(
            &path,
            ConnectedService::parse("google_workspace").unwrap(),
            true,
        )
        .expect("enable google");
        let config = set_enabled_at_path(&path, ConnectedService::parse("duffel").unwrap(), true)
            .expect("enable");
        assert_eq!(config.enabled_ids(), vec!["duffel", "google_workspace"]);
        assert_eq!(config.enabled_names(), vec!["duffel", "google_workspace"]);
        let root: Value =
            serde_json::from_str(&std::fs::read_to_string(path).expect("read")).expect("json");
        assert_eq!(root["theme"], "dark");
    }

    #[test]
    fn unknown_connected_service_fields_fail_closed() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            r#"{"connectedServices":{"enabled":["duffel"],"autoEnable":true}}"#,
        )
        .expect("seed");
        assert!(load_from_path(&path).enabled.is_empty());
    }

    fn service(id: &str) -> ConnectedService {
        ConnectedService::parse(id).expect("valid service id")
    }

    /// bc#6257: a connector Harn reports usable reached the agent only when a
    /// Burin setup flow had also written it into `enabled`, so connecting
    /// through `harn connect` or a declared environment variable left the
    /// agent with no tools and no signal.
    #[test]
    fn a_usable_connector_is_admitted_without_a_burin_enable() {
        let config = ConnectedServicesConfig::default();
        assert_eq!(config.admitted_ids(&[service("duffel")]), vec!["duffel"]);
    }

    #[test]
    fn an_explicit_disable_outranks_a_usable_connector() {
        let mut config = ConnectedServicesConfig {
            disabled: vec![service("duffel")],
            ..Default::default()
        };
        config.normalize();
        assert!(config
            .admitted_ids(&[service("duffel"), service("google_workspace")])
            .iter()
            .eq(["google_workspace"].iter()));
    }

    #[test]
    fn an_explicit_enable_survives_an_unavailable_registry() {
        let config = ConnectedServicesConfig {
            enabled: vec![service("duffel")],
            ..Default::default()
        };
        assert_eq!(config.admitted_ids(&[]), vec!["duffel"]);
    }

    #[test]
    fn disabling_a_service_records_the_choice_rather_than_only_dropping_it() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(&path, "{}").expect("seed");
        let config =
            set_enabled_at_path(&path, service("duffel"), false).expect("record the decline");
        assert!(config.enabled.is_empty());
        assert_eq!(config.disabled, vec![service("duffel")]);
        // Without the recorded decline, the next usable report would re-admit it.
        assert!(config.admitted_ids(&[service("duffel")]).is_empty());

        let reenabled = set_enabled_at_path(&path, service("duffel"), true).expect("re-enable");
        assert_eq!(reenabled.enabled, vec![service("duffel")]);
        assert!(reenabled.disabled.is_empty());
    }

    /// The IDE resolves this same rule in Swift
    /// (`ConnectedServicesSettings.admittedIdentifiers(usable:)`), because the
    /// native host shares no code with this crate. Both read the table below,
    /// so neither surface can drift into showing the agent a different set of
    /// connectors than the other (bc#6294). The Swift half lives in
    /// `Tests/BurinCoreTests/ConnectedServiceAdmissionTests.swift`.
    #[test]
    fn admission_matches_the_shared_case_table() {
        const TABLE: &str =
            "Sources/BurinCore/Resources/contracts/connected_service_admission_cases.json";
        let mut root = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        let source = loop {
            let candidate = root.join(TABLE);
            if candidate.exists() {
                break std::fs::read_to_string(candidate).expect("read the shared case table");
            }
            root = root
                .parent()
                .unwrap_or_else(|| panic!("shared case table not found: {TABLE}"))
                .to_path_buf();
        };
        let table: Value = serde_json::from_str(&source).expect("case table is JSON");
        let cases = table["cases"].as_array().expect("case table has cases");
        assert!(!cases.is_empty(), "the shared case table must not be empty");

        for case in cases {
            let name = case["name"].as_str().expect("case has a name");
            let services = |key: &str| -> Vec<ConnectedService> {
                case[key]
                    .as_array()
                    .unwrap_or_else(|| panic!("case '{name}' has no '{key}' list"))
                    .iter()
                    .map(|value| service(value.as_str().expect("connector id is a string")))
                    .collect()
            };
            let mut config = ConnectedServicesConfig {
                enabled: services("enabled"),
                disabled: services("disabled"),
            };
            config.normalize();
            let expected: Vec<&str> = case["admitted"]
                .as_array()
                .unwrap_or_else(|| panic!("case '{name}' has no 'admitted' list"))
                .iter()
                .map(|value| value.as_str().expect("connector id is a string"))
                .collect();
            assert_eq!(config.admitted_ids(&services("usable")), expected, "{name}");
        }
    }

    #[test]
    fn setup_names_use_canonical_harn_connector_ids() {
        assert_eq!(canonical_connector_id("google"), "google");
        assert_eq!(
            canonical_connector_id("google-workspace"),
            "google-workspace"
        );
        assert_eq!(canonical_connector_id("duffel"), "duffel");
        assert_eq!(canonical_connector_id("future-provider"), "future-provider");
        assert_eq!(short_connector_name("google_workspace"), "google_workspace");
        assert_eq!(short_connector_name("future-provider"), "future-provider");
    }
}
