use std::fs;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use burin_tui_protocol::{HostResponse, JSONRPC_METHOD_NOT_FOUND};
use burin_tui_util::project_git::{
    limit_project_git, project_git, project_git_change_within, require_trust,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use time::{format_description::well_known::Rfc3339, Duration, OffsetDateTime};

pub fn dispatch(op: &str, args: &Value, default_project_root: &Path) -> HostResponse {
    let value = match op {
        "gh_snapshot" => gh_snapshot(args, default_project_root),
        "prepare_worktree" => prepare_worktree(args, default_project_root),
        "run_commands" => run_commands(args, default_project_root),
        "commit_and_push" => commit_and_push(args, default_project_root),
        "persist_bundle" => persist_json_value(args, default_project_root, "bundle", "bundle.json"),
        "persist_report" => persist_json_value(args, default_project_root, "report", "report.json"),
        "log_query" => log_query(args),
        "append_supervision" => append_supervision(),
        "resolve_repository" => resolve_repository(args, default_project_root),
        "now_iso" => json!(now_iso()),
        "schedule_iso" => schedule_iso(args),
        _ => {
            return HostResponse::Err {
                code: JSONRPC_METHOD_NOT_FOUND,
                message: format!("host operation 'prmonitor.{op}' is not supported"),
            };
        }
    };
    HostResponse::Ok(value)
}

#[derive(Debug)]
struct ProcessResult {
    exit_code: i32,
    output: String,
}

#[derive(Debug)]
struct GhSnapshotArgs {
    repository: String,
    pr_number: i64,
    project_root: PathBuf,
}

impl GhSnapshotArgs {
    fn from_value(args: &Value, default_project_root: &Path) -> Self {
        Self {
            repository: string_field(args, "repository"),
            pr_number: int_field(args, "pr_number"),
            project_root: project_root_arg(args, default_project_root),
        }
    }
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct GhPullRequest {
    number: Option<i64>,
    title: Option<String>,
    url: Option<String>,
    head_ref_name: Option<String>,
    base_ref_name: Option<String>,
    head_ref_oid: Option<String>,
    mergeable: Option<Value>,
    merged: Option<bool>,
    state: Option<String>,
    merged_at: Option<String>,
    updated_at: Option<String>,
    status_check_rollup: Option<Vec<Value>>,
    reviews: Option<Vec<Value>>,
}

fn gh_snapshot(args: &Value, default_project_root: &Path) -> Value {
    let args = GhSnapshotArgs::from_value(args, default_project_root);
    if args.repository.is_empty() || args.pr_number <= 0 {
        return json!({ "error": "gh_snapshot requires {repository, pr_number}" });
    }

    let result = run_gh(
        &[
            "pr".to_string(),
            "view".to_string(),
            args.pr_number.to_string(),
            "--repo".to_string(),
            args.repository.clone(),
            "--json".to_string(),
            "number,title,url,headRefName,baseRefName,headRefOid,mergeable,state,mergedAt,updatedAt,statusCheckRollup,reviews".to_string(),
        ],
        &args.project_root,
    );
    if result.exit_code != 0 {
        return json!({ "error": format!("gh_unavailable: {}", result.output) });
    }

    match serde_json::from_str::<GhPullRequest>(&result.output) {
        Ok(pr) => gh_pull_request_value(pr, args.pr_number),
        Err(_) => json!({ "error": "gh_decode_failed" }),
    }
}

fn gh_pull_request_value(pr: GhPullRequest, fallback_number: i64) -> Value {
    let is_merged = is_merged(&pr);
    json!({
        "pullRequestNumber": pr.number.unwrap_or(fallback_number),
        "title": pr.title.unwrap_or_else(|| format!("PR #{fallback_number}")),
        "url": pr.url,
        "headRef": pr.head_ref_name.unwrap_or_else(|| "HEAD".to_string()),
        "baseRef": pr.base_ref_name.unwrap_or_else(|| "main".to_string()),
        "headSHA": pr.head_ref_oid,
        "isMerged": is_merged,
        "mergeable": mergeable_value(pr.mergeable),
        "checks": checks_value(pr.status_check_rollup),
        "reviews": reviews_value(pr.reviews),
        "updatedAt": pr.updated_at,
    })
}

fn is_merged(pr: &GhPullRequest) -> bool {
    pr.merged.unwrap_or(false)
        || pr
            .state
            .as_deref()
            .is_some_and(|state| state.eq_ignore_ascii_case("MERGED"))
        || pr
            .merged_at
            .as_deref()
            .is_some_and(|value| !value.is_empty())
}

fn mergeable_value(value: Option<Value>) -> Value {
    match value {
        Some(Value::Bool(value)) => Value::Bool(value),
        Some(Value::String(value)) => match value.to_ascii_uppercase().as_str() {
            "MERGEABLE" => Value::Bool(true),
            "CONFLICTING" => Value::Bool(false),
            _ => Value::Null,
        },
        _ => Value::Null,
    }
}

fn checks_value(items: Option<Vec<Value>>) -> Value {
    Value::Array(
        items
            .unwrap_or_default()
            .into_iter()
            .map(|item| {
                json!({
                    "name": string_field(&item, "name")
                        .if_empty_then(|| string_field(&item, "context"))
                        .if_empty_then(|| "check".to_string()),
                    "workflowName": nullable_string_field(&item, "workflowName"),
                    "status": string_field(&item, "status").if_empty_then(|| "UNKNOWN".to_string()),
                    "conclusion": nullable_string_field(&item, "conclusion"),
                    "startedAt": nullable_string_field(&item, "startedAt"),
                    "completedAt": nullable_string_field(&item, "completedAt"),
                    "detailsURL": nullable_string_field(&item, "detailsUrl")
                        .or_else(|| nullable_string_field(&item, "detailsURL")),
                })
            })
            .collect(),
    )
}

fn reviews_value(items: Option<Vec<Value>>) -> Value {
    Value::Array(
        items
            .unwrap_or_default()
            .into_iter()
            .map(|item| {
                json!({
                    "author": review_author(&item),
                    "state": string_field(&item, "state").if_empty_then(|| "COMMENTED".to_string()),
                    "submittedAt": nullable_string_field(&item, "submittedAt"),
                })
            })
            .collect(),
    )
}

fn review_author(item: &Value) -> String {
    item.get("author")
        .and_then(|author| {
            author
                .get("login")
                .and_then(Value::as_str)
                .or_else(|| author.as_str())
        })
        .filter(|author| !author.is_empty())
        .unwrap_or("reviewer")
        .to_string()
}

fn prepare_worktree(args: &Value, default_project_root: &Path) -> Value {
    let project_root = project_root_arg(args, default_project_root);
    let pr_number = int_field(args, "pr_number");
    let head_ref = string_field(args, "head_ref").if_empty_then(|| "HEAD".to_string());
    let head_sha = string_field(args, "head_sha");
    let override_path = string_field(args, "worktree_path");
    let path = match prepare_worktree_path(&project_root, pr_number, &override_path) {
        Ok(path) => path,
        Err(error) => {
            return json!({
                "error": format!("policy_denied: {error}"),
                "path": override_path,
                "reused": false,
            });
        }
    };
    if let Err(error) = validate_head_ref(&head_ref) {
        return json!({
            "error": format!("policy_denied: {error}"),
            "path": path.to_string_lossy(),
            "reused": false,
        });
    }

    if let Err(error) = require_trust(&project_root) {
        return json!({
            "error": format!("policy_denied: {error}"),
            "path": path.to_string_lossy(),
            "reused": false,
        });
    }

    if path.exists() {
        let _ = run_git_change(
            &["fetch".to_string(), "origin".to_string(), head_ref.clone()],
            &path,
            &project_root,
        );
        return match write_policy_receipt(&path, &project_root, &head_ref) {
            Ok(()) => json!({ "path": path.to_string_lossy(), "reused": true }),
            Err(error) => json!({
                "error": format!("policy_failed: {error}"),
                "path": path.to_string_lossy(),
                "reused": true,
            }),
        };
    }

    // A managed worktree is a whole nested checkout under `.burin/worktrees/`.
    // Marking the owning `.burin/` is what keeps it out of the parent repo's
    // `git status` and out of ignore-aware file scans, where a nested checkout
    // otherwise dominates the match set.
    let prepared = fs::canonicalize(&project_root)
        .and_then(|root| {
            burin_tui_util::burin_dir::ensure_project_burin_subdir(&root, "worktrees/pr-monitor")
        })
        .and_then(|_| match path.parent() {
            Some(parent) => fs::create_dir_all(parent),
            None => Ok(()),
        });
    if let Err(error) = prepared {
        return json!({
            "error": format!("git_failed: {error}"),
            "path": path.to_string_lossy(),
            "reused": false,
        });
    }

    let branch = format!("burin/pr-{pr_number}-monitor");
    let reference = if head_sha.is_empty() {
        format!("origin/{head_ref}")
    } else {
        head_sha
    };
    let result = run_git_change(
        &[
            "worktree".to_string(),
            "add".to_string(),
            "-B".to_string(),
            branch,
            path.to_string_lossy().into_owned(),
            reference,
        ],
        &project_root,
        &project_root,
    );
    if result.exit_code != 0 {
        return json!({
            "error": format!("git_failed: {}", result.output),
            "path": path.to_string_lossy(),
            "reused": false,
        });
    }

    match write_policy_receipt(&path, &project_root, &head_ref) {
        Ok(()) => json!({ "path": path.to_string_lossy(), "reused": false }),
        Err(error) => json!({
            "error": format!("policy_failed: {error}"),
            "path": path.to_string_lossy(),
            "reused": false,
        }),
    }
}

fn run_commands(args: &Value, default_project_root: &Path) -> Value {
    let worktree = string_field(args, "worktree_path");
    let current_directory = match prepared_worktree(&worktree, default_project_root) {
        Ok(worktree) => worktree,
        Err(error) => {
            return Value::Array(vec![command_result(
                "prmonitor.policy",
                126,
                format!("policy_denied: {error}"),
            )]);
        }
    };
    let commands = args
        .get("commands")
        .and_then(Value::as_array)
        .map(|commands| {
            commands
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();

    let mut results = Vec::new();
    for command in commands {
        let result = run_shell(&command, &current_directory);
        let exit_code = result.exit_code;
        results.push(command_result(&command, exit_code, result.output));
        if exit_code != 0 {
            break;
        }
    }
    Value::Array(results)
}

fn commit_and_push(args: &Value, default_project_root: &Path) -> Value {
    let worktree = string_field(args, "worktree_path");
    let current_directory = match prepared_worktree(&worktree, default_project_root) {
        Ok(worktree) => worktree,
        Err(error) => {
            return command_result("prmonitor.policy", 126, format!("policy_denied: {error}"));
        }
    };
    let head_ref = string_field(args, "head_ref").if_empty_then(|| "HEAD".to_string());
    let message = string_field(args, "message").if_empty_then(|| "Repair".to_string());
    if let Err(error) = validate_head_ref(&head_ref) {
        return command_result("prmonitor.policy", 126, format!("policy_denied: {error}"));
    }
    let receipt = match read_policy_receipt(&current_directory) {
        Ok(receipt) => receipt,
        Err(error) => {
            return command_result("prmonitor.policy", 126, format!("policy_denied: {error}"));
        }
    };
    if receipt.head_ref != head_ref {
        return command_result(
            "prmonitor.policy",
            126,
            format!(
                "policy_denied: push target {head_ref:?} does not match prepared PR head {:?}",
                receipt.head_ref
            ),
        );
    }

    let status = run_git_change(
        &["status".to_string(), "--porcelain".to_string()],
        &current_directory,
        default_project_root,
    );
    if status.exit_code != 0 {
        return command_result("git status --porcelain", status.exit_code, status.output);
    }
    if status.output.trim().is_empty() {
        return command_result("git commit/push", 0, "No changes to push.");
    }

    let add = run_git_change(
        &["add".to_string(), "-A".to_string()],
        &current_directory,
        default_project_root,
    );
    if add.exit_code != 0 {
        return command_result("git add -A", add.exit_code, add.output);
    }

    let commit = run_git_change(
        &["commit".to_string(), "-m".to_string(), message],
        &current_directory,
        default_project_root,
    );
    if commit.exit_code != 0 {
        return command_result("git commit -m ...", commit.exit_code, commit.output);
    }

    let refspec = format!("HEAD:{head_ref}");
    let push = run_git_change(
        &["push".to_string(), "origin".to_string(), refspec.clone()],
        &current_directory,
        default_project_root,
    );
    command_result(
        &format!("git push origin {refspec}"),
        push.exit_code,
        push.output,
    )
}

#[derive(Debug, Deserialize, Serialize)]
struct WorktreePolicyReceipt {
    schema_version: u8,
    head_ref: String,
    project_root: String,
}

fn prepare_worktree_path(
    project_root: &Path,
    pr_number: i64,
    override_path: &str,
) -> Result<PathBuf, String> {
    let path = if override_path.is_empty() {
        managed_worktree_root(project_root).join(format!("pr-{pr_number}"))
    } else {
        PathBuf::from(override_path)
    };
    let normalized = absolute_lexical_path(&path, project_root);
    if is_managed_worktree_path(&normalized, project_root) {
        Ok(normalized)
    } else {
        Err(format!(
            "worktree_path must stay under {}",
            managed_worktree_root(project_root).display()
        ))
    }
}

fn prepared_worktree(worktree_path: &str, project_root: &Path) -> Result<PathBuf, String> {
    if worktree_path.trim().is_empty() {
        return Err("worktree_path is required; run prepare_worktree first".to_string());
    }
    let path = absolute_lexical_path(Path::new(worktree_path), project_root);
    if !path.exists() {
        return Err(format!("worktree_path does not exist: {}", path.display()));
    }
    if !is_managed_worktree_path(&path, project_root) {
        return Err(format!(
            "worktree_path must stay under {}",
            managed_worktree_root(project_root).display()
        ));
    }
    let receipt = read_policy_receipt(&path)?;
    if comparable_existing_path(Path::new(&receipt.project_root))
        != comparable_existing_path(project_root)
    {
        return Err("prepared worktree policy belongs to a different project root".to_string());
    }
    require_trust(project_root)?;
    Ok(path)
}

fn managed_worktree_root(project_root: &Path) -> PathBuf {
    project_root
        .join(".burin")
        .join("worktrees")
        .join("pr-monitor")
}

fn is_managed_worktree_path(path: &Path, project_root: &Path) -> bool {
    let root = managed_worktree_root(project_root);
    let comparable_path = comparable_existing_path(path);
    let comparable_root = comparable_existing_path(&root);
    // The managed folder itself must not lead out of the project.
    comparable_root.starts_with(comparable_existing_path(project_root))
        && comparable_path != comparable_root
        && comparable_path.starts_with(comparable_root)
}

fn comparable_existing_path(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| absolute_lexical_path(path, Path::new(".")))
}

fn absolute_lexical_path(path: &Path, base: &Path) -> PathBuf {
    let joined = if path.is_absolute() {
        path.to_path_buf()
    } else {
        base.join(path)
    };
    normalize_path(&joined)
}

fn normalize_path(path: &Path) -> PathBuf {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                normalized.pop();
            }
            Component::Prefix(prefix) => normalized.push(prefix.as_os_str()),
            Component::RootDir => normalized.push(component.as_os_str()),
            Component::Normal(part) => normalized.push(part),
        }
    }
    normalized
}

