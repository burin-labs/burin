//! Environment-profile command inventory and doctor helpers.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

use crate::text::shell_quote;

const PROFILE_RELATIVE_PATH: &str = ".burin/environment-profile.json";

const SECTIONS: &[SectionSpec] = &[
    SectionSpec {
        key: "setup",
        json_key: "setupCommands",
        title: "Setup",
    },
    SectionSpec {
        key: "test",
        json_key: "testCommands",
        title: "Test",
    },
    SectionSpec {
        key: "service",
        json_key: "serviceCommands",
        title: "Service",
    },
    SectionSpec {
        key: "check",
        json_key: "checkCommands",
        title: "Check",
    },
];

#[derive(Debug, Clone, Copy)]
struct SectionSpec {
    key: &'static str,
    json_key: &'static str,
    title: &'static str,
}

/// One executable command declared by an environment profile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnvProfileCommand {
    pub section: String,
    pub id: String,
    pub label: String,
    pub command: String,
    pub working_directory: String,
    pub environment: Vec<(String, String)>,
    pub reason: String,
}

/// Count summary for one command section in an environment profile.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct EnvProfileCommandSummary {
    pub total: usize,
    pub runnable: usize,
}

/// Side-effect-free validation report for the active environment profile.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct EnvProfileDoctorReport {
    pub profile_path: String,
    pub profile_exists: bool,
    pub source: String,
    pub valid: bool,
    pub schema_version: Option<i64>,
    pub setup_commands: EnvProfileCommandSummary,
    pub test_commands: EnvProfileCommandSummary,
    pub service_commands: EnvProfileCommandSummary,
    pub artifact_policies: usize,
    pub concurrency_guards: usize,
    pub issues: Vec<String>,
}

/// Return the conventional saved environment-profile path for a project root.
#[must_use]
pub fn saved_profile_path(project_root: &Path) -> PathBuf {
    project_root.join(PROFILE_RELATIVE_PATH)
}

/// Derive the environment profile by running the shared Harn implementation
/// (`workspace/env.harn profile --json`, backed by
/// `lib/host/env-profile.harn`) as a standalone `harn run` subprocess. This
/// replaced the native Rust mirror (`burin_tui_host::env_profile`): the Harn
/// module needs no Burin host bridge, so a bare subprocess serves the exact
/// same `{schemaVersion, packageManagers, testCommands, ...}` shape.
pub fn derived_env_profile(project_root: &Path) -> Result<Value, String> {
    // Canonicalize (/var -> /private/var on macOS temp dirs) so the harn
    // sandbox's workspace root and the pipeline's root string agree.
    let canonical =
        std::fs::canonicalize(project_root).unwrap_or_else(|_| project_root.to_path_buf());
    let root = canonical.to_string_lossy();
    let state_dir = tempfile::Builder::new()
        .prefix("burin-env-profile-state-")
        .tempdir()
        .map_err(|error| format!("derive environment profile: create temporary state: {error}"))?;
    let profile = crate::harn_driver::run_pipeline_with_state_dir(
        &root,
        "env",
        &["profile".to_string(), "--json".to_string()],
        false,
        &serde_json::Map::new(),
        state_dir.path(),
    )
    .map_err(|error| format!("derive environment profile: {error}"))?;
    if !profile.get("schemaVersion").is_some_and(Value::is_number) {
        return Err(format!(
            "derive environment profile: unexpected payload {profile}"
        ));
    }
    Ok(profile)
}

/// Load the saved profile when present, else derive it through the shared
/// Harn implementation (the old load-or-build fallback).
pub fn load_or_derive_env_profile(project_root: &Path) -> Result<Value, String> {
    match load_saved_profile(project_root)? {
        Some(profile) => Ok(profile),
        None => derived_env_profile(project_root),
    }
}

/// Load `.burin/environment-profile.json` when it exists.
pub fn load_saved_profile(project_root: &Path) -> Result<Option<Value>, String> {
    let path = saved_profile_path(project_root);
    if !path.exists() {
        return Ok(None);
    }
    let raw = burin_tui_durable_file::read_to_string(&path)
        .map_err(|error| format!("failed to read {}: {error}", path.display()))?;
    let value = serde_json::from_str(&raw)
        .map_err(|error| format!("failed to parse {}: {error}", path.display()))?;
    Ok(Some(value))
}

