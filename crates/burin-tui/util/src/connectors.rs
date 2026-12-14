//! Thin adapter over the Harn-owned `harn connect …` JSON contract.
//!
//! Harn owns the connector/ACP vocabulary; this module is deliberately a thin
//! client that shells the `harn` binary and decodes its output. It does NOT
//! speak any provider protocol, refresh tokens, run OAuth, or enable any
//! network-y connector behavior (e.g. Slack Socket Mode). It only:
//! - runs `harn connect status --json` and decodes the per-connector health
//!   report (a Rust mirror of the SwiftUI `HarnConnectStatusReport`), and
//! - runs `harn connect setup-plan --connector <id> --json` and decodes the
//!   setup plan so the host can run the Harn-declared setup lifecycle.
//!
//! Status and setup plans use Harn's standard `{ schemaVersion, ok, data }`
//! envelope. The decoder also accepts the pre-envelope v1 document so a Burin
//! upgrade can inspect an older installed Harn while the runtime is replaced.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::Value;

use crate::connected_services::canonical_connector_id;
use crate::harn_driver::find_harn_binary;
use crate::paths::{prepare_harn_state_dir, resolve_pipelines_root};

/// The secret-provider chain a `harn connect` subprocess must resolve through.
///
/// Connected-service status and login intentionally access persisted connector
/// credentials. Their typed ConnectorStore purpose preserves this explicitly
/// selected chain; ordinary helpers have no persistent-store authority.
const CONNECT_SECRET_PROVIDER_CHAIN: (&str, &str) = ("HARN_SECRET_PROVIDERS", "env,keyring");

/// The environment for one authored `harn connect` purpose.
///
/// Explicit status and setup share the persistent selection; automatic status
/// selects environment-only inspection before any runner is invoked.
fn connect_process_env(
    project_root: &str,
    credentials: crate::harn_driver::LaunchCredentials,
) -> Vec<(String, OsString)> {
    let mut environment = vec![
        ("HARN_PROJECT_ROOT".to_string(), project_root.into()),
        (
            "HARN_STATE_DIR".to_string(),
            prepare_harn_state_dir(project_root).into(),
        ),
        (
            CONNECT_SECRET_PROVIDER_CHAIN.0.to_string(),
            if credentials == crate::harn_driver::LaunchCredentials::ConnectorStore {
                CONNECT_SECRET_PROVIDER_CHAIN.1.into()
            } else {
                "env".into()
            },
        ),
        ("TERM".to_string(), "dumb".into()),
    ];
    // Capture an operator's configured connector namespace at this authored
    // command boundary. The child must not re-read a later ambient choice.
    if credentials == crate::harn_driver::LaunchCredentials::ConnectorStore {
        if let Some(namespace) = std::env::var_os("HARN_SECRET_NAMESPACE") {
            environment.push(("HARN_SECRET_NAMESPACE".to_string(), namespace));
        }
    }
    environment
}

// MARK: - status contract

/// Top-level `harn connect status --json` report.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ConnectStatusReport {
    #[serde(default)]
    pub schema_version: u32,
    #[serde(default)]
    pub manifest: Option<String>,
    #[serde(default)]
    pub connectors: Vec<ConnectorStatus>,
}

/// One connector's health row.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ConnectorStatus {
    pub id: String,
    #[serde(default)]
    pub service: Option<ConnectorServiceDescriptor>,
    #[serde(default)]
    pub installed: bool,
    #[serde(default)]
    pub usable: bool,
    #[serde(default)]
    pub status: ConnectorHealth,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub auth_type: Option<String>,
    #[serde(default)]
    pub flow: Option<String>,
    #[serde(default)]
    pub required_scopes: Vec<String>,
    #[serde(default)]
    pub missing_scopes: Vec<String>,
    #[serde(default)]
    pub required_secrets: Vec<String>,
    #[serde(default)]
    pub missing_secrets: Vec<String>,
    #[serde(default)]
    pub credential_environment: Vec<CredentialEnvironmentSource>,
    #[serde(default)]
    pub configuration_environment: Vec<ConfigurationEnvironmentSource>,
    #[serde(default)]
    pub recovery: RecoveryCopy,
}

/// Friendly product copy from the Harn-owned connector manifest.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ConnectorServiceDescriptor {
    pub name: String,
    pub description: String,
    /// The operations the connector declares it can perform.
    ///
    /// Harn has always sent these; this decoder used to drop them on the
    /// floor, which is why every connector needed a hand-written tool
    /// projection in Burin (#6296). Absent for a connector still on contract
    /// v1, which declares no service operations at all.
    #[serde(default)]
    pub operations: Vec<ConnectorOperationDescriptor>,
}

/// One declared connector operation, as Harn's service manifest describes it.
///
/// A vendored projection of Harn's `ConnectorOperationManifest`, not a second
/// definition of it: Harn owns the vocabulary and this decodes the subset the
/// tool projection needs. Deliberately lossy and non-strict — a connector
/// built against a newer Harn may declare policy fields this build has never
/// heard of, and that must not stop its readable operations from projecting.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ConnectorOperationDescriptor {
    pub id: String,
    #[serde(default)]
    pub capability: String,
    #[serde(default)]
    pub purpose: String,
    #[serde(default)]
    pub effect: ConnectorOperationEffect,
    #[serde(default)]
    pub environments: Vec<String>,
    #[serde(default)]
    pub parameters: Vec<ConnectorParameterDescriptor>,
}

/// Whether an operation only reads, or changes something outside Burin.
///
/// Unknown effects decode as [`ConnectorOperationEffect::Consequential`], not
/// as read. An effect this build cannot name is one whose blast radius it
/// cannot reason about, so it takes the governed path rather than the quiet
/// one.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectorOperationEffect {
    Read,
    #[default]
    #[serde(other)]
    Consequential,
}