fn validate_head_ref(head_ref: &str) -> Result<(), String> {
    let trimmed = head_ref.trim();
    if trimmed.is_empty() || trimmed == "HEAD" {
        return Err("head_ref must name a PR branch, not HEAD".to_string());
    }
    if trimmed != head_ref
        || trimmed.starts_with('-')
        || trimmed.starts_with('/')
        || trimmed.ends_with('/')
        || trimmed == "@"
    {
        return Err("head_ref has an invalid boundary character".to_string());
    }
    if trimmed.contains("//")
        || trimmed.contains("..")
        || trimmed.contains("@{")
        || trimmed.ends_with('.')
        || trimmed.chars().any(char::is_whitespace)
        || trimmed.chars().any(char::is_control)
        || trimmed
            .chars()
            .any(|c| matches!(c, ':' | '~' | '^' | '?' | '*' | '[' | '\\'))
    {
        return Err("head_ref is not a safe branch name".to_string());
    }
    if trimmed.split('/').any(|component| {
        component.is_empty() || component.starts_with('.') || component.ends_with(".lock")
    }) {
        return Err("head_ref is not a safe branch name".to_string());
    }
    Ok(())
}

fn write_policy_receipt(
    worktree_path: &Path,
    project_root: &Path,
    head_ref: &str,
) -> std::io::Result<()> {
    let receipt = WorktreePolicyReceipt {
        schema_version: 1,
        head_ref: head_ref.to_string(),
        project_root: absolute_lexical_path(project_root, Path::new("."))
            .to_string_lossy()
            .into_owned(),
    };
    let data = serde_json::to_vec_pretty(&receipt).map_err(std::io::Error::other)?;
    // The managed worktree is itself a checkout, so its `.burin/` is
    // project-local to that worktree and gets its own marker. What is checked
    // out is not Burin's, and may have a link of that name.
    write_burin_file(worktree_path, "", "pr-monitor-policy.json", &data).map(|_| ())
}