/// Write `.burin/environment-profile.json` with stable pretty JSON.
pub fn write_saved_profile(project_root: &Path, profile: &Value) -> Result<PathBuf, String> {
    let path = saved_profile_path(project_root);
    crate::burin_dir::ensure_project_burin_dir(project_root).map_err(|error| {
        format!(
            "failed to create {}/.burin: {error}",
            project_root.display()
        )
    })?;
    let mut bytes = serde_json::to_vec_pretty(profile)
        .map_err(|error| format!("failed to serialize environment profile: {error}"))?;
    bytes.push(b'\n');
    burin_tui_durable_file::write_project_file(&path, &bytes)
        .map_err(|error| format!("failed to write {}: {error}", path.display()))?;
    Ok(path)
}

/// Scan the project once through the shared Harn profile and record it in
/// `.burin/environment-profile.json`, where every surface's agent bootstrap
/// reads the repository's declared checks back. Returns what was recorded.
pub fn record_repo_setup(project_root: &Path) -> Result<Value, String> {
    let profile = derived_env_profile(project_root)?;
    let path = write_saved_profile(project_root, &profile)?;
    let checks: Vec<Value> = profile
        .get("checkCommands")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|check| {
            json!({
                "command": check.get("command").cloned().unwrap_or(Value::Null),
                "reason": check.get("reason").cloned().unwrap_or(Value::Null),
            })
        })
        .collect();
    Ok(json!({
        "ok": true,
        "action": "setup",
        "profilePath": path.display().to_string(),
        "checks": checks,
        "conventionFiles": profile.get("conventionFiles").cloned().unwrap_or_else(|| json!([])),
    }))
}

/// Plain-text receipt for [`record_repo_setup`].
#[must_use]
pub fn render_repo_setup(recorded: &Value) -> String {
    let checks = recorded
        .get("checks")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default();
    let mut lines = vec![localized_format!(
        "Recorded declared checks: {} in {}",
        checks.len(),
        recorded
            .get("profilePath")
            .and_then(Value::as_str)
            .unwrap_or(PROFILE_RELATIVE_PATH)
    )];
    for check in checks {
        let command = check.get("command").and_then(Value::as_str).unwrap_or("");
        let reason = check.get("reason").and_then(Value::as_str).unwrap_or("");
        lines.push(format!("  {command}  ({reason})"));
    }
    let conventions: Vec<&str> = recorded
        .get("conventionFiles")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    if !conventions.is_empty() {
        lines.push(localized_format!(
            "Convention files: {}",
            conventions.join(", ")
        ));
    }
    if checks.is_empty() {
        lines.push(
            crate::localization::translate("No Makefile, justfile, package script, or CI check was found; agents start without a check list.")
                .to_string(),
        );
    }
    lines.join("\n")
}

/// Build a side-effect-free doctor report for `.burin/environment-profile.json`
/// (validating it when present, else the derived detected profile) by running
/// the shared Harn implementation (`workspace/env.harn doctor`, backed by
/// `lib/host/env-doctor.harn`). This replaced the native Rust validator
/// (`validate_profile_contract`), whose Swift twin
/// (`RepoEnvironmentProfileDoctor`) was likewise retired; the validation
/// contract now exists exactly once, in Harn.
pub fn profile_doctor_report(project_root: &Path) -> Result<EnvProfileDoctorReport, String> {
    // Canonicalize (/var -> /private/var on macOS temp dirs) so the harn
    // sandbox's workspace root and the pipeline's root string agree.
    let canonical =
        std::fs::canonicalize(project_root).unwrap_or_else(|_| project_root.to_path_buf());
    let root = canonical.to_string_lossy();
    let payload = crate::harn_driver::run_pipeline(
        &root,
        "env",
        &["doctor".to_string(), "--json".to_string()],
        false,
        &serde_json::Map::new(),
    )
    .map_err(|error| format!("environment profile doctor: {error}"))?;
    let report = payload
        .get("report")
        .ok_or_else(|| format!("environment profile doctor: unexpected payload {payload}"))?;
    serde_json::from_value(report.clone())
        .map_err(|error| format!("environment profile doctor: {error}"))
}

