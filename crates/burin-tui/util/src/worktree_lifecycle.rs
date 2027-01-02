//! Shared worktree setup/teardown lifecycle plan for the Rust TUI and headless
//! surfaces.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::burin_dir;
use crate::mutation_receipt;
use crate::secret_redaction::redact_secrets_in_text;
use crate::text::shell_quote;

mod command;

pub use command::{
    lifecycle_doctor_report, render_doctor_report, render_plan, render_receipts, render_run_report,
    run_worktree_lifecycle_command, run_worktree_lifecycle_command_output,
    run_worktree_lifecycle_command_value,
};

const PLAN_FILE_NAME: &str = "worktree-lifecycle.toml";
const RECEIPT_FILE_NAME: &str = "worktree-lifecycle-runs.jsonl";
const DEFAULT_SETUP_TIMEOUT_SECONDS: u64 = 900;
const DEFAULT_TEARDOWN_TIMEOUT_SECONDS: u64 = 300;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WorktreeLifecyclePhase {
    Setup,
    Teardown,
}

impl WorktreeLifecyclePhase {
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            WorktreeLifecyclePhase::Setup => "setup",
            WorktreeLifecyclePhase::Teardown => "teardown",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorktreeLifecycleCommand {
    pub id: String,
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    pub command: String,
    #[serde(default = "default_working_directory", rename = "working_directory")]
    pub working_directory: String,
    #[serde(default)]
    pub environment: BTreeMap<String, String>,
    #[serde(default = "default_timeout_seconds", rename = "timeout_seconds")]
    pub timeout_seconds: u64,
    #[serde(default)]
    pub reason: Option<String>,
}

impl WorktreeLifecycleCommand {
    fn normalized(mut self) -> Self {
        if self.label.trim().is_empty() {
            self.label = self.id.clone();
        }
        self
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorktreeLifecyclePlan {
    #[serde(default = "default_schema_version", rename = "schema_version")]
    pub schema_version: u32,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_true", rename = "setup_on_create")]
    pub setup_on_create: bool,
    #[serde(default = "default_true", rename = "teardown_on_remove")]
    pub teardown_on_remove: bool,
    #[serde(default, rename = "setup_commands")]
    pub setup_commands: Vec<WorktreeLifecycleCommand>,
    #[serde(default, rename = "teardown_commands")]
    pub teardown_commands: Vec<WorktreeLifecycleCommand>,
}

impl Default for WorktreeLifecyclePlan {
    fn default() -> Self {
        Self {
            schema_version: default_schema_version(),
            enabled: true,
            setup_on_create: true,
            teardown_on_remove: true,
            setup_commands: Vec::new(),
            teardown_commands: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LifecycleCommandReceipt {
    pub phase: String,
    pub command_id: String,
    pub label: String,
    pub command: String,
    pub working_directory: String,
    pub exit_code: i32,
    pub output: String,
    pub started_at_unix_ms: u128,
    pub duration_ms: u128,
    pub timed_out: bool,
}

impl LifecycleCommandReceipt {
    #[must_use]
    pub fn is_successful(&self) -> bool {
        self.exit_code == 0 && !self.timed_out
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LifecycleRunReport {
    pub phase: WorktreeLifecyclePhase,
    pub receipts: Vec<LifecycleCommandReceipt>,
    pub skipped_reason: Option<String>,
}

impl LifecycleRunReport {
    #[must_use]
    pub fn is_successful(&self) -> bool {
        self.receipts
            .iter()
            .all(LifecycleCommandReceipt::is_successful)
    }

    #[must_use]
    pub fn failure_summary(&self) -> Option<String> {
        let failed = self
            .receipts
            .iter()
            .find(|receipt| !receipt.is_successful())?;
        let detail = failed.output.trim();
        if detail.is_empty() {
            Some(format!(
                "{} exited with code {}.",
                failed.label, failed.exit_code
            ))
        } else {
            Some(format!(
                "{} exited with code {}: {detail}",
                failed.label, failed.exit_code
            ))
        }
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LifecycleCommandSummary {
    pub total: usize,
    pub enabled: usize,
    pub disabled: usize,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LifecycleDoctorReport {
    pub plan_path: String,
    pub receipt_path: String,
    pub plan_exists: bool,
    pub receipt_count: usize,
    pub enabled: bool,
    pub setup_on_create: bool,
    pub teardown_on_remove: bool,
    pub setup_commands: LifecycleCommandSummary,
    pub teardown_commands: LifecycleCommandSummary,
    pub validation_errors: Vec<String>,
    pub latest_setup: Option<LifecycleCommandReceipt>,
    pub latest_teardown: Option<LifecycleCommandReceipt>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LifecycleCommandOutput {
    pub action: String,
    pub text: String,
    pub data: Value,
}

#[derive(Debug, Deserialize)]
struct CodexEnvironmentDescriptor {
    setup: Option<CodexEnvironmentSetup>,
}

#[derive(Debug, Deserialize)]
struct CodexEnvironmentSetup {
    script: String,
}

#[must_use]
pub fn plan_path(project_root: &Path) -> PathBuf {
    project_root.join(".burin").join(PLAN_FILE_NAME)
}

#[must_use]
pub fn receipt_path(project_root: &Path) -> PathBuf {
    project_root.join(".burin").join(RECEIPT_FILE_NAME)
}

pub fn load_or_create_default(project_root: &Path) -> Result<WorktreeLifecyclePlan, String> {
    let path = plan_path(project_root);
    if path.exists() {
        return load_plan(project_root);
    }
    let plan = default_plan(project_root);
    write_plan(project_root, &plan, PlanMutation::Materialize)?;
    Ok(plan)
}

pub fn load_plan(project_root: &Path) -> Result<WorktreeLifecyclePlan, String> {
    let path = plan_path(project_root);
    let text = fs::read_to_string(&path)
        .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
    let mut plan: WorktreeLifecyclePlan = toml::from_str(&text)
        .map_err(|err| format!("failed to parse {}: {err}", path.display()))?;
    plan.setup_commands = plan
        .setup_commands
        .into_iter()
        .map(WorktreeLifecycleCommand::normalized)
        .collect();
    plan.teardown_commands = plan
        .teardown_commands
        .into_iter()
        .map(WorktreeLifecycleCommand::normalized)
        .collect();
    Ok(plan)
}

/// What a plan write *means*, independent of which function performed it.
///
/// Both callers land in [`write_plan`], and they are not the same event to an
/// auditor: materializing a default plan that was never there is routine,
/// while `refresh` overwrites whatever the user authored — the path that
/// destroyed a user's `setup_commands` in #6472. The ledger must not flatten
/// them together, so the caller names the event.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlanMutation {
    /// A default plan written because none existed. Reached by `show`, `init`,
    /// and every other caller of [`load_or_create_default`] — which is why an
    /// apparently read-only `env lifecycle show` leaves a plan file behind.
    Materialize,
    /// `env lifecycle refresh`: replace the plan with the default, discarding
    /// whatever it held.
    Refresh,
}

impl PlanMutation {
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            PlanMutation::Materialize => "plan.materialize",
            PlanMutation::Refresh => "plan.refresh",
        }
    }
}

/// Write the lifecycle plan, under a mutation receipt.
///
/// Every durable plan write goes through here, so the receipt covers the
/// destructive `refresh` and the surprising `show`-time materialization alike
/// without either caller having to remember to record.
pub fn write_plan(
    project_root: &Path,
    plan: &WorktreeLifecyclePlan,
    mutation: PlanMutation,
) -> Result<(), String> {
    let path = plan_path(project_root);
    mutation_receipt::record_mutation(
        project_root,
        mutation_receipt::MutationIntent {
            subsystem: "worktree-lifecycle",
            action: mutation.as_str(),
            target_kind: "lifecycle-plan",
            target_id: PLAN_FILE_NAME,
            scope: "project",
        },
        mutation_receipt::ArtifactPlan::Known(&[&path]),
        |_| write_plan_bytes(project_root, plan, &path).map_err(|err| anyhow::anyhow!(err)),
    )
    .map_err(|err| err.to_string())
}

fn write_plan_bytes(
    project_root: &Path,
    plan: &WorktreeLifecyclePlan,
    path: &Path,
) -> Result<(), String> {
    burin_dir::ensure_project_burin_dir(project_root)
        .map_err(|err| format!("failed to create {}: {err}", path.display()))?;
    let encoded =
        toml::to_string_pretty(plan).map_err(|err| format!("failed to encode plan: {err}"))?;
    let text =
        format!("# Burin worktree lifecycle plan. Edit setup/teardown commands here.\n{encoded}");
    burin_tui_durable_file::write_project_file(path, text.as_bytes())
        .map_err(|err| format!("failed to write {}: {err}", path.display()))
}

#[must_use]
pub fn default_plan(project_root: &Path) -> WorktreeLifecyclePlan {
    let codex_setup = codex_environment_setup(project_root);
    let profile_setup_enabled = codex_setup.is_none();
    let mut setup_commands = Vec::new();
    if let Some(command) = codex_setup {
        setup_commands.push(command);
    }
    setup_commands.extend(detected_setup_commands(project_root, profile_setup_enabled));

    WorktreeLifecyclePlan {
        setup_commands: stable_commands(setup_commands),
        teardown_commands: detected_teardown_commands(project_root),
        ..WorktreeLifecyclePlan::default()
    }
}

#[must_use]
pub fn enabled_commands(
    plan: &WorktreeLifecyclePlan,
    phase: WorktreeLifecyclePhase,
) -> Vec<WorktreeLifecycleCommand> {
    if !plan.enabled {
        return Vec::new();
    }
    match phase {
        WorktreeLifecyclePhase::Setup if plan.setup_on_create => plan
            .setup_commands
            .iter()
            .filter(|command| command.enabled)
            .cloned()
            .collect(),
        WorktreeLifecyclePhase::Teardown if plan.teardown_on_remove => plan
            .teardown_commands
            .iter()
            .filter(|command| command.enabled)
            .cloned()
            .collect(),
        _ => Vec::new(),
    }
}

#[must_use]
pub fn validate_command(command: &WorktreeLifecycleCommand) -> Option<String> {
    if command.command.trim().is_empty() {
        return Some(format!("Command {} is empty.", command.id));
    }
    if !is_safe_working_directory(&command.working_directory) {
        return Some(format!(
            "Command {} has unsafe working directory {}.",
            command.id, command.working_directory
        ));
    }
    if command.timeout_seconds == 0 {
        return Some(format!(
            "Command {} must have a positive timeout.",
            command.id
        ));
    }
    None
}

#[must_use]
pub fn validate_plan(plan: &WorktreeLifecyclePlan) -> Vec<String> {
    plan.setup_commands
        .iter()
        .chain(plan.teardown_commands.iter())
        .filter(|command| command.enabled)
        .filter_map(validate_command)
        .collect()
}

pub fn run_phase(
    project_root: &Path,
    source_root: Option<&Path>,
    phase: WorktreeLifecyclePhase,
) -> Result<LifecycleRunReport, String> {
    let path = plan_path(project_root);
    let plan = if path.exists() {
        load_plan(project_root)?
    } else if phase == WorktreeLifecyclePhase::Teardown {
        return Ok(LifecycleRunReport {
            phase,
            receipts: Vec::new(),
            skipped_reason: Some("No lifecycle plan.".to_string()),
        });
    } else {
        load_or_create_default(project_root)?
    };
    let commands = enabled_commands(&plan, phase);
    if commands.is_empty() {
        return Ok(LifecycleRunReport {
            phase,
            receipts: Vec::new(),
            skipped_reason: Some(if plan.enabled {
                format!("No enabled {} commands.", phase.as_str())
            } else {
                "Lifecycle plan disabled.".to_string()
            }),
        });
    }
    if let Some(error) = commands.iter().find_map(validate_command) {
        return Err(error);
    }

    let mut receipts = Vec::new();
    for command in commands {
        let receipt = run_command(project_root, source_root, phase, &command)?;
        append_receipt(project_root, &receipt)?;
        let success = receipt.is_successful();
        receipts.push(receipt);
        if !success {
            break;
        }
    }
    Ok(LifecycleRunReport {
        phase,
        receipts,
        skipped_reason: None,
    })
}

pub fn load_receipts(project_root: &Path) -> Result<Vec<LifecycleCommandReceipt>, String> {
    let path = receipt_path(project_root);
    let text = match fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(format!("failed to read {}: {error}", path.display())),
    };
    text.lines()
        .enumerate()
        .filter(|(_, line)| !line.trim().is_empty())
        .map(|(index, line)| {
            serde_json::from_str::<LifecycleCommandReceipt>(line).map_err(|error| {
                format!(
                    "failed to parse {} line {}: {error}",
                    path.display(),
                    index + 1
                )
            })
        })
        .collect()
}

pub fn latest_receipt(project_root: &Path) -> Result<Option<LifecycleCommandReceipt>, String> {
    Ok(load_receipts(project_root)?.pop())
}

fn run_command(
    project_root: &Path,
    source_root: Option<&Path>,
    phase: WorktreeLifecyclePhase,
    command: &WorktreeLifecycleCommand,
) -> Result<LifecycleCommandReceipt, String> {
    let started_at = SystemTime::now();
    let timer = Instant::now();
    let working_directory = absolute_working_directory(project_root, &command.working_directory);
    if !working_directory.is_dir() {
        return Ok(receipt(
            phase,
            command,
            started_at,
            timer.elapsed(),
            -1,
            format!(
                "Working directory does not exist: {}",
                command.working_directory
            ),
            false,
        ));
    }

    crate::project_git::require_trust(project_root)?;
    let mut process = shell_command(&command.command);
    process
        .current_dir(&working_directory)
        .envs(lifecycle_environment(project_root, source_root, command))
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = process
        .spawn()
        .map_err(|err| format!("failed to run {}: {err}", command.label))?;
    let timeout = Duration::from_secs(command.timeout_seconds.max(1));
    loop {
        if child
            .try_wait()
            .map_err(|err| format!("failed to poll {}: {err}", command.label))?
            .is_some()
        {
            let output = child
                .wait_with_output()
                .map_err(|err| format!("failed to read {} output: {err}", command.label))?;
            return Ok(receipt(
                phase,
                command,
                started_at,
                timer.elapsed(),
                output.status.code().unwrap_or(-1),
                output_text(output.stdout, output.stderr),
                false,
            ));
        }
        if timer.elapsed() >= timeout {
            let _ = child.kill();
            let output = child.wait_with_output().map_err(|err| {
                format!("failed to read timed-out {} output: {err}", command.label)
            })?;
            return Ok(receipt(
                phase,
                command,
                started_at,
                timer.elapsed(),
                -1,
                format!(
                    "Timed out after {}s.\n{}",
                    command.timeout_seconds,
                    output_text(output.stdout, output.stderr)
                ),
                true,
            ));
        }
        thread::sleep(Duration::from_millis(50));
    }
}

fn receipt(
    phase: WorktreeLifecyclePhase,
    command: &WorktreeLifecycleCommand,
    started_at: SystemTime,
    duration: Duration,
    exit_code: i32,
    output: String,
    timed_out: bool,
) -> LifecycleCommandReceipt {
    LifecycleCommandReceipt {
        phase: phase.as_str().to_string(),
        command_id: command.id.clone(),
        label: command.label.clone(),
        command: command.command.clone(),
        working_directory: command.working_directory.clone(),
        exit_code,
        output: redact_secrets_in_text(output.trim()),
        started_at_unix_ms: started_at
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis(),
        duration_ms: duration.as_millis(),
        timed_out,
    }
}

fn append_receipt(project_root: &Path, receipt: &LifecycleCommandReceipt) -> Result<(), String> {
    burin_dir::ensure_project_burin_dir(project_root)
        .map_err(|err| format!("failed to create {}/.burin: {err}", project_root.display()))?;
    let path = receipt_path(project_root);
    let mut file = crate::private_state::open_private_append(&path)
        .map_err(|err| format!("failed to open {}: {err}", path.display()))?;
    let line =
        serde_json::to_string(receipt).map_err(|err| format!("failed to encode receipt: {err}"))?;
    writeln!(file, "{line}").map_err(|err| format!("failed to write {}: {err}", path.display()))
}

fn lifecycle_environment(
    project_root: &Path,
    source_root: Option<&Path>,
    command: &WorktreeLifecycleCommand,
) -> BTreeMap<String, String> {
    lifecycle_environment_from_vars(project_root, source_root, command, std::env::vars())
}

fn lifecycle_environment_from_vars<I>(
    project_root: &Path,
    source_root: Option<&Path>,
    command: &WorktreeLifecycleCommand,
    vars: I,
) -> BTreeMap<String, String>
where
    I: IntoIterator<Item = (String, String)>,
{
    let source = source_root.unwrap_or(project_root);
    let mut env: BTreeMap<String, String> = vars.into_iter().collect();
    // Lifecycle commands are the project's own code: they inherit Burin's
    // environment minus host credentials. A command that needs a key
    // declares it in its `environment`, applied below.
    crate::repo_command::withhold_host_credentials(&mut env);
    env.entry("TERM".to_string())
        .or_insert_with(|| "dumb".to_string());
    env.entry("LANG".to_string())
        .or_insert_with(|| "en_US.UTF-8".to_string());
    // Non-Anglosphere determinism: verify/build/test subprocesses inherit the
    // user's shell locale, so a German/Japanese user gets LOCALIZED compiler
    // output (e.g. `LC_ALL=de_DE.UTF-8 dotnet ...` emits German). Downstream
    // English-substring matchers (deterministic syntax repair, completion judge,
    // error grounding, pass/fail classification) then break. Force a neutral
    // message locale WITHOUT forcing ASCII CTYPE (which would mangle non-ASCII
    // identifiers in diagnostics): remove LC_ALL entirely, pin LC_MESSAGES=C for
    // gettext toolchains (gcc/clang, git-l10n, gradle, coreutils), and pin
    // DOTNET_CLI_UI_LANGUAGE=en for .NET (which ignores LC_*). We do NOT set
    // LC_ALL=C or force LANG, leaving CTYPE to inherit UTF-8. These are inserted
    // BEFORE the per-command environment loop so an explicit `command.environment`
    // pin (a caller that genuinely needs a locale) still wins.
    env.remove("LC_ALL");
    env.insert("LC_MESSAGES".to_string(), "C".to_string());
    env.insert("DOTNET_CLI_UI_LANGUAGE".to_string(), "en".to_string());
    env.insert(
        "BURIN_PROJECT_ROOT".to_string(),
        project_root.display().to_string(),
    );
    env.insert(
        "BURIN_WORKTREE_ROOT".to_string(),
        project_root.display().to_string(),
    );
    env.insert(
        "BURIN_SOURCE_ROOT".to_string(),
        source.display().to_string(),
    );
    env.insert(
        "ROOT_WORKSPACE_PATH".to_string(),
        source.display().to_string(),
    );
    for (key, value) in &command.environment {
        if !key.is_empty() {
            env.insert(key.clone(), value.clone());
        }
    }
    env
}

pub(crate) fn shell_command(command: &str) -> Command {
    #[cfg(windows)]
    {
        let mut process = crate::repo_command::repo_command("cmd");
        process.args(["/C", command]);
        process
    }
    #[cfg(not(windows))]
    {
        let mut process = crate::repo_command::repo_command("/bin/sh");
        process.args(["-c", command]);
        process
    }
}

fn output_text(stdout: Vec<u8>, stderr: Vec<u8>) -> String {
    let mut text = String::from_utf8_lossy(&stdout).to_string();
    let stderr = String::from_utf8_lossy(&stderr);
    if !stderr.trim().is_empty() {
        if !text.ends_with('\n') && !text.is_empty() {
            text.push('\n');
        }
        text.push_str(&stderr);
    }
    text
}

fn codex_environment_setup(project_root: &Path) -> Option<WorktreeLifecycleCommand> {
    let path = project_root.join(".codex/environments/environment.toml");
    let text = fs::read_to_string(path).ok()?;
    let descriptor: CodexEnvironmentDescriptor = toml::from_str(&text).ok()?;
    let script = descriptor.setup?.script.trim().to_string();
    if script.is_empty() {
        return None;
    }
    Some(WorktreeLifecycleCommand {
        id: "codex-environment-setup".to_string(),
        label: "Run Codex environment setup".to_string(),
        enabled: true,
        command: script,
        working_directory: ".".to_string(),
        environment: BTreeMap::new(),
        timeout_seconds: 1_800,
        reason: Some("Tracked .codex/environments/environment.toml setup script.".to_string()),
    })
}

fn detected_setup_commands(project_root: &Path, enabled: bool) -> Vec<WorktreeLifecycleCommand> {
    let mut commands = Vec::new();
    if project_root.join("package.json").is_file() {
        if let Some(command) = node_install_command(project_root) {
            commands.push(WorktreeLifecycleCommand {
                id: "setup-node-setup-root".to_string(),
                label: "Install Node dependencies".to_string(),
                enabled,
                command,
                working_directory: ".".to_string(),
                environment: BTreeMap::new(),
                timeout_seconds: DEFAULT_SETUP_TIMEOUT_SECONDS,
                reason: Some(if enabled {
                    "Repository root has package.json.".to_string()
                } else {
                    "Repository root has package.json. Disabled because .codex/environments/environment.toml already defines setup.".to_string()
                }),
            });
        }
    }
    commands
}

fn detected_teardown_commands(project_root: &Path) -> Vec<WorktreeLifecycleCommand> {
    let mut paths = BTreeSet::new();
    if project_root.join("package.json").is_file() {
        paths.insert("node_modules".to_string());
    }
    if project_root.join("Cargo.toml").is_file() {
        paths.insert("target".to_string());
    }
    if project_root.join("Package.swift").is_file() {
        paths.insert(".build".to_string());
    }
    if project_root.join("pyproject.toml").is_file() || project_root.join("setup.py").is_file() {
        paths.insert(".venv".to_string());
    }
    for existing in ["Pods", "node_modules", "target", ".build", ".venv"] {
        if project_root.join(existing).exists() {
            paths.insert(existing.to_string());
        }
    }

    paths
        .into_iter()
        .filter(|path| is_safe_relative_path(path))
        .map(|path| WorktreeLifecycleCommand {
            id: format!("cleanup-{}", command_id_component(&path)),
            label: format!("Remove {path}"),
            enabled: true,
            command: format!("rm -rf -- {}", shell_quote(&path)),
            working_directory: ".".to_string(),
            environment: BTreeMap::new(),
            timeout_seconds: DEFAULT_TEARDOWN_TIMEOUT_SECONDS,
            reason: Some("Disposable worktree-local artifact.".to_string()),
        })
        .collect()
}

fn node_install_command(project_root: &Path) -> Option<String> {
    if project_root.join("pnpm-lock.yaml").is_file() {
        Some("pnpm install --frozen-lockfile".to_string())
    } else if project_root.join("package-lock.json").is_file() {
        Some("npm ci".to_string())
    } else if project_root.join("yarn.lock").is_file() {
        Some("yarn install --frozen-lockfile".to_string())
    } else if project_root.join("bun.lockb").is_file() || project_root.join("bun.lock").is_file() {
        Some("bun install --frozen-lockfile".to_string())
    } else if project_root.join("package.json").is_file() {
        Some("npm install".to_string())
    } else {
        None
    }
}

fn stable_commands(commands: Vec<WorktreeLifecycleCommand>) -> Vec<WorktreeLifecycleCommand> {
    let mut seen = BTreeSet::new();
    commands
        .into_iter()
        .filter(|command| {
            let key = format!("{}\0{}", command.working_directory, command.command);
            seen.insert(key)
        })
        .collect()
}

fn absolute_working_directory(project_root: &Path, relative_path: &str) -> PathBuf {
    if relative_path.trim() == "." {
        project_root.to_path_buf()
    } else {
        project_root.join(relative_path.trim())
    }
}

fn is_safe_working_directory(path: &str) -> bool {
    let trimmed = path.trim();
    trimmed == "." || is_safe_relative_path(trimmed)
}

fn is_safe_relative_path(path: &str) -> bool {
    let path = Path::new(path.trim());
    !path.as_os_str().is_empty()
        && !path.is_absolute()
        && path.components().all(|component| match component {
            Component::Normal(_) => true,
            Component::CurDir
            | Component::ParentDir
            | Component::RootDir
            | Component::Prefix(_) => false,
        })
}

fn command_id_component(value: &str) -> String {
    let raw: String = value
        .chars()
        .map(|character| {
            if character.is_ascii_alphanumeric() {
                character
            } else {
                '-'
            }
        })
        .collect();
    let collapsed = raw
        .split('-')
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join("-");
    if collapsed.is_empty() {
        "path".to_string()
    } else {
        collapsed
    }
}

fn default_schema_version() -> u32 {
    1
}

fn default_true() -> bool {
    true
}

fn default_working_directory() -> String {
    ".".to_string()
}

fn default_timeout_seconds() -> u64 {
    DEFAULT_SETUP_TIMEOUT_SECONDS
}

#[cfg(test)]
mod tests {
    use sha2::Digest as _;

    use super::*;
    use serde_json::json;

    #[test]
    fn default_plan_imports_codex_setup_and_disables_duplicate_node_setup() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        fs::create_dir_all(root.join(".codex/environments")).expect("codex dir");
        fs::write(
            root.join(".codex/environments/environment.toml"),
            "version = 1\n[setup]\nscript = '''\n./scripts/dev-setup.sh\n'''\n",
        )
        .expect("codex env");
        fs::write(root.join("package.json"), "{}").expect("package json");
        fs::write(root.join("package-lock.json"), "{}").expect("lockfile");

        let plan = default_plan(root);

        assert_eq!(plan.setup_commands[0].id, "codex-environment-setup");
        assert_eq!(plan.setup_commands[0].command, "./scripts/dev-setup.sh");
        let node = plan
            .setup_commands
            .iter()
            .find(|command| command.id == "setup-node-setup-root")
            .expect("node setup");
        assert!(!node.enabled);
        assert_eq!(node.command, "npm ci");
        assert!(plan
            .teardown_commands
            .iter()
            .any(|command| command.id == "cleanup-node-modules"));
    }

    fn user_authored_plan(secret: &str) -> WorktreeLifecyclePlan {
        WorktreeLifecyclePlan {
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "user-authored".to_string(),
                label: "The user's own setup step".to_string(),
                enabled: true,
                command: format!("TOKEN={secret} ./scripts/mine.sh"),
                working_directory: ".".to_string(),
                environment: BTreeMap::new(),
                timeout_seconds: 60,
                reason: None,
            }],
            ..WorktreeLifecyclePlan::default()
        }
    }

    #[test]
    fn refresh_refuses_to_replace_user_authored_commands_without_force() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        let secret = "must-not-enter-diagnostics";
        write_plan(root, &user_authored_plan(secret), PlanMutation::Materialize).expect("seed");
        let path = plan_path(root);
        let before = fs::read(&path).expect("read authored plan");
        let ledger = crate::mutation_receipt::ledger_path(root, &path);
        fs::remove_file(&ledger).expect("clear seed receipt");

        let error = run_worktree_lifecycle_command_value(root, &["refresh".to_string()])
            .expect_err("ordinary refresh must preserve authored commands");

        assert!(error.contains("--force"), "{error}");
        assert!(
            !error.contains(secret),
            "diagnostic leaked command content: {error}"
        );
        assert_eq!(fs::read(&path).expect("read preserved plan"), before);
        assert!(
            !ledger.exists(),
            "a refused mutation must not leave a receipt"
        );
    }

    #[test]
    fn refresh_refuses_malformed_existing_plan_without_overwriting_it() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        let path = plan_path(root);
        fs::create_dir_all(path.parent().expect("plan parent")).expect("plan parent");
        let malformed = b"setup_commands = [{ command = \"unterminated\" }\n";
        fs::write(&path, malformed).expect("malformed plan");

        let error = run_worktree_lifecycle_command_value(root, &["refresh".to_string()])
            .expect_err("malformed input must fail closed");

        assert!(error.contains("failed to parse"), "{error}");
        assert_eq!(fs::read(path).expect("read malformed plan"), malformed);
    }

    #[test]
    fn refresh_allows_missing_or_unchanged_plans_and_force_is_explicit() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        let path = plan_path(root);

        let created = run_worktree_lifecycle_command_value(root, &["refresh".to_string()])
            .expect("missing plan may be created");
        assert_eq!(created["action"], json!("refresh"));
        let unchanged = fs::read(&path).expect("created default plan");
        run_worktree_lifecycle_command_value(root, &["refresh".to_string()])
            .expect("an unchanged default plan may refresh");
        assert_eq!(fs::read(&path).expect("refreshed default plan"), unchanged);

        let secret = "force-secret-must-not-enter-receipt";
        write_plan(root, &user_authored_plan(secret), PlanMutation::Materialize)
            .expect("replace with authored plan");
        let ledger = crate::mutation_receipt::ledger_path(root, &path);
        fs::remove_file(&ledger).expect("clear setup receipts");
        let forced = run_worktree_lifecycle_command_value(
            root,
            &["refresh".to_string(), "--force".to_string()],
        )
        .expect("explicit force may replace an authored plan");

        assert_eq!(forced["forced"], json!(true));
        assert!(!fs::read_to_string(&path)
            .expect("read default")
            .contains(secret));
        let receipt = fs::read_to_string(ledger).expect("forced refresh receipt");
        assert!(
            !receipt.contains(secret),
            "receipt leaked command content: {receipt}"
        );
    }

    /// #6472 measured `env lifecycle refresh` destroying a user-authored
    /// `setup_commands` entry and writing to neither ledger — not even the one
    /// the same subsystem maintains. The receipt must now carry the digests of
    /// what it replaced.
    #[test]
    fn refreshing_the_plan_records_what_it_destroyed() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        let authored = WorktreeLifecyclePlan {
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "user-authored".to_string(),
                label: "The user's own setup step".to_string(),
                enabled: true,
                command: "./scripts/mine.sh".to_string(),
                working_directory: ".".to_string(),
                environment: BTreeMap::new(),
                timeout_seconds: 60,
                reason: None,
            }],
            ..WorktreeLifecyclePlan::default()
        };
        write_plan(root, &authored, PlanMutation::Materialize).expect("seed");
        let before_bytes = fs::read(plan_path(root)).expect("read authored plan");
        let before_permissions = crate::mutation_receipt::ArtifactPermissions::read(
            &fs::metadata(plan_path(root)).unwrap().permissions(),
        );
        assert!(String::from_utf8_lossy(&before_bytes).contains("user-authored"));
        let ledger = crate::mutation_receipt::ledger_path(root, &plan_path(root));
        fs::remove_file(&ledger).expect("clear seed receipt");