/// Write one of Burin's own records below `root`, through no link.
fn write_burin_file(
    root: &Path,
    folder: &str,
    filename: &str,
    data: &[u8],
) -> std::io::Result<PathBuf> {
    let root = fs::canonicalize(root)?;
    let directory = burin_tui_util::burin_dir::ensure_project_burin_subdir(&root, folder)?;
    let path = directory.join(filename);
    burin_tui_durable_file::Replace::new(&path)
        .prepare_nofollow()?
        .bytes(data)?;
    Ok(path)
}

fn read_policy_receipt(worktree_path: &Path) -> Result<WorktreePolicyReceipt, String> {
    let path = policy_receipt_dir(worktree_path).join("pr-monitor-policy.json");
    let data = fs::read_to_string(&path).map_err(|error| {
        format!(
            "prepared worktree policy missing at {}: {error}",
            path.display()
        )
    })?;
    let receipt: WorktreePolicyReceipt = serde_json::from_str(&data)
        .map_err(|error| format!("prepared worktree policy is invalid: {error}"))?;
    if receipt.schema_version != 1 {
        return Err(format!(
            "unsupported prepared worktree policy schema {}",
            receipt.schema_version
        ));
    }
    Ok(receipt)
}

fn policy_receipt_dir(worktree_path: &Path) -> PathBuf {
    worktree_path.join(".burin")
}

