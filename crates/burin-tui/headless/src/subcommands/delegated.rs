//! Harn-delegated subcommand handlers (#1379 / #1331).
//!
//! These are the thin `harn`-exec shims: each forwards to the shared
//! [`super::harn_driver`] (pipeline or native), exactly mirroring the TS
//! `tui/src/headless/<name>.ts` delegators, but returning a plain
//! `serde_json::Value` instead of emitting an NDJSON envelope.
//!
//! Pipeline-backed (`harn run <pipeline.harn> -- args`, unwrap envelope):
//! `context`, `import`, `learn`, `librarian`, `plan-review`,
//! `pr-monitor`, `repo-hud`, `path-metadata`, `subagents`. `eval`, `setup`, and
//! `teardown` are refused before dispatch; see `surface_disposition`.
//!
//! Native-backed (`harn <args>` directly): `repl`, `persona`, `merge-captain`,
//! `agents`.

use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result};
use burin_tui_util::plan_review;
use serde_json::{json, Map, Value};

use super::harn_driver as driver;
use super::selfcontained::usage_err;
use crate::cli::{ActionArgs, OutputArgs, PassthroughArgs, PathMetadataArgs, PlanReviewArgs};
use crate::cli_harn::{AgentsArgs, MergeCaptainArgs, PersonaArgs};
use crate::command_error::CommandError;
use crate::engine_driver;
use crate::model_resolve;

// ---- pipeline-backed delegators -------------------------------------------

/// `context` — `knowledge/context.harn` (text by default, like the TS surface).
pub fn run_context(project_root: &str, args: &OutputArgs) -> Result<Value> {
    driver::run_pipeline(
        project_root,
        "context",
        &args.to_argv(),
        false,
        &driver::context_pipeline_input(project_root),
    )
}

/// `import` — `knowledge/import.harn`, `forceJSON` (TS `import.ts`).
pub fn run_import(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    driver::run_pipeline(project_root, "import", &args.args, true, &Map::new())
}

/// `learn` — `knowledge/learn.harn` (action-token; default action `status`).
pub fn run_learn(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    let value = if args.args.first().map(String::as_str) == Some("accept") {
        driver::run_pipeline_with_project_write(
            project_root,
            "learn",
            &args.args,
            false,
            &Map::new(),
        )?
    } else {
        driver::run_pipeline(project_root, "learn", &args.args, false, &Map::new())?
    };
    // A script reads the exit status first, so `ok: false` cannot exit 0.
    if value.get("ok") == Some(&Value::Bool(false)) {
        return Err(CommandError::new(1, value).into());
    }
    Ok(value)
}

/// `memory` — `knowledge/memory.harn` (action-token; default `list`). The
/// driver owns its grants: the user-scope store always, the project store only
/// for add, forget, accept, and reject.
pub fn run_memory(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    driver::run_memory_pipeline(project_root, &args.args)
}

/// `librarian` — `knowledge/librarian.harn` (action-token; default `stats`).
pub fn run_librarian(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    driver::run_pipeline(project_root, "librarian", &args.args, false, &Map::new())
}

/// `pr-monitor` — `pr/monitor.harn`, `forceJSON`, args collapsed to one joined
/// positional (TS `pr-monitor.ts`).
pub fn run_pr_monitor(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    let forwarded = driver::pr_monitor_pipeline_args(&args.args);
    let input = driver::pipeline_input_for_subcommand(
        "pr-monitor",
        &forwarded,
        project_root,
        true,
        &Map::new(),
    );
    let pipeline = driver::pipeline_path(project_root, "pr-monitor")?;
    engine_driver::run_pipeline_once(
        project_root,
        pipeline.to_string_lossy().into_owned(),
        "pr-monitor",
        input,
        None,
        Duration::from_secs(300),
        Duration::from_secs(900),
    )
}

/// `repo-hud` — `infra/repo-hud-preview.harn` (action-token subcommand).
pub fn run_repo_hud(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    driver::run_pipeline(project_root, "repo-hud", &args.args, false, &Map::new())
}