/// One declared argument of a connector operation.
///
/// Empty on every connector until a Harn release carrying the manifest
/// `parameters` field reaches that connector's repository, so callers must
/// treat "declares none" as "arguments not described" rather than "takes no
/// arguments".
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ConnectorParameterDescriptor {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default = "default_parameter_type", rename = "type")]
    pub value_type: String,
    #[serde(default)]
    pub required: bool,
    #[serde(default)]
    pub allowed_values: Vec<String>,
}

fn default_parameter_type() -> String {
    "string".to_string()
}

/// One Harn-declared process-environment source for a logical credential.
/// Names are safe to display; values never cross this status contract.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct CredentialEnvironmentSource {
    pub secret: String,
    #[serde(default)]
    pub environment_names: Vec<String>,
}

/// One Harn-declared process-environment source for a non-secret setup field.
/// Only names cross the plan/status boundary; values stay inside the setup
/// adapter and never enter command arguments or model context.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ConfigurationEnvironmentSource {
    pub field: String,
    #[serde(default)]
    pub environment_names: Vec<String>,
}

/// Connector health enum, mirroring `HarnConnectorHealthState`. Unknown strings
/// decode to [`ConnectorHealth::Unknown`] so a newer Harn never breaks the TUI.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectorHealth {
    Healthy,
    MissingInstall,
    MissingAuth,
    ExpiredCredentials,
    RevokedCredentials,
    MissingScopes,
    InaccessibleResource,
    TransientProviderOutage,
    #[serde(other)]
    #[default]
    Unknown,
}

impl ConnectorHealth {
    pub fn wire_name(self) -> Option<&'static str> {
        match self {
            Self::Healthy | Self::MissingInstall => None,
            Self::Unknown => Some("unknown"),
            Self::MissingAuth => Some("missing_auth"),
            Self::ExpiredCredentials => Some("expired_credentials"),
            Self::RevokedCredentials => Some("revoked_credentials"),
            Self::MissingScopes => Some("missing_scopes"),
            Self::InaccessibleResource => Some("inaccessible_resource"),
            Self::TransientProviderOutage => Some("transient_provider_outage"),
        }
    }

    /// Short dashboard label, matching the SwiftUI `dashboardLabel`.
    pub fn label(self) -> &'static str {
        match self {
            Self::Healthy => crate::localization::translate("connected"),
            Self::MissingInstall => crate::localization::translate("missing install"),
            Self::MissingAuth => crate::localization::translate("missing auth"),
            Self::ExpiredCredentials => crate::localization::translate("expired"),
            Self::RevokedCredentials => crate::localization::translate("revoked"),
            Self::MissingScopes => crate::localization::translate("missing scope"),
            Self::InaccessibleResource => crate::localization::translate("degraded"),
            Self::TransientProviderOutage => crate::localization::translate("transient outage"),
            Self::Unknown => crate::localization::translate("unknown"),
        }
    }
}

/// Per-state recovery copy, mirroring `HarnConnectorRecoveryCopy`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct RecoveryCopy {
    #[serde(default)]
    pub missing_install: Option<String>,
    #[serde(default)]
    pub missing_auth: Option<String>,
    #[serde(default)]
    pub expired_credentials: Option<String>,
    #[serde(default)]
    pub revoked_credentials: Option<String>,
    #[serde(default)]
    pub missing_scopes: Option<String>,
    #[serde(default)]
    pub inaccessible_resource: Option<String>,
    #[serde(default)]
    pub transient_provider_outage: Option<String>,
}

impl RecoveryCopy {
    /// Recovery copy for a given health state, or `None` when healthy/unknown.
    pub fn copy_for(&self, state: ConnectorHealth) -> Option<&str> {
        let value = match state {
            ConnectorHealth::Healthy | ConnectorHealth::Unknown => return None,
            ConnectorHealth::MissingInstall => &self.missing_install,
            ConnectorHealth::MissingAuth => &self.missing_auth,
            ConnectorHealth::ExpiredCredentials => &self.expired_credentials,
            ConnectorHealth::RevokedCredentials => &self.revoked_credentials,
            ConnectorHealth::MissingScopes => &self.missing_scopes,
            ConnectorHealth::InaccessibleResource => &self.inaccessible_resource,
            ConnectorHealth::TransientProviderOutage => &self.transient_provider_outage,
        };
        value.as_deref().filter(|copy| !copy.is_empty())
    }
}

impl ConnectorStatus {
    /// The most useful one-line detail for this connector, mirroring the
    /// SwiftUI `ConnectorRecoveryRow.detail` precedence: usable → reason,
    /// else recovery copy, else missing scopes, else a generic credential hint.
    pub fn detail(&self) -> String {
        if self.usable {
            return self.reason.clone();
        }
        if let Some(copy) = self.recovery.copy_for(self.status) {
            return copy.to_string();
        }
        if !self.missing_scopes.is_empty() {
            return localized_format!("Missing scopes: {}", self.missing_scopes.join(", "));
        }
        if !self.missing_secrets.is_empty() {
            return crate::localization::translate("Finish setup to connect this service.")
                .to_string();
        }
        self.reason.clone()
    }
}

// MARK: - setup-plan contract

/// `harn connect setup-plan --connector <id> --json` plan.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ConnectorSetupPlan {
    pub connector: String,
    #[serde(default)]
    pub service: Option<ConnectorServiceDescriptor>,
    #[serde(default)]
    pub installed: bool,
    #[serde(default)]
    pub auth_type: Option<String>,
    #[serde(default)]
    pub required_scopes: Vec<String>,
    #[serde(default)]
    pub required_secrets: Vec<String>,
    #[serde(default)]
    pub credential_environment: Vec<CredentialEnvironmentSource>,
    #[serde(default)]
    pub configuration_environment: Vec<ConfigurationEnvironmentSource>,
    #[serde(default)]
    pub launch_command: Vec<String>,
    #[serde(default)]
    pub setup_command: Vec<String>,
    #[serde(default)]
    pub validation_command: Vec<String>,
    #[serde(default)]
    pub recovery: RecoveryCopy,
    #[serde(default)]
    pub steps: Vec<SetupStep>,
}