fn persist_json_value(
    args: &Value,
    default_project_root: &Path,
    value_key: &str,
    filename: &str,
) -> Value {
    let project_root = project_root_arg(args, default_project_root);
    let pr_number = int_field(args, "pr_number");
    let Some(value) = args.get(value_key) else {
        return json!("");
    };
    let result = serde_json::to_vec_pretty(value)
        .map_err(std::io::Error::other)
        .and_then(|data| {
            let folder = format!("workflows/pr-monitor/pr-{pr_number}");
            write_burin_file(&project_root, &folder, filename, &data)
        });
    match result {
        Ok(path) => json!(path.to_string_lossy()),
        Err(_) => json!(""),
    }
}

fn log_query(args: &Value) -> Value {
    let followup = args.get("followup").unwrap_or(&Value::Null);
    let connector_id = string_field(followup, "connectorId");
    let query = string_field(followup, "query");
    let queried_at = now_iso();
    let raw = std::env::var("BURIN_PR_MONITOR_LOG_MOCK")
        .unwrap_or_default()
        .trim()
        .to_string();

    if raw.is_empty() {
        return json!({
            "connector_id": connector_id,
            "status": "connector_unavailable",
            "summary": format!("Log connector `{connector_id}` is not usable yet."),
            "matching_lines": 0,
            "recovery_hint": "Configure BURIN_PR_MONITOR_LOG_MOCK or wire a real PRMonitorLogQueryProvider.",
            "queried_at": queried_at,
        });
    }
    if raw == "healthy" {
        return healthy_log_query(&connector_id, &query, &queried_at);
    }
    if let Some(detail) = raw.strip_prefix("anomalies:") {
        let mut parts = detail.splitn(2, ':');
        let match_count = parts
            .next()
            .and_then(|value| value.parse::<i64>().ok())
            .unwrap_or(1);
        let body = parts.next().unwrap_or("Mock anomaly preview.");
        return json!({
            "connector_id": connector_id,
            "status": "anomalies_detected",
            "summary": format!("{match_count} anomalous log lines for query `{query}`."),
            "matching_lines": match_count,
            "detail": body,
            "queried_at": queried_at,
        });
    }
    if let Some(recovery) = raw.strip_prefix("unavailable:") {
        return json!({
            "connector_id": connector_id,
            "status": "connector_unavailable",
            "summary": format!("Log connector `{connector_id}` is not usable yet."),
            "matching_lines": 0,
            "recovery_hint": recovery,
            "queried_at": queried_at,
        });
    }
    healthy_log_query(&connector_id, &query, &queried_at)
}

