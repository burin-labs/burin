//! Worktree sync manifest helpers shared by interactive and headless commands.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    fs,
    path::{Path, PathBuf},
};

use crate::environment_profile_artifacts::{
    normalize_environment_profile, ArtifactPolicy, ArtifactPolicyStrategy,
    EnvironmentProfileArtifacts,
};

const MANIFEST_RELATIVE_PATH: &str = ".worktreesync.toml";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WorktreeSyncManifest {
    #[serde(default = "default_schema_version", rename = "schema_version")]
    pub schema_version: i64,
    #[serde(default = "default_enabled")]
    pub enabled: bool,
    #[serde(default)]
    pub paths: Vec<WorktreeSyncPath>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WorktreeSyncPath {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default = "default_enabled")]
    pub enabled: bool,
    #[serde(default)]
    pub strategy: WorktreeSyncStrategy,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub macos: Option<WorktreeSyncStrategy>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub linux: Option<WorktreeSyncStrategy>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub windows: Option<WorktreeSyncStrategy>,
    #[serde(default, rename = "delete_extraneous")]
    pub delete_extraneous: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WorktreeSyncStrategy {
    #[default]
    Copy,
    Auto,
    Clone,
    Rsync,
    Skip,
    InstallFromLockfile,
    IsolatePerWorktree,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WorktreeSyncDoctorReport {
    pub manifest_path: String,
    pub manifest_exists: bool,
    pub source: String,
    pub valid: bool,
    pub schema_version: Option<i64>,
    pub enabled: bool,
    pub total_paths: usize,
    pub enabled_paths: usize,
    pub skipped_paths: usize,
    pub issues: Vec<String>,
}

#[must_use]
pub fn manifest_path(project_root: &Path) -> PathBuf {
    project_root.join(MANIFEST_RELATIVE_PATH)
}

pub fn load_manifest(project_root: &Path) -> Result<Option<WorktreeSyncManifest>, String> {
    let path = manifest_path(project_root);
    if !path.exists() {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)
        .map_err(|error| format!("failed to read {}: {error}", path.display()))?;
    toml::from_str(&raw).map(Some).map_err(|error| {
        format!(
            "failed to parse {}: {error}",
            manifest_path(project_root).display()
        )
    })
}

pub fn write_manifest(
    project_root: &Path,
    manifest: &WorktreeSyncManifest,
) -> Result<PathBuf, String> {
    let path = manifest_path(project_root);
    crate::burin_dir::ensure_project_burin_dir(project_root).map_err(|error| {
        format!(
            "failed to create {}/.burin: {error}",
            project_root.display()
        )
    })?;
    let encoded = toml::to_string_pretty(manifest)
        .map_err(|error| format!("failed to serialize worktree sync manifest: {error}"))?;
    let mut body = concat!(
        "# Burin worktree sync plan. Edit this file to choose which project state\n",
        "# can be seeded into linked worktrees.\n"
    )
    .to_string();
    body.push_str(&encoded);
    if !body.ends_with('\n') {
        body.push('\n');
    }
    burin_tui_durable_file::write_project_file(&path, body.as_bytes())
        .map_err(|error| format!("failed to write {}: {error}", path.display()))?;
    Ok(path)
}

pub fn load_or_create_default(
    project_root: &Path,
    detected_profile: &Value,
) -> Result<WorktreeSyncManifest, String> {
    if let Some(manifest) = load_manifest(project_root)? {
        return Ok(manifest);
    }
    let manifest = default_manifest(project_root, detected_profile);
    write_manifest(project_root, &manifest)?;
    Ok(manifest)
}

#[must_use]
pub fn default_manifest(project_root: &Path, detected_profile: &Value) -> WorktreeSyncManifest {
    let mut paths = durable_state_paths();
    let profile = normalize_environment_profile(detected_profile).unwrap_or_default();
    let mut candidates = artifact_policy_paths(&profile);
    candidates.extend(mcp_policy_path(&profile));
    candidates.extend(detected_cache_paths(project_root));
    append_unique(&mut paths, candidates);
    WorktreeSyncManifest {
        schema_version: default_schema_version(),
        enabled: true,
        paths,
    }
}

#[must_use]
pub fn doctor_report(project_root: &Path, detected_profile: &Value) -> WorktreeSyncDoctorReport {
    let path = manifest_path(project_root);
    let exists = path.exists();
    let mut issues = Vec::new();
    let mut source = if exists {
        MANIFEST_RELATIVE_PATH.to_string()
    } else {
        "detected project state".to_string()
    };

    let manifest = if exists {
        match load_manifest(project_root) {
            Ok(manifest) => manifest,
            Err(error) => {
                issues.push(error);
                None
            }
        }
    } else {
        Some(default_manifest(project_root, detected_profile))
    };

    if let Some(manifest) = manifest {
        issues.extend(validate(&manifest));
        WorktreeSyncDoctorReport {
            manifest_path: path.display().to_string(),
            manifest_exists: exists,
            source,
            valid: issues.is_empty(),
            schema_version: Some(manifest.schema_version),
            enabled: manifest.enabled,
            total_paths: manifest.paths.len(),
            enabled_paths: manifest.paths.iter().filter(|entry| entry.enabled).count(),
            skipped_paths: manifest
                .paths
                .iter()
                .filter(|entry| !entry.enabled || entry.strategy == WorktreeSyncStrategy::Skip)
                .count(),
            issues,
        }
    } else {
        if !exists {
            source = "detected project state unavailable".to_string();
            issues.push("detected worktree sync manifest was unavailable.".to_string());
        }
        WorktreeSyncDoctorReport {
            manifest_path: path.display().to_string(),
            manifest_exists: exists,
            source,
            valid: false,
            schema_version: None,
            enabled: false,
            total_paths: 0,
            enabled_paths: 0,
            skipped_paths: 0,
            issues,
        }
    }
}

#[must_use]
pub fn validate(manifest: &WorktreeSyncManifest) -> Vec<String> {
    let mut issues = Vec::new();
    if manifest.schema_version != default_schema_version() {
        issues.push(format!(
            "schema_version must be {}, got {}.",
            default_schema_version(),
            manifest.schema_version
        ));
    }
    let mut seen = HashSet::new();
    for (index, entry) in manifest.paths.iter().enumerate() {
        let key = format!("paths[{index}]");
        let trimmed = entry.path.trim();
        if !is_safe_relative_path(trimmed) {
            issues.push(format!("{key}.path must be a safe relative path."));
        }
        if !seen.insert(trimmed.to_string()) {
            issues.push(format!("{key}.path duplicates another sync path."));
        }
        if entry
            .label
            .as_deref()
            .is_some_and(|label| label.trim().is_empty())
        {
            issues.push(format!("{key}.label must not be empty when present."));
        }
        if entry
            .reason
            .as_deref()
            .is_some_and(|reason| reason.trim().is_empty())
        {
            issues.push(format!("{key}.reason must not be empty when present."));
        }
    }
    issues
}

pub fn command_value(
    project_root: &Path,
    args: &[String],
    detected_profile: &Value,
) -> Result<Value, String> {
    let (action, remaining_args): (&str, &[String]) = match args.split_first() {
        Some((action, remaining)) => (action, remaining),
        None => ("show", &[]),
    };
    match action {
        "show" => {
            parse_no_extra_args(remaining_args, "env sync show")?;
            // `show` is the inspect action of this family: it reads and reports,
            // including reporting honestly that no manifest exists. Writing the
            // default belongs to `init` and `refresh`, which say what they wrote.
            // While `show` materialized the manifest itself, `(exists)` was true
            // of every project it was ever asked about, so there was no state in
            // which it could report the manifest missing.
            let stored = load_manifest(project_root)?;
            let exists = stored.is_some();
            let manifest =
                stored.unwrap_or_else(|| default_manifest(project_root, detected_profile));
            let text = render_manifest(project_root, &manifest, exists);
            Ok(json!({
                "kind": "env.sync",
                "action": "show",
                "manifestPath": manifest_path(project_root).display().to_string(),
                // Typed, so a caller does not have to parse "(exists)" out of prose.
                // When false, `manifest` is the default this project WOULD get.
                "manifestExists": exists,
                "manifest": manifest,
                "text": text,
            }))
        }
        "doctor" | "diagnose" => {
            parse_no_extra_args(remaining_args, "env sync doctor")?;
            let report = doctor_report(project_root, detected_profile);
            Ok(json!({
                "kind": "env.sync",
                "action": "doctor",
                "doctor": report,
                "text": render_doctor_report(&report),
            }))
        }
        "init" => {
            parse_no_extra_args(remaining_args, "env sync init")?;
            let existed = manifest_path(project_root).exists();
            let manifest = load_or_create_default(project_root, detected_profile)?;
            let text = if existed {
                format!(
                    "Worktree sync manifest already exists: {}",
                    manifest_path(project_root).display()
                )
            } else {
                format!(
                    "Created worktree sync manifest: {}",
                    manifest_path(project_root).display()
                )
            };
            Ok(json!({
                "kind": "env.sync",
                "action": "init",
                "created": !existed,
                "manifestPath": manifest_path(project_root).display().to_string(),
                "manifest": manifest,
                "text": text,
            }))
        }
        "refresh" => {
            parse_no_extra_args(remaining_args, "env sync refresh")?;
            let manifest = default_manifest(project_root, detected_profile);
            let path = write_manifest(project_root, &manifest)?;
            Ok(json!({
                "kind": "env.sync",
                "action": "refresh",
                "manifestPath": path.display().to_string(),
                "manifest": manifest,
                "text": format!("Refreshed worktree sync manifest: {}", manifest_path(project_root).display()),
            }))
        }
        "path" => {
            parse_no_extra_args(remaining_args, "env sync path")?;
            let path = manifest_path(project_root);
            let status = if path.exists() {
                "exists"
            } else {
                "not written"
            };
            Ok(json!({
                "kind": "env.sync",
                "action": "path",
                "manifestPath": path.display().to_string(),
                "exists": path.exists(),
                "text": format!("Worktree sync manifest path: {}\nstatus: {status}", path.display()),
            }))
        }
        "edit" => Err("env sync edit is only available in the interactive TUI.".to_string()),
        "--help" | "-h" | "help" => Err(sync_usage()),
        other => Err(format!(
            "Unknown env sync option '{other}'. {}",
            sync_usage()
        )),
    }
}

#[must_use]
pub fn render_manifest(
    project_root: &Path,
    manifest: &WorktreeSyncManifest,
    manifest_exists: bool,
) -> String {
    let status = if manifest_exists {
        crate::localization::translate("exists")
    } else {
        crate::localization::translate("not written")
    };
    let mut lines = vec![
        localized_format!(
            "Worktree sync manifest: {} ({status})",
            manifest_path(project_root).display(),
            status = status
        ),
        localized_format!(
            "Enabled: {}",
            if manifest.enabled {
                crate::localization::translate("yes")
            } else {
                crate::localization::translate("no")
            }
        ),
        localized_format!(
            "Paths: {} enabled / {} total, {} skipped",
            manifest.paths.iter().filter(|entry| entry.enabled).count(),
            manifest.paths.len(),
            manifest
                .paths
                .iter()
                .filter(|entry| !entry.enabled || entry.strategy == WorktreeSyncStrategy::Skip)
                .count()
        ),
    ];
    for entry in &manifest.paths {
        let label = entry.label.as_deref().unwrap_or(&entry.path);
        let state = if entry.enabled {
            crate::localization::translate("enabled")
        } else {
            crate::localization::translate("disabled")
        };
        lines.push(format!(
            "  - {label}: {} [{}; {state}]",
            entry.path,
            strategy_label(entry.strategy)
        ));
    }
    lines.join("\n")
}

#[must_use]
pub fn render_doctor_report(report: &WorktreeSyncDoctorReport) -> String {
    let status = if report.manifest_exists {
        crate::localization::translate("exists")
    } else {
        crate::localization::translate("not written")
    };
    let mut lines = vec![
        crate::localization::translate("Worktree sync doctor").to_string(),
        localized_format!(
            "Manifest: {} ({status})",
            report.manifest_path,
            status = status
        ),
        localized_format!("Source: {}", report.source),
        localized_format!(
            "Enabled: {}",
            if report.enabled {
                crate::localization::translate("yes")
            } else {
                crate::localization::translate("no")
            }
        ),
        localized_format!(
            "Paths: {} enabled / {} total, {} skipped",
            report.enabled_paths,
            report.total_paths,
            report.skipped_paths
        ),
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
    if !report.manifest_exists {
        lines.push(
            crate::localization::translate(
                "Next: run /env sync init or /env sync edit to save an editable manifest.",
            )
            .to_string(),
        );
    }
    lines.join("\n")
}

#[must_use]
pub fn sync_usage() -> String {
    "Usage: env sync [show|doctor|init|refresh|path|edit]".to_string()
}

fn durable_state_paths() -> Vec<WorktreeSyncPath> {
    [
        (".burin/settings.json", "settings"),
        (".burin/mcp.json", "MCP config"),
        (".burin/environment-profile.json", "environment profile"),
        (".burin/worktree-lifecycle.toml", "worktree lifecycle"),
        (".burin/lessons.md", "lessons"),
        (".burin/onboarding", "onboarding"),
        (".burin/commands", "commands"),
        (".burin/index", "index"),
        (".burin/fingerprint.md", "fingerprint"),
        (".burin/context-digests", "context digests"),
        (".burin/templates", "templates"),
        (".harn/metadata", "Harn metadata"),
    ]
    .into_iter()
    .map(|(path, label)| WorktreeSyncPath {
        path: path.to_string(),
        label: Some(label.to_string()),
        enabled: true,
        strategy: WorktreeSyncStrategy::Copy,
        macos: None,
        linux: None,
        windows: None,
        delete_extraneous: false,
        reason: None,
    })
    .collect()
}

fn artifact_policy_paths(profile: &EnvironmentProfileArtifacts) -> Vec<WorktreeSyncPath> {
    profile
        .artifact_policies
        .iter()
        .filter_map(path_from_policy)
        .collect()
}

fn mcp_policy_path(profile: &EnvironmentProfileArtifacts) -> Vec<WorktreeSyncPath> {
    profile
        .mcp_config_policy
        .iter()
        .filter_map(path_from_policy)
        .collect()
}

fn path_from_policy(policy: &ArtifactPolicy) -> Option<WorktreeSyncPath> {
    let path = policy.path.clone();
    let reason = policy.reason.clone();
    match policy.strategy {
        ArtifactPolicyStrategy::SyncFromMain => Some(WorktreeSyncPath {
            path: path.clone(),
            label: Some(path),
            enabled: true,
            strategy: WorktreeSyncStrategy::Copy,
            macos: None,
            linux: None,
            windows: None,
            delete_extraneous: false,
            reason,
        }),
        ArtifactPolicyStrategy::LinkOrInstallFromLockfile => Some(WorktreeSyncPath {
            path: path.clone(),
            label: Some(path),
            enabled: false,
            strategy: WorktreeSyncStrategy::InstallFromLockfile,
            macos: Some(WorktreeSyncStrategy::Clone),
            linux: Some(WorktreeSyncStrategy::Rsync),
            windows: Some(WorktreeSyncStrategy::Rsync),
            delete_extraneous: true,
            reason,
        }),
        ArtifactPolicyStrategy::Exclude => Some(WorktreeSyncPath {
            path: path.clone(),
            label: Some(path),
            enabled: false,
            strategy: WorktreeSyncStrategy::Skip,
            macos: None,
            linux: None,
            windows: None,
            delete_extraneous: false,
            reason,
        }),
        ArtifactPolicyStrategy::IsolatePerWorktree => Some(WorktreeSyncPath {
            path: path.clone(),
            label: Some(path),
            enabled: false,
            strategy: WorktreeSyncStrategy::IsolatePerWorktree,
            macos: None,
            linux: None,
            windows: None,
            delete_extraneous: false,
            reason,
        }),
    }
}

fn detected_cache_paths(project_root: &Path) -> Vec<WorktreeSyncPath> {
    ["node_modules", "Pods", "target", ".build", ".venv"]
        .into_iter()
        .filter(|path| project_root.join(path).exists())
        .map(|path| WorktreeSyncPath {
            path: path.to_string(),
            label: Some(path.to_string()),
            enabled: false,
            strategy: WorktreeSyncStrategy::Skip,
            macos: Some(WorktreeSyncStrategy::Clone),
            linux: Some(WorktreeSyncStrategy::Rsync),
            windows: Some(WorktreeSyncStrategy::Rsync),
            delete_extraneous: true,
            reason: Some(
                "Existing gitignored workspace cache detected in the main checkout.".to_string(),
            ),
        })
        .collect()
}

fn append_unique(paths: &mut Vec<WorktreeSyncPath>, candidates: Vec<WorktreeSyncPath>) {
    for candidate in candidates {
        if !is_safe_relative_path(&candidate.path) {
            continue;
        }
        if paths.iter().any(|entry| entry.path == candidate.path) {
            continue;
        }
        paths.push(candidate);
    }
}

fn parse_no_extra_args(args: &[String], command: &str) -> Result<(), String> {
    if args.is_empty() {
        return Ok(());
    }
    if args.len() == 1 && matches!(args[0].as_str(), "--help" | "-h" | "help") {
        return Err(sync_usage());
    }
    Err(format!("{command} does not accept extra arguments."))
}

fn is_safe_relative_path(path: &str) -> bool {
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed.starts_with('/') {
        return false;
    }
    trimmed
        .split('/')
        .all(|component| !matches!(component, "." | ".." | ""))
}

fn strategy_label(strategy: WorktreeSyncStrategy) -> &'static str {
    match strategy {
        WorktreeSyncStrategy::Copy => "copy",
        WorktreeSyncStrategy::Auto => "auto",
        WorktreeSyncStrategy::Clone => "clone",
        WorktreeSyncStrategy::Rsync => "rsync",
        WorktreeSyncStrategy::Skip => "skip",
        WorktreeSyncStrategy::InstallFromLockfile => "install_from_lockfile",
        WorktreeSyncStrategy::IsolatePerWorktree => "isolate_per_worktree",
    }
}

fn default_schema_version() -> i64 {
    1
}

fn default_enabled() -> bool {
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn profile() -> Value {
        json!({
            "artifactPolicies": [
                {
                    "path": "node_modules",
                    "strategy": "linkOrInstallFromLockfile",
                    "reason": "Install from lockfile."
                },
                {
                    "path": ".cache",
                    "strategy": "exclude",
                    "reason": "Disposable cache."
                }
            ],
            "mcpConfigPolicy": {
                "path": ".burin/mcp.json",
                "strategy": "syncFromMain",
                "reason": "MCP config."
            }
        })
    }

    #[test]
    fn default_manifest_includes_profile_artifact_policies() {
        let dir = tempfile::tempdir().expect("tempdir");
        let manifest = default_manifest(dir.path(), &profile());

        let node_modules = manifest
            .paths
            .iter()
            .find(|entry| entry.path == "node_modules")
            .expect("node_modules");
        assert!(!node_modules.enabled);
        assert_eq!(
            node_modules.strategy,
            WorktreeSyncStrategy::InstallFromLockfile
        );
        assert_eq!(node_modules.linux, Some(WorktreeSyncStrategy::Rsync));
        assert!(manifest
            .paths
            .iter()
            .any(|entry| entry.path == ".burin/mcp.json"));
    }

    #[test]
    fn default_manifest_rejects_the_whole_malformed_profile_projection() {
        let dir = tempfile::tempdir().expect("tempdir");
        let malformed_profile = json!({
            "artifactPolicies": [
                {"path": "profile-only-cache", "strategy": "exclude"},
                {"path": "malformed-output", "strategy": "deleteEverything"}
            ],
            "mcpConfigPolicy": {
                "path": ".burin/mcp.json",
                "strategy": "syncFromMain"
            }
        });

        let manifest = default_manifest(dir.path(), &malformed_profile);

        assert!(!manifest.paths.iter().any(|entry| matches!(
            entry.path.as_str(),
            "profile-only-cache" | "malformed-output"
        )));
        let mcp = manifest
            .paths
            .iter()
            .find(|entry| entry.path == ".burin/mcp.json")
            .expect("default MCP path");
        assert_eq!(mcp.strategy, WorktreeSyncStrategy::Copy);
    }

    #[test]
    fn doctor_reports_missing_manifest_without_writing() {
        let dir = tempfile::tempdir().expect("tempdir");

        let report = doctor_report(dir.path(), &profile());

        assert!(!report.manifest_exists);
        assert!(report.valid);
        assert!(report.total_paths > 0);
        assert!(!manifest_path(dir.path()).exists());
        assert!(render_doctor_report(&report).contains("Validation: ok"));
    }

    #[test]
    fn doctor_reports_malformed_manifest_without_fallback_counts() {
        let dir = tempfile::tempdir().expect("tempdir");
        fs::write(manifest_path(dir.path()), "schema_version =").expect("write");

        let report = doctor_report(dir.path(), &profile());

        assert!(report.manifest_exists);
        assert!(!report.valid);
        assert_eq!(report.total_paths, 0);
        assert!(report.issues[0].contains("failed to parse"));
    }

    #[test]
    fn validate_reports_unsafe_and_duplicate_paths() {
        let manifest = WorktreeSyncManifest {
            schema_version: 99,
            enabled: true,
            paths: vec![
                WorktreeSyncPath {
                    path: "../outside".to_string(),
                    label: None,
                    enabled: true,
                    strategy: WorktreeSyncStrategy::Copy,
                    macos: None,
                    linux: None,
                    windows: None,
                    delete_extraneous: false,
                    reason: None,
                },
                WorktreeSyncPath {
                    path: "../outside".to_string(),
                    label: Some(String::new()),
                    enabled: true,
                    strategy: WorktreeSyncStrategy::Copy,
                    macos: None,
                    linux: None,
                    windows: None,
                    delete_extraneous: false,
                    reason: Some(String::new()),
                },
            ],
        };

        let issues = validate(&manifest);

        assert!(issues.contains(&"schema_version must be 1, got 99.".to_string()));
        assert!(issues.contains(&"paths[0].path must be a safe relative path.".to_string()));
        assert!(issues.contains(&"paths[1].path duplicates another sync path.".to_string()));
        assert!(issues.contains(&"paths[1].label must not be empty when present.".to_string()));
        assert!(issues.contains(&"paths[1].reason must not be empty when present.".to_string()));
    }

    #[test]
    fn command_show_reports_a_missing_manifest_without_writing_one() {
        let dir = tempfile::tempdir().expect("tempdir");

        let value = command_value(dir.path(), &["show".to_string()], &profile()).expect("show");

        assert_eq!(value["kind"], json!("env.sync"));
        assert_eq!(value["action"], json!("show"));
        assert_eq!(value["manifestExists"], json!(false));
        assert!(
            !manifest_path(dir.path()).exists(),
            "show must not write the manifest it was asked to inspect"
        );
        assert!(
            !dir.path().join(".burin").exists(),
            "show must not create .burin in a project it was asked to inspect"
        );
        assert!(value["text"]
            .as_str()
            .expect("text")
            .contains("not written"));
    }

    /// The positive direction. Without this, a `show` that always reported
    /// "not written" would pass the test above while being just as blind as the
    /// version that always reported "exists".
    #[test]
    fn command_show_reports_a_manifest_that_refresh_wrote() {
        let dir = tempfile::tempdir().expect("tempdir");

        command_value(dir.path(), &["refresh".to_string()], &profile()).expect("refresh");
        assert!(manifest_path(dir.path()).exists(), "refresh must write");

        let value = command_value(dir.path(), &["show".to_string()], &profile()).expect("show");

        assert_eq!(value["manifestExists"], json!(true));
        assert!(value["text"].as_str().expect("text").contains("exists"));
    }

    #[test]
    fn command_without_action_defaults_to_show() {
        let dir = tempfile::tempdir().expect("tempdir");

        let value = command_value(dir.path(), &[], &profile()).expect("default show");

        assert_eq!(value["kind"], json!("env.sync"));
        assert_eq!(value["action"], json!("show"));
        // The bare form is `show`, so it inherits show's read-only contract.
        assert_eq!(value["manifestExists"], json!(false));
        assert!(!manifest_path(dir.path()).exists());
    }
}