/// One step in a connector setup plan.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SetupStep {
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub command: Vec<String>,
    #[serde(default)]
    pub body: String,
}

// MARK: - parse

/// Decode a `harn connect status --json` document.
pub fn parse_status(value: &Value) -> Result<ConnectStatusReport, String> {
    serde_json::from_value(connect_payload(value, "connector status")?)
        .map_err(|error| format!("invalid connector status report: {error}"))
}

/// Decode a `harn connect setup-plan --json` document.
pub fn parse_setup_plan(value: &Value) -> Result<ConnectorSetupPlan, String> {
    serde_json::from_value(connect_payload(value, "connector setup plan")?)
        .map_err(|error| format!("invalid connector setup plan: {error}"))
}

fn connect_payload(value: &Value, label: &str) -> Result<Value, String> {
    let Some(object) = value.as_object() else {
        return Ok(value.clone());
    };
    if !object.contains_key("schemaVersion") || !object.contains_key("ok") {
        return Ok(value.clone());
    }
    if object.get("ok").and_then(Value::as_bool) != Some(true) {
        let message = object
            .get("error")
            .and_then(|error| error.get("message"))
            .and_then(Value::as_str)
            .unwrap_or("Harn returned an unknown error");
        return Err(format!("{label} failed: {message}"));
    }
    object
        .get("data")
        .filter(|data| !data.is_null())
        .cloned()
        .ok_or_else(|| format!("{label} envelope did not include data"))
}

// MARK: - render

/// Render the status report as plain lines for the TUI notice surface. Gates
/// gracefully on an empty/absent manifest (empty state, not an error).
pub fn render_status(report: &ConnectStatusReport) -> String {
    if report.connectors.is_empty() {
        return crate::localization::translate(
            "No connected services are available. Install a service package \
                and run `/services` again, or `/services setup <name>` for \
                setup steps.",
        )
        .to_string();
    }
    let mut lines = vec![localized_format!(
        "Connected services ({}):",
        report.connectors.len()
    )];
    for connector in &report.connectors {
        let service = connector
            .service
            .as_ref()
            .map(|metadata| metadata.name.as_str())
            .unwrap_or(&connector.id);
        let mark = if connector.usable { "ok" } else { "!" };
        lines.push(format!(
            "  [{mark}] {} — {}",
            service,
            connector.status.label()
        ));
        let detail = connector.detail();
        if !detail.is_empty() {
            lines.push(format!("      {detail}"));
        }
        if !connector.usable {
            lines.push(localized_format!(
                "      Setup: /services setup {service}",
                service = service
            ));
        }
    }
    lines.join("\n")
}

/// Render a setup plan as plain lines, mirroring the SwiftUI
/// `ConnectorSetupPlanRenderer`. This SURFACES the command for the user to run;
/// it never executes interactive auth.
pub fn render_setup_plan(plan: &ConnectorSetupPlan) -> String {
    let mut lines = vec![format!(
        "{}: {}",
        plan.service
            .as_ref()
            .map(|metadata| metadata.name.as_str())
            .unwrap_or(&plan.connector),
        if plan.installed {
            crate::localization::translate("installed")
        } else {
            crate::localization::translate("missing install")
        }
    )];
    if let Some(description) = plan
        .service
        .as_ref()
        .map(|metadata| metadata.description.trim())
        .filter(|description| !description.is_empty())
    {
        lines.push(description.to_string());
    }
    if let Some(auth_type) = plan.auth_type.as_deref().filter(|value| !value.is_empty()) {
        lines.push(localized_format!(
            "auth: {auth_type}",
            auth_type = auth_type
        ));
    }
    if !plan.required_scopes.is_empty() {
        lines.push(localized_format!(
            "required scopes: {}",
            plan.required_scopes.join(", ")
        ));
    }
    if !plan.required_secrets.is_empty() {
        lines.push(crate::localization::translate("credentials: required").to_string());
    }
    for source in &plan.configuration_environment {
        if !source.environment_names.is_empty() {
            lines.push(localized_format!(
                "{} can be read from: {}",
                source.field.replace('_', " "),
                source.environment_names.join(", ")
            ));
        }
    }
    for step in &plan.steps {
        lines.push(step.title.clone());
        if plan.launch_command.is_empty() && !step.command.is_empty() {
            lines.push(localized_format!("  run: {}", step.command.join(" ")));
        }
        if !step.body.is_empty() {
            lines.push(format!("  {}", step.body));
        }
    }
    if !plan.validation_command.is_empty() {
        lines.push(localized_format!(
            "validate: {}",
            plan.validation_command.join(" ")
        ));
    }
    lines.join("\n")
}

// MARK: - invoke