fn healthy_log_query(connector_id: &str, query: &str, queried_at: &str) -> Value {
    json!({
        "connector_id": connector_id,
        "status": "healthy",
        "summary": format!("No new error log lines for query `{query}`."),
        "matching_lines": 0,
        "queried_at": queried_at,
    })
}

fn append_supervision() -> Value {
    json!({
        "appended": false,
        "error": "supervision_projection_unavailable_in_rust_tui_host",
    })
}

fn resolve_repository(args: &Value, default_project_root: &Path) -> Value {
    let project_root = project_root_arg(args, default_project_root);
    let result = run_git(
        &[
            "remote".to_string(),
            "get-url".to_string(),
            "origin".to_string(),
        ],
        &project_root,
    );
    if result.exit_code != 0 {
        return json!("");
    }
    json!(github_repo_from_remote(result.output.trim()).unwrap_or_default())
}

fn schedule_iso(args: &Value) -> Value {
    let delay = int_field(args, "delay_seconds");
    let target = OffsetDateTime::now_utc() + Duration::seconds(delay);
    json!(format_iso(target))
}

fn now_iso() -> String {
    format_iso(OffsetDateTime::now_utc())
}

fn format_iso(date: OffsetDateTime) -> String {
    date.format(&Rfc3339)
        .unwrap_or_else(|_| "1970-01-01T00:00:00Z".to_string())
}