/// Build the structured JSON response for `env profile doctor`.
#[must_use]
pub fn profile_doctor_value(report: &EnvProfileDoctorReport) -> Value {
    json!({
        "kind": "env.profile.doctor",
        "text": render_profile_doctor_report(report),
        "doctor": report,
    })
}

/// Render a concise profile-doctor report for the interactive TUI.
#[must_use]
pub fn render_profile_doctor_report(report: &EnvProfileDoctorReport) -> String {
    let status = if report.profile_exists {
        crate::localization::translate("exists")
    } else {
        crate::localization::translate("not written")
    };
    let mut lines = vec![
        crate::localization::translate("Environment profile doctor").to_string(),
        localized_format!("Profile: {} ({status})", report.profile_path, status = status),
        localized_format!("Source: {}", report.source),
        localized_format!("Commands: setup {} runnable / {} total, test {} runnable / {} total, service {} runnable / {} total",
            report.setup_commands.runnable,
            report.setup_commands.total,
            report.test_commands.runnable,
            report.test_commands.total,
            report.service_commands.runnable,
            report.service_commands.total),
        localized_format!("Policies: {} artifact(s), {} concurrency guard(s)",
            report.artifact_policies, report.concurrency_guards),
    ];
    if let Some(schema_version) = report.schema_version {
        lines.push(localized_format!(
            "Schema: {schema_version}",
            schema_version = schema_version
        ));
    }
    if report.valid {
        lines.push(crate::localization::translate("Validation: ok").to_string());
    } else {
        lines.push(crate::localization::translate("Validation: failed").to_string());
        for issue in &report.issues {
            lines.push(format!("  - {issue}"));
        }
    }
    if !report.profile_exists {
        lines.push(
            crate::localization::translate(
                "Next: run /env profile --write or /env profile edit to save an editable profile.",
            )
            .to_string(),
        );
    }
    lines.join("\n")
}

/// Parse an optional section filter accepted by the profile command surfaces.
pub fn parse_section_filter(raw: Option<&str>) -> Result<Option<&'static str>, String> {
    match raw.map(str::trim).filter(|value| !value.is_empty()) {
        None | Some("all") | Some("commands") => Ok(None),
        Some("setup") | Some("setups") => Ok(Some("setup")),
        Some("test") | Some("tests") => Ok(Some("test")),
        Some("service") | Some("services") => Ok(Some("service")),
        Some("check") | Some("checks") => Ok(Some("check")),
        Some(other) => Err(format!(
            "unknown env command section: {other}. Use setup, test, service, check, or all."
        )),
    }
}

/// Parse `env commands [setup|test|service|all]` style arguments.
pub fn parse_command_section_args(args: &[String]) -> Result<Option<String>, String> {
    let mut section = None;
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--json" | "--jsonl" => {}
            "--section" => {
                let value = iter
                    .next()
                    .ok_or_else(|| "env commands --section requires a value.".to_string())?;
                set_command_section(&mut section, value)?;
            }
            other if other.starts_with("--section=") => {
                let value = &other["--section=".len()..];
                if value.trim().is_empty() {
                    return Err("env commands --section requires a value.".to_string());
                }
                set_command_section(&mut section, value)?;
            }
            other if other.starts_with("--") => {
                return Err(format!(
                    "unknown env commands option: {other}. Usage: env commands [setup|test|service|check|all]"
                ));
            }
            other => set_command_section(&mut section, other)?,
        }
    }
    Ok(section)
}