/// `plan-review` — `oneshot/review-markdown-plan.harn` with markdown prompt/schema input.
pub fn run_plan_review(project_root: &str, args: &PlanReviewArgs) -> Result<Value> {
    let markdown = plan_review_markdown(project_root, args)?;
    if markdown.trim().is_empty() {
        return Err(usage_err(
            "plan-review requires non-empty markdown from --file or stdin.",
        ));
    }
    let title = args
        .title
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or("Markdown plan");
    let resolved = model_resolve::resolve_model_route(project_root, args.model.as_deref())?;
    let mut input = plan_review::review_pipeline_input(
        title,
        &markdown,
        &resolved.model_id,
        &resolved.provider,
    );
    insert_optional(&mut input, "reviewer_model", args.reviewer_model.as_deref());
    insert_optional(
        &mut input,
        "reviewer_provider",
        args.reviewer_provider.as_deref(),
    );
    driver::run_pipeline(project_root, "plan-review", &[], true, &input)
}

// ---- native-backed delegators ---------------------------------------------

/// `repl` — `harn repl <args>` directly (TS `repl.ts`).
pub fn run_repl(project_root: &str) -> Result<Value> {
    driver::run_native(project_root, &driver::repl_native_args(&[]), false)
}

/// `persona` — `harn persona <args|list>`, `forceJSON` (TS `persona.ts`).
pub fn run_persona(project_root: &str, args: &PersonaArgs) -> Result<Value> {
    driver::run_native(project_root, &driver::persona_native_args(&args.argv), true)
}

/// `merge-captain` — `harn merge-captain ...` with `sweep` -> `run --once`
/// (TS `merge-captain.ts`).
pub fn run_merge_captain(project_root: &str, args: &MergeCaptainArgs) -> Result<Value> {
    driver::run_native(
        project_root,
        &driver::merge_captain_native_args(&args.argv),
        false,
    )
}

/// `agents` — routes through `harn persona <action> ...`, `forceJSON`
/// (TS `agents.ts`).
pub fn run_agents(project_root: &str, args: &AgentsArgs) -> Result<Value> {
    driver::run_native(project_root, &driver::agents_native_args(&args.argv), true)
}

fn plan_review_markdown(project_root: &str, args: &PlanReviewArgs) -> Result<String> {
    if let Some(file) = args
        .file
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        let path = resolve_project_path(project_root, file);
        return fs::read_to_string(&path)
            .with_context(|| format!("read plan markdown file {}", path.display()));
    }
    let mut markdown = String::new();
    std::io::stdin()
        .read_to_string(&mut markdown)
        .context("read plan markdown from stdin")?;
    Ok(markdown)
}

fn resolve_project_path(project_root: &str, raw: &str) -> PathBuf {
    let path = Path::new(raw);
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        Path::new(project_root).join(path)
    }
}

fn insert_optional(input: &mut Map<String, Value>, key: &str, value: Option<&str>) {
    if let Some(value) = value.map(str::trim).filter(|value| !value.is_empty()) {
        input.insert(key.to_string(), Value::String(value.to_string()));
    }
}

// ---- path-metadata (pipeline + structured input) --------------------------

/// `path-metadata` — `get | set | entries`, each routed to its dedicated
/// pipeline (`path-metadata/{get,set,entries}.harn`) with the parsed
/// path/namespace/data/opts forwarded as `BURIN_PIPELINE_INPUT_JSON` overlay,
/// matching `tui/src/headless/path-metadata.ts`.
pub fn run_path_metadata(project_root: &str, args: &PathMetadataArgs) -> Result<Value> {
    match args.action.as_str() {
        "get" => path_metadata_get(project_root, args),
        "set" => path_metadata_set(project_root, args),
        "entries" => path_metadata_entries(project_root, args),
        other => Err(usage_err(&format!(
            "path-metadata: unsupported action '{other}'. Supported: get, set, entries."
        ))),
    }
}

fn path_metadata_opts(args: &PathMetadataArgs) -> Option<Value> {
    args.kind.as_ref().map(|kind| json!({ "kind": kind }))
}

fn path_metadata_get(project_root: &str, args: &PathMetadataArgs) -> Result<Value> {
    let path = args
        .path
        .as_deref()
        .filter(|p| !p.is_empty())
        .ok_or_else(|| usage_err("path-metadata get: missing <path> positional argument."))?;
    let mut extra = Map::new();
    extra.insert("path".to_string(), json!(path));
    if let Some(ns) = &args.namespace {
        extra.insert("namespace".to_string(), json!(ns));
    }
    if let Some(opts) = path_metadata_opts(args) {
        extra.insert("opts".to_string(), opts);
    }
    driver::run_pipeline(
        project_root,
        "path-metadata-get",
        &["get".to_string()],
        true,
        &extra,
    )
}