/// `gh` runs Git in the folder itself, so it starts under the same limits.
fn run_gh(arguments: &[String], directory: &Path) -> ProcessResult {
    let mut command = burin_tui_util::repo_command::repo_command("gh");
    limit_project_git(&mut command, directory);
    command.args(arguments);
    force_english_message_locale(&mut command);
    run_command(command)
}

fn run_git(arguments: &[String], directory: &Path) -> ProcessResult {
    let mut command = project_git(directory);
    command.args(arguments);
    force_english_message_locale(&mut command);
    run_command(command)
}

/// Git in `directory`, the project or a worktree prepared from it, for a call
/// that changes or contacts a repository.
fn run_git_change(arguments: &[String], directory: &Path, project_root: &Path) -> ProcessResult {
    match project_git_change_within(directory, project_root) {
        Ok(mut command) => {
            command.args(arguments);
            force_english_message_locale(&mut command);
            run_command(command)
        }
        Err(output) => ProcessResult {
            exit_code: 126,
            output,
        },
    }
}

fn run_shell(command: &str, current_directory: &Path) -> ProcessResult {
    let mut process = shell_command(command);
    process.current_dir(current_directory);
    run_command(process)
}

fn run_command(mut command: Command) -> ProcessResult {
    match command.output() {
        Ok(output) => ProcessResult {
            exit_code: output.status.code().unwrap_or(-1),
            output: combined_output(&output.stdout, &output.stderr),
        },
        Err(error) => ProcessResult {
            exit_code: 127,
            output: error.to_string(),
        },
    }
}

#[cfg(windows)]
fn shell_command(command: &str) -> Command {
    let mut process = burin_tui_util::repo_command::repo_command("cmd.exe");
    process.args(["/C", command]);
    force_english_message_locale(&mut process);
    process
}

#[cfg(not(windows))]
fn shell_command(command: &str) -> Command {
    let mut process = burin_tui_util::repo_command::repo_login_shell(command);
    force_english_message_locale(&mut process);
    process
}