/// Run `harn connect status --json` and decode the report. Treats a non-zero
/// exit with usable JSON on stdout as success (e.g. an empty workspace still
/// returns a valid empty report).
/// The connector facts a pipeline needs to project operations into tools.
///
/// Burin resolves this outside the Harn sandbox and injects it as typed
/// pipeline input, which is the same rule every other machine-global fact
/// follows. The pipeline never shells `harn connect status` itself.
///
/// Only reachable connectors appear. `usable` is Harn's own judgement —
/// installed, credentialed, and healthy — so an unreachable connector
/// contributes no tools rather than tools that fail at call time. A connector
/// with no declared operations (contract v1) still appears, so a host can tell
/// "connected but declares nothing" apart from "not connected"; it simply
/// projects no tools.
#[must_use]
pub fn pipeline_service_facts(report: &ConnectStatusReport) -> Value {
    let mut services = serde_json::Map::new();
    for connector in report.connectors.iter().filter(|status| status.usable) {
        let Some(service) = connector.service.as_ref() else {
            continue;
        };
        let operations = service
            .operations
            .iter()
            .map(|operation| {
                serde_json::json!({
                    "id": operation.id,
                    "capability": operation.capability,
                    "purpose": operation.purpose,
                    "effect": match operation.effect {
                        ConnectorOperationEffect::Read => "read",
                        ConnectorOperationEffect::Consequential => "consequential",
                    },
                    "environments": operation.environments,
                    "parameters": operation
                        .parameters
                        .iter()
                        .map(|parameter| {
                            serde_json::json!({
                                "name": parameter.name,
                                "description": parameter.description,
                                "type": parameter.value_type,
                                "required": parameter.required,
                                "allowed_values": parameter.allowed_values,
                            })
                        })
                        .collect::<Vec<_>>(),
                })
            })
            .collect::<Vec<_>>();
        services.insert(
            connector.id.clone(),
            serde_json::json!({
                "provider": connector.id,
                "name": service.name,
                "description": service.description,
                "operations": operations,
            }),
        );
    }
    Value::Object(services)
}