fn path_metadata_set(project_root: &str, args: &PathMetadataArgs) -> Result<Value> {
    let path = args
        .path
        .as_deref()
        .filter(|p| !p.is_empty())
        .ok_or_else(|| usage_err("path-metadata set: missing <path> positional argument."))?;
    let namespace = args
        .namespace
        .as_deref()
        .filter(|n| !n.is_empty())
        .ok_or_else(|| usage_err("path-metadata set: --namespace is required."))?;
    let data_raw = args
        .data
        .as_deref()
        .ok_or_else(|| usage_err("path-metadata set: --data is required."))?;
    let data = driver::parse_path_metadata_data(data_raw)?;
    let mut extra = Map::new();
    extra.insert("path".to_string(), json!(path));
    extra.insert("namespace".to_string(), json!(namespace));
    extra.insert("data".to_string(), data);
    if let Some(opts) = path_metadata_opts(args) {
        extra.insert("opts".to_string(), opts);
    }
    driver::run_pipeline(
        project_root,
        "path-metadata-set",
        &["set".to_string()],
        true,
        &extra,
    )
}

fn path_metadata_entries(project_root: &str, args: &PathMetadataArgs) -> Result<Value> {
    let mut extra = Map::new();
    if let Some(ns) = &args.namespace {
        extra.insert("namespace".to_string(), json!(ns));
    }
    if let Some(opts) = path_metadata_opts(args) {
        extra.insert("opts".to_string(), opts);
    }
    driver::run_pipeline(
        project_root,
        "path-metadata-entries",
        &["entries".to_string()],
        true,
        &extra,
    )
}

// ---- subagents (pipeline + structured input) ------------------------------

/// `subagents` — `list | pause | resume | cancel | stop | inspect`, each routed to its
/// dedicated pipeline (`subagents/<action>.harn`) with the handle/reason/etc.
/// forwarded as the pipeline-input overlay, matching
/// `tui/src/headless/subagents.ts`.
pub fn run_subagents(project_root: &str, args: &ActionArgs) -> Result<Value> {
    let action = args.action.as_deref().unwrap_or("list").to_lowercase();
    match action.as_str() {
        "list" => subagents_list(project_root, args),
        "pause" => subagents_handle_action(project_root, args, "subagents-pause", "pause", true),
        "resume" => subagents_resume(project_root, args),
        "cancel" => {
            subagents_handle_action(project_root, args, "subagents-cancel", "cancel", true)
        }
        "stop" | "graceful-stop" => subagents_stop(project_root, args),
        "inspect" => {
            subagents_handle_action(project_root, args, "subagents-inspect", "inspect", false)
        }
        other => Err(usage_err(&format!(
            "subagents: unsupported action '{other}'. Supported: list, pause, resume, cancel, stop, inspect."
        ))),
    }
}

/// Read a `--flag value` pair from the trailing args.
fn flag_value<'a>(rest: &'a [String], flag: &str) -> Option<&'a str> {
    let idx = rest.iter().position(|a| a == flag)?;
    rest.get(idx + 1)
        .map(String::as_str)
        .filter(|value| !value.starts_with("--"))
}

/// First non-flag positional in the trailing args (the `<handle>` argument).
fn first_positional(rest: &[String]) -> Option<&str> {
    let mut iter = rest.iter().peekable();
    while let Some(arg) = iter.next() {
        if arg.starts_with("--") {
            if flag_consumes_value(arg)
                && iter.peek().map(|n| !n.starts_with("--")).unwrap_or(false)
            {
                iter.next();
            }
            continue;
        }
        return Some(arg);
    }
    None
}

fn flag_consumes_value(flag: &str) -> bool {
    matches!(flag, "--input" | "--reason" | "--status")
}

fn subagents_list(project_root: &str, args: &ActionArgs) -> Result<Value> {
    // `list.harn` matches only "all", "suspended", and a running-set; "active"
    // is not one of them, so the previous default filtered every worker out and
    // a bare `subagents list` could only ever return an empty list.
    let status = flag_value(&args.rest, "--status").unwrap_or("running");
    let mut extra = Map::new();
    extra.insert("status".to_string(), json!(status));
    if let Some(session) = flag_value(&args.rest, "--session") {
        extra.insert("session_id".to_string(), json!(session));
    }
    driver::run_pipeline(
        project_root,
        "subagents-list",
        &["list".to_string()],
        true,
        &extra,
    )
}