/// Extract setup, test, and service commands from an environment profile.
pub fn commands_from_profile(
    profile: &Value,
    section_filter: Option<&str>,
) -> Result<Vec<EnvProfileCommand>, String> {
    let normalized_filter = parse_section_filter(section_filter)?;
    let mut commands = Vec::new();
    for spec in SECTIONS {
        if normalized_filter.is_some_and(|filter| filter != spec.key) {
            continue;
        }
        let Some(array) = profile.get(spec.json_key).and_then(Value::as_array) else {
            continue;
        };
        for (index, entry) in array.iter().enumerate() {
            let Some(command_text) = entry
                .get("command")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|value| !value.is_empty())
            else {
                continue;
            };
            let id =
                string_field(entry, "id").unwrap_or_else(|| format!("{}-{}", spec.key, index + 1));
            let label = string_field(entry, "label")
                .or_else(|| string_field(entry, "name"))
                .unwrap_or_else(|| command_text.to_string());
            let working_directory = string_field(entry, "workingDirectory")
                .or_else(|| string_field(entry, "cwd"))
                .unwrap_or_else(|| ".".to_string());
            let reason = string_field(entry, "reason").unwrap_or_default();
            let environment = environment_entries(entry.get("environment"));
            commands.push(EnvProfileCommand {
                section: spec.key.to_string(),
                id,
                label,
                command: command_text.to_string(),
                working_directory,
                environment,
                reason,
            });
        }
    }
    Ok(commands)
}

/// Build the structured JSON response for `env commands`.
pub fn commands_value(profile: &Value, section_filter: Option<&str>) -> Result<Value, String> {
    let normalized_filter = parse_section_filter(section_filter)?;
    let commands = commands_from_profile(profile, normalized_filter)?;
    let text = render_command_inventory(&commands, normalized_filter);
    Ok(json!({
        "kind": "env.commands",
        "section": normalized_filter.unwrap_or("all"),
        "count": commands.len(),
        "commands": commands.iter().map(command_to_value).collect::<Vec<_>>(),
        "text": text,
    }))
}

/// Render a concise command inventory for the interactive TUI.
#[must_use]
pub fn render_command_inventory(
    commands: &[EnvProfileCommand],
    section_filter: Option<&str>,
) -> String {
    if commands.is_empty() {
        let scope = section_filter.unwrap_or(crate::localization::translate("all"));
        return localized_format!("Environment profile commands ({scope}): none detected. Run `/env profile` or edit .burin/environment-profile.json to add setup, test, or service commands.", scope = scope);
    }

    let mut lines = vec![localized_format!(
        "Environment profile commands ({})",
        commands.len()
    )];
    for spec in SECTIONS {
        if section_filter.is_some_and(|filter| filter != spec.key) {
            continue;
        }
        let section_commands = commands
            .iter()
            .filter(|command| command.section == spec.key)
            .collect::<Vec<_>>();
        if section_commands.is_empty() {
            continue;
        }
        lines.push(crate::localization::translate(spec.title).to_string());
        for command in section_commands {
            lines.push(format!("  {} - {}", command.id, command.label));
            if !command.reason.is_empty() {
                lines.push(localized_format!("    why: {}", command.reason));
            }
            lines.push(localized_format!("    cwd: {}", command.working_directory));
            lines.push(localized_format!("    cmd: {}", command.command));
            if !command.environment.is_empty() {
                let env = command
                    .environment
                    .iter()
                    .map(|(key, value)| format!("{key}={value}"))
                    .collect::<Vec<_>>()
                    .join(", ");
                lines.push(localized_format!("    env: {env}", env = env));
            }
            lines.push(localized_format!("    run: {}", command_tui_hint(command)));
        }
    }
    lines.join("\n")
}

/// Return the command as an interactive TUI bang-command hint.
#[must_use]
pub fn command_tui_hint(command: &EnvProfileCommand) -> String {
    format!("!{}", command_shell(command))
}

/// Return a shell snippet that runs the command from its profile cwd.
#[must_use]
pub fn command_shell(command: &EnvProfileCommand) -> String {
    let cwd = command.working_directory.trim();
    if cwd.is_empty() || cwd == "." {
        command.command.clone()
    } else {
        format!("cd {} && {}", shell_quote(cwd), command.command)
    }
}

fn command_to_value(command: &EnvProfileCommand) -> Value {
    json!({
        "section": command.section,
        "id": command.id,
        "label": command.label,
        "command": command.command,
        "workingDirectory": command.working_directory,
        "environment": command
            .environment
            .iter()
            .map(|(key, value)| json!({ "name": key, "value": value }))
            .collect::<Vec<_>>(),
        "reason": command.reason,
        "shell": command_shell(command),
        "tuiHint": command_tui_hint(command),
    })
}