/// Non-Anglosphere determinism: git/gh output is string-parsed, so a user with
/// a localized shell locale (e.g. git-l10n German messages) would break the
/// parsers. Force a neutral English message locale WITHOUT forcing ASCII CTYPE:
/// drop LC_ALL, pin LC_MESSAGES=C (gettext toolchains) and DOTNET_CLI_UI_LANGUAGE=en
/// (.NET ignores LC_*). We leave LANG/CTYPE to inherit UTF-8.
fn force_english_message_locale(command: &mut Command) {
    command
        .env_remove("LC_ALL")
        .env("LC_MESSAGES", "C")
        .env("DOTNET_CLI_UI_LANGUAGE", "en");
}

fn combined_output(stdout: &[u8], stderr: &[u8]) -> String {
    let stdout = String::from_utf8_lossy(stdout);
    let stderr = String::from_utf8_lossy(stderr);
    match (stdout.is_empty(), stderr.is_empty()) {
        (true, true) => String::new(),
        (false, true) => stdout.into_owned(),
        (true, false) => stderr.into_owned(),
        (false, false) => format!("{stdout}\n{stderr}"),
    }
}

fn command_result(command: &str, exit_code: i32, output: impl Into<String>) -> Value {
    json!({
        "command": command,
        "exit_code": exit_code,
        "output": output.into(),
    })
}

fn project_root_arg(args: &Value, default_project_root: &Path) -> PathBuf {
    let raw = string_field(args, "project_root");
    if raw.is_empty() {
        default_project_root.to_path_buf()
    } else {
        PathBuf::from(raw)
    }
}