fn subagents_handle_action(
    project_root: &str,
    args: &ActionArgs,
    pipeline_key: &str,
    action: &str,
    needs_reason: bool,
) -> Result<Value> {
    let handle = first_positional(&args.rest).ok_or_else(|| {
        usage_err(&format!(
            "subagents {action}: missing <handle> positional argument."
        ))
    })?;
    let mut extra = Map::new();
    extra.insert("handle".to_string(), json!(handle));
    if needs_reason {
        let default_reason = format!("operator-{action}d via CLI");
        let reason = flag_value(&args.rest, "--reason").unwrap_or(&default_reason);
        extra.insert("reason".to_string(), json!(reason));
    }
    driver::run_pipeline(
        project_root,
        pipeline_key,
        &[action.to_string()],
        true,
        &extra,
    )
}

fn subagents_resume(project_root: &str, args: &ActionArgs) -> Result<Value> {
    let handle = first_positional(&args.rest)
        .ok_or_else(|| usage_err("subagents resume: missing <handle> positional argument."))?;
    let mut extra = Map::new();
    extra.insert("handle".to_string(), json!(handle));
    extra.insert(
        "continue_transcript".to_string(),
        json!(!args
            .rest
            .iter()
            .any(|a| a == "--no-continue" || a == "--no-continue-transcript")),
    );
    if let Some(input) = flag_value(&args.rest, "--input") {
        extra.insert("input".to_string(), json!(input));
    }
    driver::run_pipeline(
        project_root,
        "subagents-resume",
        &["resume".to_string()],
        true,
        &extra,
    )
}

fn subagents_stop(project_root: &str, args: &ActionArgs) -> Result<Value> {
    let handle = first_positional(&args.rest)
        .ok_or_else(|| usage_err("subagents stop: missing <handle> positional argument."))?;
    let mut extra = Map::new();
    extra.insert("handle".to_string(), json!(handle));
    extra.insert(
        "graceful".to_string(),
        json!(!args
            .rest
            .iter()
            .any(|a| a == "--hard" || a == "--no-graceful")),
    );
    let reason = flag_value(&args.rest, "--reason").unwrap_or("parent takeover requested via CLI");
    extra.insert("reason".to_string(), json!(reason));
    driver::run_pipeline(
        project_root,
        "subagents-stop",
        &["stop".to_string()],
        true,
        &extra,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn action_args(action: Option<&str>, rest: &[&str]) -> ActionArgs {
        ActionArgs {
            action: action.map(str::to_string),
            rest: rest.iter().map(|s| s.to_string()).collect(),
        }
    }

    #[test]
    fn first_positional_skips_flags() {
        let rest = vec![
            "--reason".to_string(),
            "x".to_string(),
            "handle-1".to_string(),
        ];
        assert_eq!(first_positional(&rest), Some("handle-1"));
    }

    #[test]
    fn first_positional_keeps_handle_after_boolean_flags() {
        let rest = vec!["--hard".to_string(), "handle-1".to_string()];
        assert_eq!(first_positional(&rest), Some("handle-1"));
    }

    #[test]
    fn flag_value_reads_pair() {
        let rest = vec!["--status".to_string(), "paused".to_string()];
        assert_eq!(flag_value(&rest, "--status"), Some("paused"));
        assert_eq!(flag_value(&rest, "--missing"), None);
    }

    #[test]
    fn flag_value_rejects_missing_value_before_next_flag() {
        let rest = vec!["--reason".to_string(), "--hard".to_string()];
        assert_eq!(flag_value(&rest, "--reason"), None);
    }

    #[test]
    fn subagents_unknown_action_is_usage_error() {
        let err = run_subagents("/tmp", &action_args(Some("bogus"), &[])).expect_err("usage");
        assert!(err.to_string().contains("[usage]"));
    }

    #[test]
    fn subagents_stop_defaults_to_graceful() {
        let args = action_args(Some("stop"), &["wkr-1", "--reason", "parent takeover"]);
        assert_eq!(first_positional(&args.rest), Some("wkr-1"));
        assert_eq!(flag_value(&args.rest, "--reason"), Some("parent takeover"));
        assert!(!args.rest.iter().any(|arg| arg == "--hard"));
    }

    #[test]
    fn path_metadata_unknown_action_is_usage_error() {
        let args = PathMetadataArgs {
            action: "bogus".into(),
            path: None,
            namespace: None,
            data: None,
            kind: None,
        };
        let err = run_path_metadata("/tmp", &args).expect_err("usage");
        assert!(err.to_string().contains("[usage]"));
    }
}