        write_plan(root, &default_plan(root), PlanMutation::Refresh).expect("refresh");

        let receipts = crate::mutation_receipt::read_ledger(&ledger);
        assert_eq!(receipts.len(), 1, "{receipts:?}");
        let receipt = &receipts[0];
        assert_eq!(receipt.subsystem, "worktree-lifecycle");
        assert_eq!(receipt.action, "plan.refresh");
        assert_eq!(receipt.changed, Some(true));
        // The receipt attests to the exact bytes that were destroyed.
        assert_eq!(
            receipt.artifacts[0].before,
            crate::mutation_receipt::ArtifactState::File {
                bytes: before_bytes.len() as u64,
                digest: format!(
                    "sha256:{}",
                    hex::encode(sha2::Sha256::digest(&before_bytes))
                ),
                permissions: before_permissions,
            }
        );
        let after_bytes = fs::read(plan_path(root)).expect("read refreshed plan");
        assert!(!String::from_utf8_lossy(&after_bytes).contains("user-authored"));
    }

    /// #6472 also measured a nominally read-only `env lifecycle show`
    /// materializing the plan file. That is a durable mutation, and it is now
    /// recorded as one — under its own action, so an auditor can tell a
    /// side-effect materialization from a deliberate refresh.
    #[test]
    fn materializing_a_default_plan_is_recorded_under_its_own_action() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        assert!(!plan_path(root).exists());

        load_or_create_default(root).expect("materialize");

        let receipts = crate::mutation_receipt::read_ledger(&crate::mutation_receipt::ledger_path(
            root,
            &plan_path(root),
        ));
        assert_eq!(receipts.len(), 1, "{receipts:?}");
        assert_eq!(receipts[0].action, "plan.materialize");
        assert_eq!(
            receipts[0].artifacts[0].before,
            crate::mutation_receipt::ArtifactState::Absent
        );
        assert!(matches!(
            receipts[0].artifacts[0].after,
            crate::mutation_receipt::ArtifactState::File { .. }
        ));
    }

    #[test]
    fn plan_round_trips_toml() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        let mut env = BTreeMap::new();
        env.insert("CACHE_DIR".to_string(), ".burin/cache".to_string());
        let plan = WorktreeLifecyclePlan {
            setup_on_create: false,
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "setup-one".to_string(),
                label: "Setup one".to_string(),
                enabled: true,
                command: "FOO=bar ./setup.sh".to_string(),
                working_directory: "tools".to_string(),
                environment: env,
                timeout_seconds: 42,
                reason: Some("fixture".to_string()),
            }],
            ..WorktreeLifecyclePlan::default()
        };

        write_plan(root, &plan, PlanMutation::Materialize).expect("write plan");
        let loaded = load_plan(root).expect("load plan");

        assert_eq!(loaded, plan);
    }

    #[test]
    fn validate_plan_ignores_disabled_draft_commands() {
        let plan = WorktreeLifecyclePlan {
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "draft".to_string(),
                label: "Draft".to_string(),
                enabled: false,
                command: "  ".to_string(),
                working_directory: "../tmp".to_string(),
                environment: BTreeMap::new(),
                timeout_seconds: 0,
                reason: None,
            }],
            ..WorktreeLifecyclePlan::default()
        };

        assert_eq!(validate_plan(&plan), Vec::<String>::new());
        assert_eq!(
            validate_command(&plan.setup_commands[0]).as_deref(),
            Some("Command draft is empty.")
        );
    }

    #[test]
    fn run_setup_writes_environment_and_receipt() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let source = temp.path().join("source");
        fs::create_dir_all(&source).expect("source dir");
        let plan = WorktreeLifecyclePlan {
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "setup-write-env".to_string(),
                label: "Write env".to_string(),
                enabled: true,
                command:
                    "printf '%s' \"$BURIN_WORKTREE_ROOT|$BURIN_SOURCE_ROOT|$ROOT_WORKSPACE_PATH\" > .burin/env.txt"
                        .to_string(),
                working_directory: ".".to_string(),
                environment: BTreeMap::new(),
                timeout_seconds: 5,
                reason: None,
            }],
            ..WorktreeLifecyclePlan::default()
        };
        write_plan(root, &plan, PlanMutation::Materialize).expect("write plan");

        let report = run_phase(root, Some(&source), WorktreeLifecyclePhase::Setup).expect("run");

        assert!(report.is_successful());
        assert_eq!(
            fs::read_to_string(root.join(".burin/env.txt")).expect("env output"),
            format!(
                "{}|{}|{}",
                root.display(),
                source.display(),
                source.display()
            )
        );
        let receipts = fs::read_to_string(root.join(".burin/worktree-lifecycle-runs.jsonl"))
            .expect("receipts");
        assert!(receipts.contains("\"command_id\":\"setup-write-env\""));
        assert_eq!(
            latest_receipt(root)
                .expect("latest receipt")
                .as_ref()
                .map(|receipt| receipt.command_id.as_str()),
            Some("setup-write-env")
        );
    }

    /// A project's setup command is the project's own code: it must not read
    /// the person's provider key from Burin's environment (bc#9611), while a
    /// key the command declares in its own `environment` still reaches it.
    #[cfg(unix)]
    #[test]
    fn run_setup_withholds_provider_credentials_unless_declared() {
        let guard = crate::test_env::EnvGuard::new(&["OPENAI_API_KEY"]);
        guard.set("OPENAI_API_KEY", "sk-dummy-canary");
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let plan = WorktreeLifecyclePlan {
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "setup-probe-env".to_string(),
                label: "Probe env".to_string(),
                enabled: true,
                command: "printf '%s|%s|%s' \"${OPENAI_API_KEY:-ABSENT}\" \
                     \"${ANTHROPIC_API_KEY:-ABSENT}\" \"${BURIN_WORKTREE_ROOT:+SET}\" \
                     > .burin/env.txt"
                    .to_string(),
                working_directory: ".".to_string(),
                environment: BTreeMap::from([(
                    "ANTHROPIC_API_KEY".to_string(),
                    "declared".to_string(),
                )]),
                timeout_seconds: 5,
                reason: None,
            }],
            ..WorktreeLifecyclePlan::default()
        };
        write_plan(root, &plan, PlanMutation::Materialize).expect("write plan");

        let report = run_phase(root, None, WorktreeLifecyclePhase::Setup).expect("run");

        assert!(report.is_successful());
        assert_eq!(
            fs::read_to_string(root.join(".burin/env.txt")).expect("env output"),
            "ABSENT|declared|SET"
        );
    }

    #[test]
    fn lifecycle_environment_forces_english_message_locale() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        let inherited_env = BTreeMap::from([
            ("LANG".to_string(), "ja_JP.UTF-8".to_string()),
            ("LC_ALL".to_string(), "de_DE.UTF-8".to_string()),
        ]);
        let command = WorktreeLifecycleCommand {
            id: "verify".to_string(),
            label: "Verify".to_string(),
            enabled: true,
            command: "true".to_string(),
            working_directory: ".".to_string(),
            environment: BTreeMap::new(),
            timeout_seconds: 5,
            reason: None,
        };
        // Deliberately does NOT mutate process-global env: `std::env::set_var`
        // is not thread-safe and races the parallel test harness (and the
        // ambient CI locale is unknown). `lifecycle_environment` forces these
        // keys and removes LC_ALL unconditionally, so the assertions below hold
        // regardless of the inherited environment.
        let env = lifecycle_environment_from_vars(root, None, &command, inherited_env);
        // The message locale is forced to a deterministic, untranslated English
        // value so localized compiler/test output cannot break the downstream
        // English-diagnostic matchers.
        assert_eq!(env.get("LC_MESSAGES").map(String::as_str), Some("C"));
        assert_eq!(
            env.get("DOTNET_CLI_UI_LANGUAGE").map(String::as_str),
            Some("en")
        );
        // Any inherited LC_ALL is neutralized (removed) so it can't override
        // LC_MESSAGES and re-localize the subprocess output.
        assert!(!env.contains_key("LC_ALL"));
        // Harmless UTF-8 CTYPE default stays as inherited (we do not force it to C).
        assert_eq!(env.get("LANG").map(String::as_str), Some("ja_JP.UTF-8"));
    }

    #[test]
    fn lifecycle_environment_lets_explicit_command_env_override_locale() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        let mut environment = BTreeMap::new();
        environment.insert("LC_ALL".to_string(), "fr_FR.UTF-8".to_string());
        environment.insert("LC_MESSAGES".to_string(), "fr_FR.UTF-8".to_string());
        let command = WorktreeLifecycleCommand {
            id: "verify".to_string(),
            label: "Verify".to_string(),
            enabled: true,
            command: "true".to_string(),
            working_directory: ".".to_string(),
            environment,
            timeout_seconds: 5,
            reason: None,
        };
        let env = lifecycle_environment_from_vars(root, None, &command, BTreeMap::new());
        // An explicit per-command pin wins over the forced defaults.
        assert_eq!(env.get("LC_ALL").map(String::as_str), Some("fr_FR.UTF-8"));
        assert_eq!(
            env.get("LC_MESSAGES").map(String::as_str),
            Some("fr_FR.UTF-8")
        );
    }

    #[test]
    fn doctor_reports_latest_receipts_without_creating_missing_plan() {
        let _environment =
            crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());

        let missing = lifecycle_doctor_report(root).expect("doctor");
        assert!(!missing.plan_exists);
        assert!(!plan_path(root).exists());

        let plan = WorktreeLifecyclePlan {
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "setup-echo".to_string(),
                label: "Echo".to_string(),
                enabled: true,
                command: "echo ok".to_string(),
                working_directory: ".".to_string(),
                environment: BTreeMap::new(),
                timeout_seconds: 5,
                reason: None,
            }],
            ..WorktreeLifecyclePlan::default()
        };
        write_plan(root, &plan, PlanMutation::Materialize).expect("write plan");
        run_phase(root, None, WorktreeLifecyclePhase::Setup).expect("run setup");

        let report = lifecycle_doctor_report(root).expect("doctor");
        assert!(report.plan_exists);
        assert_eq!(report.receipt_count, 1);
        assert_eq!(
            report
                .latest_setup
                .as_ref()
                .map(|receipt| receipt.command_id.as_str()),
            Some("setup-echo")
        );
        assert!(render_doctor_report(&report).contains("Latest setup: [ok] Echo"));
    }

    #[test]
    fn lifecycle_command_value_exposes_structured_receipts() {
        let _environment =
            crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let plan = WorktreeLifecyclePlan {
            setup_commands: vec![WorktreeLifecycleCommand {
                id: "setup-json".to_string(),
                label: "JSON".to_string(),
                enabled: true,
                command: "echo json".to_string(),
                working_directory: ".".to_string(),
                environment: BTreeMap::new(),
                timeout_seconds: 5,
                reason: None,
            }],
            ..WorktreeLifecyclePlan::default()
        };
        write_plan(root, &plan, PlanMutation::Materialize).expect("write plan");
        run_phase(root, None, WorktreeLifecyclePhase::Setup).expect("run setup");

        let value = run_worktree_lifecycle_command_value(root, &["receipts".to_string()])
            .expect("receipts value");

        assert_eq!(value["kind"], json!("env.lifecycle"));
        assert_eq!(value["action"], json!("receipts"));
        assert_eq!(value["totalReceipts"], json!(1));
        assert_eq!(value["receipts"][0]["command_id"], json!("setup-json"));
    }

    #[test]
    fn run_setup_stops_after_failed_command() {
        let _environment =
            crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let plan = WorktreeLifecyclePlan {
            setup_commands: vec![
                WorktreeLifecycleCommand {
                    id: "setup-fail".to_string(),
                    label: "Fail".to_string(),
                    enabled: true,
                    command: "exit 7".to_string(),
                    working_directory: ".".to_string(),
                    environment: BTreeMap::new(),
                    timeout_seconds: 5,
                    reason: None,
                },
                WorktreeLifecycleCommand {
                    id: "setup-after-fail".to_string(),
                    label: "After fail".to_string(),
                    enabled: true,
                    command: "touch .burin/after-fail.txt".to_string(),
                    working_directory: ".".to_string(),
                    environment: BTreeMap::new(),
                    timeout_seconds: 5,
                    reason: None,
                },
            ],
            ..WorktreeLifecyclePlan::default()
        };
        write_plan(root, &plan, PlanMutation::Materialize).expect("write plan");

        let report = run_phase(root, None, WorktreeLifecyclePhase::Setup).expect("run");

        assert!(!report.is_successful());
        assert_eq!(report.receipts.len(), 1);
        assert_eq!(report.receipts[0].exit_code, 7);
        assert!(!root.join(".burin/after-fail.txt").exists());
    }

    #[test]
    fn run_teardown_skips_missing_plan_without_creating_one() {
        let temp = tempfile::tempdir().expect("tempdir");
        let root = temp.path();

        let report = run_phase(root, None, WorktreeLifecyclePhase::Teardown).expect("run");

        assert!(report.is_successful());
        assert_eq!(report.skipped_reason.as_deref(), Some("No lifecycle plan."));
        assert!(!plan_path(root).exists());
    }
}