fn string_field(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

fn nullable_string_field(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

fn int_field(value: &Value, key: &str) -> i64 {
    value
        .get(key)
        .and_then(|value| value.as_i64().or_else(|| value.as_u64().map(|v| v as i64)))
        .unwrap_or(0)
}

fn github_repo_from_remote(remote: &str) -> Option<String> {
    let trimmed = remote.trim().trim_end_matches(".git");
    if let Some(path) = trimmed.strip_prefix("git@github.com:") {
        return two_segment_repo(path);
    }
    let marker = "github.com";
    let index = trimmed.find(marker)?;
    let after_host = &trimmed[index + marker.len()..];
    let path = after_host.trim_start_matches(&[':', '/'][..]);
    two_segment_repo(path)
}

fn two_segment_repo(path: &str) -> Option<String> {
    let mut parts = path.split('/').filter(|part| !part.is_empty());
    let owner = parts.next()?;
    let repo = parts.next()?;
    Some(format!("{owner}/{repo}"))
}

trait EmptyStringExt {
    fn if_empty_then(self, fallback: impl FnOnce() -> String) -> String;
}

impl EmptyStringExt for String {
    fn if_empty_then(self, fallback: impl FnOnce() -> String) -> String {
        if self.is_empty() {
            fallback()
        } else {
            self
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unsupported_operation_fails_loudly() {
        match dispatch("future_op", &json!({}), Path::new(".")) {
            HostResponse::Err { code, message } => {
                assert_eq!(code, JSONRPC_METHOD_NOT_FOUND);
                assert!(message.contains("prmonitor.future_op"), "{message}");
            }
            other => panic!("unsupported prmonitor operation must fail, got {other:?}"),
        }
    }

    #[test]
    fn parses_github_remote_shapes() {
        assert_eq!(
            github_repo_from_remote("git@github.com:example-org/example-repo.git").as_deref(),
            Some("example-org/example-repo")
        );
        assert_eq!(
            github_repo_from_remote("https://github.com/example-org/example-repo.git").as_deref(),
            Some("example-org/example-repo")
        );
        assert_eq!(
            github_repo_from_remote("ssh://git@github.com/example-org/example-repo.git").as_deref(),
            Some("example-org/example-repo")
        );
    }

    #[test]
    fn rejects_command_execution_outside_prepared_worktree() {
        let project = tempfile::tempdir().expect("tempdir");
        let result = run_commands(
            &json!({ "worktree_path": project.path().to_string_lossy(), "commands": ["true"] }),
            project.path(),
        );

        let entries = result.as_array().expect("command result array");
        assert_eq!(entries[0]["command"], json!("prmonitor.policy"));
        assert_eq!(entries[0]["exit_code"], json!(126));
        assert!(entries[0]["output"]
            .as_str()
            .is_some_and(|output| output.contains("worktree_path must stay under")));
    }

    #[test]
    fn rejects_managed_worktree_without_prepare_receipt() {
        let project = tempfile::tempdir().expect("tempdir");
        let worktree = managed_worktree_root(project.path()).join("pr-7");
        fs::create_dir_all(&worktree).expect("managed worktree");

        let result = run_commands(
            &json!({ "worktree_path": worktree.to_string_lossy(), "commands": ["true"] }),
            project.path(),
        );

        let entries = result.as_array().expect("command result array");
        assert_eq!(entries[0]["command"], json!("prmonitor.policy"));
        assert_eq!(entries[0]["exit_code"], json!(126));
        assert!(entries[0]["output"]
            .as_str()
            .is_some_and(|output| output.contains("prepared worktree policy missing")));
    }

    #[test]
    fn rejects_receipt_for_different_project_root() {
        let project = tempfile::tempdir().expect("tempdir");
        let other_project = tempfile::tempdir().expect("other tempdir");
        let worktree = managed_worktree_root(project.path()).join("pr-7");
        fs::create_dir_all(policy_receipt_dir(&worktree)).expect("policy receipt directory");
        let receipt = json!({
            "schema_version": 1,
            "head_ref": "feature/pr-7",
            "project_root": other_project.path().to_string_lossy(),
        });
        fs::write(
            policy_receipt_dir(&worktree).join("pr-monitor-policy.json"),
            serde_json::to_vec(&receipt).expect("receipt json"),
        )
        .expect("policy receipt");

        let result = run_commands(
            &json!({ "worktree_path": worktree.to_string_lossy(), "commands": ["true"] }),
            project.path(),
        );

        let entries = result.as_array().expect("command result array");
        assert_eq!(entries[0]["command"], json!("prmonitor.policy"));
        assert_eq!(entries[0]["exit_code"], json!(126));
        assert!(entries[0]["output"]
            .as_str()
            .is_some_and(|output| output.contains("different project root")));
    }

    #[test]
    fn rejects_push_target_that_differs_from_prepared_head() {
        let project = tempfile::tempdir().expect("tempdir");
        let worktree = managed_worktree_root(project.path()).join("pr-7");
        fs::create_dir_all(&worktree).expect("managed worktree");
        write_policy_receipt(&worktree, project.path(), "feature/pr-7").expect("policy receipt");
        let denied = run_commands(
            &json!({ "worktree_path": worktree.to_string_lossy(), "commands": ["true"] }),
            project.path(),
        );
        assert_eq!(denied[0]["exit_code"], json!(126), "not trusted: {denied}");
        burin_tui_util::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
        let encoded =
            fs::read_to_string(policy_receipt_dir(&worktree).join("pr-monitor-policy.json"))
                .expect("policy receipt json");
        assert!(encoded.contains("\"head_ref\""));
        assert!(!encoded.contains("\"headRef\""));

        let result = commit_and_push(
            &json!({
                "worktree_path": worktree.to_string_lossy(),
                "head_ref": "main",
                "message": "repair",
            }),
            project.path(),
        );

        assert_eq!(result["command"], json!("prmonitor.policy"));
        assert_eq!(result["exit_code"], json!(126));
        assert!(result["output"]
            .as_str()
            .is_some_and(|output| output.contains("does not match prepared PR head")));
    }

    #[test]
    fn accepts_safe_slash_branch_names_only() {
        assert!(validate_head_ref("feature/pr-monitor").is_ok());
        assert!(validate_head_ref("修正/pr-monitor").is_ok());
        for head_ref in [
            "",
            "HEAD",
            "@",
            "main:other",
            "../main",
            "feature/.hidden",
            "feature/topic.lock",
            "bad branch",
            "bad@{1}",
            "bad\u{0007}branch",
        ] {
            assert!(
                validate_head_ref(head_ref).is_err(),
                "{head_ref:?} must be rejected"
            );
        }
    }
}