/// Installed but unusable services are visible as recovery facts, never as
/// callable operations. Project only manifest-authored recovery copy, not the
/// status report's credential fields or raw diagnostic reason.
#[must_use]
pub fn pipeline_unavailable_facts(report: &ConnectStatusReport, disabled: &[&str]) -> Value {
    use crate::connected_services::ConnectedService;

    Value::Array(
        report
            .connectors
            .iter()
            .filter(|status| status.installed && !status.usable)
            .filter_map(|status| {
                let id = ConnectedService::parse(&status.id)?;
                if disabled.contains(&id.id()) {
                    return None;
                }
                let state = status.status.wire_name()?;
                let service = status.service.as_ref()?;
                if service.name.trim().is_empty() {
                    return None;
                }
                Some(serde_json::json!({
                    "id": id.id(),
                    "name": service.name,
                    "status": state,
                    "recovery": if status.status == ConnectorHealth::Unknown {
                        "Run /services to check this service's status."
                    } else { status.recovery.copy_for(status.status)
                        .filter(|copy| !copy.trim().is_empty())
                        .unwrap_or("Check this service's connection settings.") },
                }))
            })
            .collect(),
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StatusPurpose {
    /// Session admission cannot access persistent credential stores.
    Automatic,
    /// A person explicitly requested a connected-service credential check.
    Explicit,
}

impl StatusPurpose {
    fn credentials(self) -> crate::harn_driver::LaunchCredentials {
        match self {
            Self::Automatic => crate::harn_driver::LaunchCredentials::Inherited,
            Self::Explicit => crate::harn_driver::LaunchCredentials::ConnectorStore,
        }
    }

    fn project(self, mut report: ConnectStatusReport) -> ConnectStatusReport {
        if self == Self::Automatic {
            for connector in &mut report.connectors {
                if matches!(
                    connector.status,
                    ConnectorHealth::MissingAuth
                        | ConnectorHealth::ExpiredCredentials
                        | ConnectorHealth::RevokedCredentials
                ) {
                    connector.status = ConnectorHealth::Unknown;
                    connector.reason = "Stored credentials were not checked during session startup. Run /services to check them.".into();
                    connector.missing_secrets.clear();
                }
            }
        }
        report
    }
}

pub fn fetch_status(
    project_root: &str,
    purpose: StatusPurpose,
) -> Result<ConnectStatusReport, String> {
    let value = run_connect_json(project_root, &["status".to_string()], purpose.credentials())?;
    parse_status(&value).map(|report| purpose.project(report))
}

/// Map a user-facing name to an installed Harn connector. Both the connector
/// id and the manifest-owned friendly service name participate; Burin carries
/// no provider alias table.
pub fn resolve_setup_connector(
    report: &ConnectStatusReport,
    requested: &str,
) -> Result<String, String> {
    let connector = canonical_connector_id(requested);
    if report.connectors.iter().any(|item| item.id == connector) {
        return Ok(connector.to_string());
    }
    let normalized = normalize_service_lookup(requested);
    if let Some(item) = report.connectors.iter().find(|item| {
        item.service
            .as_ref()
            .is_some_and(|service| normalize_service_lookup(&service.name) == normalized)
    }) {
        return Ok(item.id.clone());
    }

    let mut available = report
        .connectors
        .iter()
        .map(|item| {
            item.service
                .as_ref()
                .map(|service| service.name.clone())
                .unwrap_or_else(|| item.id.clone())
        })
        .collect::<Vec<_>>();
    available.sort();
    available.dedup();
    let requested = requested.trim();
    if available.is_empty() {
        return Err(format!(
            "No connected service matches {requested:?}. No services are installed in this workspace. Run /services to check setup."
        ));
    }
    Err(format!(
        "No connected service matches {requested:?}. Available services: {}. Run /services to check their status.",
        available.join(", ")
    ))
}

fn normalize_service_lookup(value: &str) -> String {
    value
        .chars()
        .filter(|character| character.is_ascii_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

/// Run `harn connect setup-plan --connector <id> --json` and decode the plan.
pub fn fetch_setup_plan(project_root: &str, connector: &str) -> Result<ConnectorSetupPlan, String> {
    let value = run_connect_json(
        project_root,
        &[
            "setup-plan".to_string(),
            "--connector".to_string(),
            connector.to_string(),
        ],
        crate::harn_driver::LaunchCredentials::ConnectorStore,
    )?;
    parse_setup_plan(&value)
}

/// Spawn the Harn-derived, secret-free setup command and stream stdout for a
/// native host to decode through the generated protocol event contract.
pub fn spawn_setup_process(
    project_root: &str,
    launch_command: &[String],
) -> Result<Box<dyn crate::harn_driver::StreamingChild>, String> {
    let Some((program, args)) = launch_command.split_first() else {
        return Err(crate::localization::translate(
            "This service does not provide an interactive setup flow.",
        )
        .to_string());
    };
    if program != "harn"
        || args.len() != 3
        || args[0] != "connect"
        || args.last().map(String::as_str) != Some("--json")
    {
        return Err(crate::localization::translate(
            "The service returned an unsafe setup command.",
        )
        .to_string());
    }
    let binary = find_harn_binary(project_root).ok_or_else(|| {
        crate::localization::translate(
            "Harn binary not found. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.",
        )
        .to_string()
    })?;
    let manifest_root = connector_manifest_root(Path::new(project_root));
    // JSON mode emits typed safe failures on stdout. Provider diagnostics on
    // stderr stay outside Burin's transcript and model context.
    crate::harn_driver::spawn_harn_child_with(
        binary
            .command()
            .args(args)
            .current_dir(&manifest_root)
            .envs(connect_process_env(
                project_root,
                crate::harn_driver::LaunchCredentials::ConnectorStore,
            )),
        crate::harn_driver::LaunchCredentials::ConnectorStore,
    )
    .map_err(|error| {
        localized_format!(
            "failed to start {}: {error}",
            binary.display(),
            error = error
        )
    })
}

/// Shell `harn connect <args> --json` and parse its JSON document on stdout.
fn run_connect_json(
    project_root: &str,
    args: &[String],
    credentials: crate::harn_driver::LaunchCredentials,
) -> Result<Value, String> {
    let binary = find_harn_binary(project_root).ok_or_else(|| {
        "Harn binary not found. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.".to_string()
    })?;
    let mut command_args = vec!["connect".to_string()];
    command_args.extend(args.iter().cloned());
    command_args.push("--json".to_string());

    let manifest_root = connector_manifest_root(Path::new(project_root));
    let output = crate::harn_driver::run_harn_child_with(
        binary
            .command()
            .args(&command_args)
            .current_dir(&manifest_root)
            .envs(connect_process_env(project_root, credentials)),
        None,
        credentials,
    )
    .map_err(|error| format!("failed to run {}: {error}", binary.display()))?;

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    parse_connect_stdout(&stdout).map_err(|error| {
        let status = output.status.code().unwrap_or(-1);
        if stderr.trim().is_empty() {
            format!("{error} (harn connect exited {status})")
        } else {
            format!("{error}: {}", stderr.trim())
        }
    })
}

/// Resolve connector packages independently from the active user workspace.
/// Assistant sessions deliberately use `~/.burin/assistant-workspace`, which
/// has no project manifest. The installed Burin checkout (or the source tree
/// that owns the selected pipeline) remains the authority for bundled
/// connectors while Harn state stays in the private assistant workspace.
fn connector_manifest_root(project_root: &Path) -> PathBuf {
    let install_root = std::env::var_os("BURIN_INSTALL_REPO_ROOT").map(PathBuf::from);
    connector_manifest_root_from(
        project_root,
        install_root.as_deref(),
        resolve_pipelines_root().as_deref(),
    )
}

fn connector_manifest_root_from(
    project_root: &Path,
    install_root: Option<&Path>,
    pipelines_root: Option<&Path>,
) -> PathBuf {
    if project_root.join("harn.toml").is_file() {
        return project_root.to_path_buf();
    }
    if let Some(root) = install_root.filter(|root| root.join("harn.toml").is_file()) {
        return root.to_path_buf();
    }
    if let Some(root) = pipelines_root {
        if let Some(owner) = root
            .ancestors()
            .find(|ancestor| ancestor.join("harn.toml").is_file())
        {
            return owner.to_path_buf();
        }
    }
    project_root.to_path_buf()
}

/// Extract the JSON document from `harn connect` stdout. harn may print log
/// lines before the JSON, so we scan for the first line that begins a JSON
/// object and parse from there to the end (the document is pretty-printed).
fn parse_connect_stdout(stdout: &str) -> Result<Value, String> {
    let trimmed = stdout.trim();
    if let Ok(value) = serde_json::from_str::<Value>(trimmed) {
        return Ok(value);
    }
    // Fall back to slicing from the first `{` (handles leading log noise).
    if let Some(start) = stdout.find('{') {
        if let Ok(value) = serde_json::from_str::<Value>(stdout[start..].trim()) {
            return Ok(value);
        }
    }
    Err("harn connect did not return a JSON document".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::ffi::OsStr;

    /// An explicit connected-service action keeps its chosen persistent chain.
    #[test]
    fn connect_subprocess_resolves_through_the_full_secret_provider_chain() {
        let environment = connect_process_env(
            "/repo",
            crate::harn_driver::LaunchCredentials::ConnectorStore,
        );
        let chain = environment
            .iter()
            .find(|(key, _)| key == CONNECT_SECRET_PROVIDER_CHAIN.0)
            .map(|(_, value)| value.clone());
        assert_eq!(chain.as_deref(), Some(OsStr::new("env,keyring")));
        assert!(environment
            .iter()
            .any(|(key, value)| key == "HARN_PROJECT_ROOT" && value == OsStr::new("/repo")));
    }

    #[test]
    fn connect_subprocess_keeps_the_captured_connector_namespace() {
        let guard = crate::test_env::EnvGuard::new(&["HARN_SECRET_NAMESPACE"]);
        guard.set("HARN_SECRET_NAMESPACE", "synthetic-selected-connector");
        let environment = connect_process_env(
            "/repo",
            crate::harn_driver::LaunchCredentials::ConnectorStore,
        );
        guard.set("HARN_SECRET_NAMESPACE", "synthetic-later-connector");
        assert!(environment.iter().any(|(key, value)| {
            key == "HARN_SECRET_NAMESPACE" && value == OsStr::new("synthetic-selected-connector")
        }));
    }

    #[test]
    fn automatic_status_withholds_store_choice_and_does_not_claim_missing_credentials() {
        let guard = crate::test_env::EnvGuard::new(&["HARN_SECRET_NAMESPACE"]);
        guard.set("HARN_SECRET_NAMESPACE", "synthetic-operator-store");
        let environment = connect_process_env("/repo", StatusPurpose::Automatic.credentials());
        assert!(environment
            .iter()
            .any(|(key, value)| key == "HARN_SECRET_PROVIDERS" && value == OsStr::new("env")));
        assert!(!environment
            .iter()
            .any(|(key, _)| key == "HARN_SECRET_NAMESPACE"));
        let mut report = parse_status(&sample_status()).unwrap();
        let connector = &mut report.connectors[0];
        connector.usable = false;
        connector.service = Some(ConnectorServiceDescriptor {
            name: "GitHub".into(),
            description: "Fixture".into(),
            operations: Vec::new(),
        });
        connector.status = ConnectorHealth::MissingAuth;
        connector.missing_secrets = vec!["fixture/token".into()];
        let explicit = StatusPurpose::Explicit.project(report.clone());
        assert_eq!(explicit.connectors[0].status, ConnectorHealth::MissingAuth);
        assert_eq!(explicit.connectors[0].missing_secrets, ["fixture/token"]);
        let automatic = StatusPurpose::Automatic.project(report);
        assert_eq!(automatic.connectors[0].status, ConnectorHealth::Unknown);
        assert!(automatic.connectors[0].missing_secrets.is_empty());
        let unavailable = pipeline_unavailable_facts(&automatic, &[]);
        assert_eq!(unavailable[0]["status"], "unknown");
        assert_eq!(
            unavailable[0]["recovery"],
            "Run /services to check this service's status."
        );
    }

    fn sample_status() -> Value {
        json!({
            "schema_version": 1,
            "manifest": "/repo/harn.toml",
            "connectors": [
                {
                    "id": "github",
                    "installed": true,
                    "usable": false,
                    "status": "missing_auth",
                    "reason": "missing required secrets: github/app-private-key",
                    "auth_type": "github-app",
                    "flow": "github-app",
                    "required_scopes": [],
                    "missing_scopes": [],
                    "required_secrets": ["github/app-private-key", "github/webhook-secret"],
                    "missing_secrets": ["github/app-private-key", "github/webhook-secret"],
                    "credential_environment": [{
                        "secret": "github/app-private-key",
                        "environment_names": ["GITHUB_APP_PRIVATE_KEY"]
                    }],
                    "recovery": {
                        "missing_install": null,
                        "missing_auth": "Store the secrets before enabling GitHub App bindings.",
                        "expired_credentials": "Rotate the key.",
                        "revoked_credentials": null,
                        "missing_scopes": null,
                        "inaccessible_resource": null,
                        "transient_provider_outage": null
                    }
                },
                {
                    "id": "slack",
                    "installed": true,
                    "usable": true,
                    "status": "healthy",
                    "reason": "ready",
                    "recovery": {}
                }
            ]
        })
    }

    #[test]
    fn parses_status_and_health_enum() {
        let report = parse_status(&sample_status()).unwrap();
        assert_eq!(report.schema_version, 1);
        assert_eq!(report.connectors.len(), 2);
        let github = &report.connectors[0];
        assert_eq!(github.id, "github");
        assert!(!github.usable);
        assert_eq!(github.status, ConnectorHealth::MissingAuth);
        assert_eq!(github.status.label(), "missing auth");
        assert_eq!(
            github.credential_environment[0].environment_names,
            ["GITHUB_APP_PRIVATE_KEY"]
        );
        assert_eq!(report.connectors[1].status, ConnectorHealth::Healthy);
    }

    #[test]
    fn parses_standard_harn_envelope_and_rejects_terminal_error() {
        let envelope = json!({
            "schemaVersion": 1,
            "ok": true,
            "data": sample_status(),
            "error": null,
            "warnings": []
        });
        let report = parse_status(&envelope).unwrap();
        assert_eq!(report.connectors.len(), 2);

        let failed = json!({
            "schemaVersion": 1,
            "ok": false,
            "data": null,
            "error": {"code": "missing", "message": "Service is unavailable.", "details": null},
            "warnings": []
        });
        assert_eq!(
            parse_status(&failed).unwrap_err(),
            "connector status failed: Service is unavailable."
        );
    }

    #[test]
    fn unknown_health_state_decodes_to_unknown_not_error() {
        let value = json!({
            "schema_version": 2,
            "connectors": [{
                "id": "future",
                "installed": true,
                "usable": false,
                "status": "brand_new_state",
                "reason": "n/a"
            }]
        });
        let report = parse_status(&value).unwrap();
        assert_eq!(report.connectors[0].status, ConnectorHealth::Unknown);
    }

    #[test]
    fn detail_prefers_recovery_copy_when_unusable() {
        let report = parse_status(&sample_status()).unwrap();
        assert_eq!(
            report.connectors[0].detail(),
            "Store the secrets before enabling GitHub App bindings."
        );
        // Usable connector falls back to its reason.
        assert_eq!(report.connectors[1].detail(), "ready");
    }

    #[test]
    fn render_status_lists_connectors_and_setup_hint() {
        let report = parse_status(&sample_status()).unwrap();
        let rendered = render_status(&report);
        assert!(rendered.contains("Connected services (2):"));
        assert!(rendered.contains("[!] github — missing auth"));
        assert!(rendered.contains("Setup: /services setup github"));
        assert!(rendered.contains("[ok] slack — connected"));
    }

    #[test]
    fn render_status_empty_state_is_not_an_error() {
        let report = ConnectStatusReport {
            schema_version: 1,
            manifest: None,
            connectors: Vec::new(),
        };
        let rendered = render_status(&report);
        assert!(rendered.contains("No connected services are available"));
    }

    #[test]
    fn missing_credentials_do_not_expose_internal_account_names() {
        let status = ConnectorStatus {
            id: "duffel".to_string(),
            service: None,
            installed: true,
            usable: false,
            status: ConnectorHealth::MissingAuth,
            reason: "Missing credential".to_string(),
            auth_type: Some("api_key".to_string()),
            flow: Some("manual".to_string()),
            required_scopes: Vec::new(),
            missing_scopes: Vec::new(),
            required_secrets: vec!["duffel/test-access-token".to_string()],
            missing_secrets: vec!["duffel/test-access-token".to_string()],
            credential_environment: Vec::new(),
            configuration_environment: Vec::new(),
            recovery: RecoveryCopy::default(),
        };

        assert_eq!(status.detail(), "Finish setup to connect this service.");
        assert!(!status.detail().contains("test-access-token"));
    }

    #[test]
    fn setup_connector_reports_available_services_for_unknown_names() {
        let report = parse_status(&sample_status()).unwrap();
        assert_eq!(
            resolve_setup_connector(&report, "github").unwrap(),
            "github"
        );
        assert_eq!(
            resolve_setup_connector(&report, "gitub").unwrap_err(),
            "No connected service matches \"gitub\". Available services: github, slack. Run /services to check their status."
        );
    }

    #[test]
    fn setup_connector_maps_plain_google_name_to_harn_id() {
        let mut report = parse_status(&sample_status()).unwrap();
        report.connectors.push(ConnectorStatus {
            id: "google_workspace".to_string(),
            service: Some(ConnectorServiceDescriptor {
                name: "Google".to_string(),
                description: "Calendar and Gmail".to_string(),
                operations: Vec::new(),
            }),
            installed: true,
            usable: false,
            status: ConnectorHealth::MissingAuth,
            reason: String::new(),
            auth_type: None,
            flow: None,
            required_scopes: Vec::new(),
            missing_scopes: Vec::new(),
            required_secrets: Vec::new(),
            missing_secrets: Vec::new(),
            credential_environment: Vec::new(),
            configuration_environment: Vec::new(),
            recovery: RecoveryCopy::default(),
        });
        assert_eq!(
            resolve_setup_connector(&report, "google").unwrap(),
            "google_workspace"
        );
    }

    #[test]
    fn parses_and_renders_setup_plan() {
        let value = json!({
            "schema_version": 1,
            "connector": "github",
            "installed": true,
            "auth_type": "github-app",
            "required_scopes": [],
            "required_secrets": ["github/app-private-key"],
            "setup_command": ["harn", "connect", "github"],
            "validation_command": ["harn", "connect", "status", "--connector", "github", "--json"],
            "steps": [
                {
                    "id": "authorize",
                    "title": "Authorize connector",
                    "command": ["harn", "connect", "github"],
                    "body": "Store the secrets first."
                }
            ]
        });
        let plan = parse_setup_plan(&value).unwrap();
        assert_eq!(plan.connector, "github");
        let rendered = render_setup_plan(&plan);
        assert!(rendered.contains("github: installed"));
        assert!(rendered.contains("auth: github-app"));
        assert!(rendered.contains("credentials: required"));
        assert!(!rendered.contains("github/app-private-key"));
        assert!(rendered.contains("Authorize connector"));
        assert!(rendered.contains("run: harn connect github"));
        assert!(rendered.contains("validate: harn connect status --connector github --json"));
    }

    #[test]
    fn oauth_plan_uses_safe_launch_command_without_rendering_manual_placeholder() {
        let value = json!({
            "schema_version": 1,
            "connector": "google_workspace",
            "installed": true,
            "auth_type": "oauth2",
            "configuration_environment": [{
                "field": "oauth_client_id",
                "environment_names": ["GOOGLE_OAUTH_CLIENT_ID"]
            }],
            "launch_command": ["harn", "connect", "google_workspace", "--json"],
            "setup_command": ["harn", "connect", "google_workspace", "--client-id", "PLACEHOLDER"],
            "steps": [{
                "id": "authorize",
                "title": "Authorize connector",
                "command": ["harn", "connect", "google_workspace", "--client-id", "PLACEHOLDER"],
                "body": "Sign in in your browser."
            }]
        });
        let plan = parse_setup_plan(&value).unwrap();
        assert_eq!(
            plan.launch_command,
            ["harn", "connect", "google_workspace", "--json"]
        );
        let rendered = render_setup_plan(&plan);
        assert!(rendered.contains("oauth client id can be read from: GOOGLE_OAUTH_CLIENT_ID"));
        assert!(!rendered.contains("PLACEHOLDER"));
    }

    #[test]
    fn parse_connect_stdout_tolerates_leading_log_noise() {
        let stdout =
            "INFO loading manifest\n{\n  \"schema_version\": 1,\n  \"connectors\": []\n}\n";
        let value = parse_connect_stdout(stdout).unwrap();
        assert_eq!(value["schema_version"], json!(1));
    }

    #[test]
    fn assistant_workspace_uses_the_pipeline_owners_connector_manifest() {
        let temp = tempfile::tempdir().unwrap();
        let assistant = temp.path().join("assistant-workspace");
        let product = temp.path().join("burin-code");
        let pipelines = product.join("Resources/pipelines");
        std::fs::create_dir_all(&assistant).unwrap();
        std::fs::create_dir_all(&pipelines).unwrap();
        std::fs::write(product.join("harn.toml"), "[package]\nname = \"test\"\n").unwrap();

        assert_eq!(
            connector_manifest_root_from(&assistant, None, Some(&pipelines)),
            product
        );
    }

    /// REGRESSION GUARD (#6296): declared operations must survive the decode.
    /// Harn has always sent them; this decoder dropped them, which is why a
    /// connector could be usable and still contribute no tools.
    #[test]
    fn service_operations_and_parameters_survive_the_decode() {
        let report = parse_status(&json!({
            "schema_version": 1,
            "connectors": [{
                "id": "acme",
                "usable": true,
                "service": {
                    "name": "Acme",
                    "description": "Does acme things.",
                    "operations": [{
                        "id": "widgets.list",
                        "capability": "widgets.read",
                        "purpose": "List the widgets.",
                        "effect": "read",
                        "environments": ["test"],
                        "parameters": [{
                            "name": "limit",
                            "description": "How many widgets.",
                            "type": "integer",
                            "required": true,
                        }],
                    }],
                },
            }],
        }))
        .expect("status decodes");

        let service = report.connectors[0]
            .service
            .as_ref()
            .expect("service present");
        assert_eq!(service.operations.len(), 1);
        assert_eq!(service.operations[0].id, "widgets.list");
        assert_eq!(service.operations[0].effect, ConnectorOperationEffect::Read);
        assert_eq!(service.operations[0].parameters[0].value_type, "integer");
        assert!(service.operations[0].parameters[0].required);
    }

    /// An effect this build cannot name must not read as a safe read. A
    /// connector built against a newer Harn is exactly where that happens.
    #[test]
    fn unknown_effect_is_treated_as_consequential() {
        let report = parse_status(&json!({
            "schema_version": 1,
            "connectors": [{
                "id": "acme",
                "usable": true,
                "service": {
                    "name": "Acme",
                    "description": "Does acme things.",
                    "operations": [
                        {"id": "widgets.summon", "effect": "summons_a_demon"},
                        {"id": "widgets.unstated"},
                    ],
                },
            }],
        }))
        .expect("unknown policy values must not fail the whole decode");

        let operations = &report.connectors[0]
            .service
            .as_ref()
            .expect("service present")
            .operations;
        for operation in operations {
            assert_eq!(
                operation.effect,
                ConnectorOperationEffect::Consequential,
                "{} must not default to read",
                operation.id
            );
        }
    }

    #[test]
    fn pipeline_facts_carry_only_reachable_connectors() {
        let report = parse_status(&json!({
            "schema_version": 1,
            "connectors": [
                {
                    "id": "reachable",
                    "usable": true,
                    "service": {
                        "name": "Reachable",
                        "description": "Usable.",
                        "operations": [{"id": "things.list", "effect": "read"}],
                    },
                },
                {
                    "id": "unreachable",
                    "usable": false,
                    "service": {
                        "name": "Unreachable",
                        "description": "Missing credentials.",
                        "operations": [{"id": "things.list", "effect": "read"}],
                    },
                },
                // Contract v1: connected, but declares no service at all.
                {"id": "legacy", "usable": true},
            ],
        }))
        .expect("status decodes");

        let facts = pipeline_service_facts(&report);

        assert!(facts.get("reachable").is_some());
        assert!(
            facts.get("unreachable").is_none(),
            "an unusable connector must contribute no tools"
        );
        assert!(
            facts.get("legacy").is_none(),
            "a connector declaring no service block projects nothing"
        );
        assert_eq!(facts["reachable"]["operations"][0]["effect"], "read");
        assert_eq!(facts["reachable"]["provider"], "reachable");
    }

    #[test]
    fn unavailable_pipeline_facts_expose_recovery_without_credentials_or_tools() {
        let report = parse_status(&json!({
            "schema_version": 1,
            "connectors": [
                {
                    "id": "duffel", "installed": true, "usable": false,
                    "status": "missing_auth", "reason": "private diagnostic",
                    "missing_secrets": ["duffel/access-token"],
                    "service": {"name": "Duffel", "description": "Book flights.",
                        "operations": [{"id": "flights.list", "effect": "read"}]},
                    "recovery": {"missing_auth": "Finish Duffel setup."}
                },
                {"id": "healthy", "installed": true, "usable": true,
                    "status": "healthy", "service": {"name": "Healthy", "description": "Ready."}},
                {"id": "unknown", "installed": true, "usable": false,
                    "status": "future_state", "service": {"name": "Unknown", "description": "Unknown."}},
                {"id": "bad id", "installed": true, "usable": false,
                    "status": "missing_auth", "service": {"name": "Malformed", "description": "Bad."}},
                {"id": "empty_name", "installed": true, "usable": false,
                    "status": "missing_auth", "service": {"name": "", "description": "Bad."}},
                {"id": " DISABLED ", "installed": true, "usable": false,
                    "status": "missing_auth", "service": {"name": "Disabled", "description": "Off."}}
            ]
        }))
        .expect("status decodes");

        let facts = pipeline_unavailable_facts(&report, &["disabled"]);
        assert_eq!(
            facts,
            json!([{
                "id": "duffel", "name": "Duffel", "status": "missing_auth",
                "recovery": "Finish Duffel setup."
            }, {
                "id": "unknown", "name": "Unknown", "status": "unknown",
                "recovery": "Run /services to check this service's status."
            }])
        );
        let serialized = facts.to_string();
        assert!(!serialized.contains("duffel/access-token"));
        assert!(!serialized.contains("private diagnostic"));
        assert!(!serialized.contains("flights.list"));
    }
}