fn string_field(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToString::to_string)
}

fn environment_entries(value: Option<&Value>) -> Vec<(String, String)> {
    let Some(object) = value.and_then(Value::as_object) else {
        return Vec::new();
    };
    let mut entries = object
        .iter()
        .filter_map(|(key, value)| {
            let value = value.as_str()?.trim();
            if value.is_empty() {
                None
            } else {
                Some((key.clone(), value.to_string()))
            }
        })
        .collect::<Vec<_>>();
    entries.sort_by(|left, right| left.0.cmp(&right.0));
    entries
}

fn set_command_section(section: &mut Option<String>, value: &str) -> Result<(), String> {
    if section.is_some() {
        return Err(
            "env commands accepts at most one section: setup, test, service, or all.".to_string(),
        );
    }
    let normalized = parse_section_filter(Some(value))?;
    *section = Some(normalized.unwrap_or("all").to_string());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_inventory_extracts_sections_and_run_hints() {
        let profile = json!({
            "setupCommands": [
                {
                    "id": "node-setup-root",
                    "label": "Install Node dependencies",
                    "command": "pnpm install --frozen-lockfile",
                    "environment": {
                        "B": "two",
                        "A": "one",
                        "EMPTY": ""
                    },
                    "reason": "pnpm lockfile present"
                }
            ],
            "testCommands": [
                {
                    "id": "node-test-root",
                    "command": "pnpm test",
                    "workingDirectory": "frontend app"
                }
            ],
            "serviceCommands": [
                {
                    "command": "pnpm dev"
                }
            ]
        });

        let value = commands_value(&profile, None).expect("commands");

        assert_eq!(value["count"], json!(3));
        assert_eq!(value["commands"][0]["environment"][0]["name"], json!("A"));
        assert_eq!(
            value["commands"][1]["shell"],
            json!("cd 'frontend app' && pnpm test")
        );
        assert_eq!(
            value["commands"][1]["tuiHint"],
            json!("!cd 'frontend app' && pnpm test")
        );
        assert!(value["text"]
            .as_str()
            .expect("text")
            .contains("run: !pnpm install --frozen-lockfile"));
    }

    #[test]
    fn command_inventory_filters_by_section() {
        let profile = json!({
            "setupCommands": [{ "command": "make setup" }],
            "testCommands": [{ "command": "make test" }]
        });

        let value = commands_value(&profile, Some("tests")).expect("commands");

        assert_eq!(value["section"], json!("test"));
        assert_eq!(value["count"], json!(1));
        assert_eq!(value["commands"][0]["command"], json!("make test"));
    }

    #[test]
    fn command_inventory_rejects_unknown_sections() {
        let error = commands_value(&json!({}), Some("deploy")).expect_err("section");
        assert!(error.contains("unknown env command section"));
    }

    #[test]
    fn command_arg_parser_accepts_section_flag() {
        let args = vec!["--section=services".to_string(), "--json".to_string()];
        let section = parse_command_section_args(&args).expect("args");
        assert_eq!(section.as_deref(), Some("service"));
    }

    #[test]
    fn command_arg_parser_rejects_duplicate_sections() {
        let args = vec!["test".to_string(), "service".to_string()];
        let error = parse_command_section_args(&args).expect_err("duplicate");
        assert!(error.contains("at most one section"));
    }

    #[test]
    fn saved_profile_loads_existing_json() {
        let dir = tempfile::tempdir().expect("tempdir");
        let profile_path = saved_profile_path(dir.path());
        write_saved_profile(dir.path(), &json!({ "schemaVersion": 1 })).expect("write");

        let loaded = load_saved_profile(dir.path())
            .expect("load")
            .expect("exists");

        assert_eq!(loaded["schemaVersion"], json!(1));
        assert!(profile_path.exists());
    }

    // Profile-doctor validation moved to the shared Harn implementation
    // (`lib/host/env-doctor.harn`); its contract is covered by the pipeline
    // test `pipeline-tests/tests/test_env_doctor.harn` and, end-to-end through
    // the pinned harn binary, by the skip-guarded `env_profile_doctor_*` tests
    // in the headless self-contained runner.
}
