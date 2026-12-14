//! Turning a Burin subcommand plus its argv into a `harn` invocation.
//!
//! The Rust port of `tui/src/util/harn-cli.ts` + `harn-cli-invocation.ts`:
//! the subcommand -> pipeline dispatch manifest, the `--json` / output-format
//! normalization, the per-subcommand action-verb defaults and argv rewrites,
//! and the structured `BURIN_PIPELINE_INPUT_JSON` envelope. Nothing here
//! spawns a process; [`super`] owns that.

use anyhow::{anyhow, Result};
use serde_json::{json, Map, Value};

use super::workspace_service::{runtime_diagnostics_input, workspace_service_status};

/// Resolve the `.harn` pipeline path (relative to `PIPELINE_ROOT`) for a logical
/// subcommand. This is the Rust port of the `PIPELINE_DISPATCH` manifest in
/// `tui/src/headless/pipeline-dispatch.ts` — the single source of truth for the
/// subcommand -> pipeline mapping. Only the headless-surface entries the Rust
/// crate routes through are listed (the editor `oneshot`/`mode` entries are not
/// reachable from this CLI).
pub fn pipeline_for(subcommand: &str) -> Option<&'static str> {
    let path = match subcommand {
        "check" => "health/check.harn",
        "commands" => "health/commands.harn",
        "context" => "knowledge/context.harn",
        "context-profile" => "workspace/context-profile.harn",
        "diagnose" => "health/diagnose.harn",
        "env" => "workspace/env.harn",
        "preflight" => "health/preflight.harn",
        "skills" => "workspace/skills.harn",
        "status" => "health/status.harn",
        "eval" => "eval/run.harn",
        "import" => "knowledge/import.harn",
        "learn" => "knowledge/learn.harn",
        "librarian" => "knowledge/librarian.harn",
        "memory" => "knowledge/memory.harn",
        "notification-summary" => "oneshot/notification-summary.harn",
        "title-gen" => "oneshot/title-gen.harn",
        "pr-monitor" => "pr/monitor.harn",
        "repo-hud" => "infra/repo-hud-preview.harn",
        "session-goal" => "session/goal.harn",
        "teardown" => "workspace/teardown.harn",
        "path-metadata-get" => "path-metadata/get.harn",
        "path-metadata-set" => "path-metadata/set.harn",
        "path-metadata-entries" => "path-metadata/entries.harn",
        "plan-review" => "oneshot/review-markdown-plan.harn",
        "subagents-list" => "subagents/list.harn",
        "subagents-pause" => "subagents/pause.harn",
        "subagents-resume" => "subagents/resume.harn",
        "subagents-cancel" => "subagents/cancel.harn",
        "subagents-stop" => "subagents/stop.harn",
        "subagents-inspect" => "subagents/inspect.harn",
        _ => return None,
    };
    Some(path)
}

/// Whether a `memory` invocation changes the memory store. Listing stays a
/// read-only child; add, forget, accept, and reject cross the project-write
/// boundary because the store lives under the project's `.harn/`. So do
/// `checks set` and `checks clear`: a command the user sets is a memory.
pub fn memory_action_writes(args: &[String]) -> bool {
    match args.first().map(String::as_str) {
        Some("add" | "remember" | "forget" | "delete" | "remove" | "accept" | "reject") => true,
        Some("checks") => matches!(args.get(1).map(String::as_str), Some("set" | "clear")),
        _ => false,
    }
}

/// How long a background one-shot may run before it is killed.
///
/// These run behind the user's work with nobody watching them, so a child that
/// blocks (a credential prompt, a wedged provider) must not hold its thread,
/// or its process, forever (bc#9402). Commands the user started are unbounded.
pub fn pipeline_timeout(subcommand: &str) -> Option<std::time::Duration> {
    match subcommand {
        "title-gen" | "notification-summary" => Some(std::time::Duration::from_secs(90)),
        _ => None,
    }
}

/// Which credentials a pipeline child receives. Only the runs that call a
/// model get the values behind the host's staged references; they resolve
/// their route (`auto` included) inside the child, so they need every provider
/// the host holds (bc#9403, bc#9419). The decision follows the action the
/// pipeline will dispatch, so `learn curate` calls a model while `learn list`
/// and `learn accept` stay credential-free.
pub fn pipeline_launch_credentials(subcommand: &str, args: &[String]) -> super::LaunchCredentials {
    match (subcommand, pipeline_action(subcommand, args).as_str()) {
        ("title-gen" | "notification-summary", _) | ("learn", "curate" | "crystallize") => {
            super::LaunchCredentials::Resolved
        }
        _ => super::LaunchCredentials::Inherited,
    }
}

/// The action verb a pipeline dispatches: the explicit first token when the
/// subcommand takes one, else its default.
fn pipeline_action(subcommand: &str, args: &[String]) -> String {
    if has_explicit_action_token(subcommand, args) {
        args.first().cloned().unwrap_or_default().to_lowercase()
    } else {
        default_action_for(subcommand).to_lowercase()
    }
}

/// Whether the args already select a JSON output, mirroring `expectsJSON` /
/// `ensureJSONFlag` in `harn-cli-invocation.ts`.
pub(super) fn args_request_json(args: &[String]) -> bool {
    let args = &args[..args
        .iter()
        .position(|arg| arg == "--")
        .unwrap_or(args.len())];
    if args
        .iter()
        .any(|a| a == "--json" || a == "--jsonl" || a == "--output=json" || a == "--output=jsonl")
    {
        return true;
    }
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        if arg == "--output" {
            if let Some(next) = iter.next() {
                if next == "json" || next == "jsonl" {
                    return true;
                }
            }
        }
    }
    false
}

/// Append `--json` if no JSON output flag is present (the Rust port of
/// `ensureJSONFlag`).
pub(super) fn ensure_json_flag(args: &[String]) -> Vec<String> {
    if args_request_json(args) {
        args.to_vec()
    } else {
        let mut v = args.to_vec();
        let at = v.iter().position(|arg| arg == "--").unwrap_or(v.len());
        v.insert(at, "--json".to_string());
        v
    }
}

/// The `output_format` field for the pipeline input envelope, mirroring
/// `outputFormatForArgs` in `harn-cli.ts`.
pub(super) fn output_format_for(args: &[String]) -> &'static str {
    if args.iter().any(|a| a == "--json" || a == "--output=json") {
        "json"
    } else if args.iter().any(|a| a == "--jsonl" || a == "--output=jsonl") {
        "jsonl"
    } else {
        let mut iter = args.iter();
        while let Some(arg) = iter.next() {
            if arg == "--output" {
                if let Some(next) = iter.next() {
                    if next == "json" {
                        return "json";
                    }
                    if next == "jsonl" {
                        return "jsonl";
                    }
                }
            }
        }
        "text"
    }
}

/// Subcommands whose first positional token is an explicit action verb, from
/// `subcommandsWithActionToken` in `harn-cli.ts`.
fn has_explicit_action_token(subcommand: &str, args: &[String]) -> bool {
    let with_token = matches!(
        subcommand,
        "env"
            | "learn"
            | "librarian"
            | "memory"
            | "merge-captain"
            | "persona"
            | "repo-hud"
            | "skills"
    );
    with_token
        && args
            .first()
            .map(|first| !first.starts_with('-'))
            .unwrap_or(false)
}

/// The default action verb for a subcommand, from `defaultActionForSubcommand`.
fn default_action_for(subcommand: &str) -> &'static str {
    match subcommand {
        "env" => "scan",
        "learn" => "status",
        "librarian" => "stats",
        "memory" => "list",
        "merge-captain" => "sweep",
        "persona" => "list",
        "skills" => "explain",
        _ => "",
    }
}

/// Positional (non-flag) args, dropping `--output`/`-o` and their values, from
/// `positionalArgs` in `harn-cli.ts`.
pub(super) fn positional_args(args: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--output" || arg == "-o" {
            index += 2;
            continue;
        }
        if arg.starts_with('-') {
            index += 1;
            continue;
        }
        out.push(arg.clone());
        index += 1;
    }
    out
}

/// Build the structured pipeline-input envelope, the Rust port of
/// `pipelineInputForSubcommand` in `harn-cli.ts`. `extra` overlays any
/// caller-supplied `pipelineInput` (path-metadata / subagents pass these).
pub(super) fn pipeline_input(
    subcommand: &str,
    args: &[String],
    project_root: &str,
    extra: &Map<String, Value>,
) -> Value {
    let output_format = output_format_for(args);
    let action = pipeline_action(subcommand, args);
    let action_args: Vec<String> = if has_explicit_action_token(subcommand, args) {
        args[1..].to_vec()
    } else {
        args.to_vec()
    };
    let value_args = positional_args(&action_args);

    let mut input = Map::new();
    input.insert(
        "subcommand".to_string(),
        json!(if subcommand == "env" {
            action.clone()
        } else {
            subcommand.to_string()
        }),
    );
    input.insert("action".to_string(), json!(action));
    input.insert("args".to_string(), json!(action_args));
    input.insert("argv".to_string(), json!(args));
    input.insert(
        "provider".to_string(),
        json!(value_args.first().cloned().unwrap_or_default()),
    );
    input.insert(
        "value".to_string(),
        json!(value_args.get(1).cloned().unwrap_or_default()),
    );
    input.insert(
        "name".to_string(),
        json!(value_args.first().cloned().unwrap_or_default()),
    );
    input.insert("project_root".to_string(), json!(project_root));
    input.insert("project_path".to_string(), json!(project_root));
    input.insert("output_format".to_string(), json!(output_format));
    input.insert("metadata_summary".to_string(), json!({}));
    input.insert(
        "workspace_service".to_string(),
        workspace_service_status(project_root),
    );
    if subcommand_uses_runtime_diagnostics(subcommand) {
        for (key, value) in runtime_diagnostics_input(project_root) {
            input.insert(key, value);
        }
    }
    input.insert("totals".to_string(), json!({}));
    input.insert("phases".to_string(), json!([]));
    // Overlay caller-supplied pipeline input (matches the TS spread order:
    // base first, then `...pipelineInput`).
    for (key, value) in extra {
        input.insert(key.clone(), value.clone());
    }
    Value::Object(input)
}

/// Build the same structured pipeline input envelope that [`run_pipeline`]
/// passes through `BURIN_PIPELINE_INPUT_JSON`, without spawning `harn`.
pub fn pipeline_input_for_subcommand(
    subcommand: &str,
    args: &[String],
    project_root: &str,
    force_json: bool,
    extra_input: &Map<String, Value>,
) -> Value {
    let effective_args = if force_json {
        ensure_json_flag(args)
    } else {
        args.to_vec()
    };
    pipeline_input(subcommand, &effective_args, project_root, extra_input)
}

fn subcommand_uses_runtime_diagnostics(subcommand: &str) -> bool {
    matches!(subcommand, "check" | "diagnose")
}

/// `merge-captain` action rewrite (`mergeCaptainArgs` in `merge-captain.ts`):
/// `sweep` becomes `run --once`; retired `status`/`plan` aliases route to
/// native help instead of delegating to unsupported Harn subcommands. Returns
/// the argv to hand to [`run_native`] (without the leading `merge-captain`
/// token, which the caller prepends).
pub struct NativeActionAlias {
    pub name: &'static str,
    pub target: &'static str,
    pub injected: &'static [&'static str],
}

pub const MERGE_CAPTAIN_ALIASES: &[NativeActionAlias] = &[
    NativeActionAlias {
        name: "sweep",
        target: "run",
        injected: &["--once"],
    },
    NativeActionAlias {
        name: "status",
        target: "help",
        injected: &[],
    },
    NativeActionAlias {
        name: "plan",
        target: "help",
        injected: &[],
    },
];

pub fn merge_captain_native_args(args: &[String]) -> Vec<String> {
    let action = args
        .first()
        .map(|a| a.to_lowercase())
        .unwrap_or_else(|| "run".to_string());
    let mut out = vec!["merge-captain".to_string()];
    if let Some(alias) = MERGE_CAPTAIN_ALIASES
        .iter()
        .find(|alias| alias.name == action)
    {
        out.push(alias.target.to_string());
        out.extend(alias.injected.iter().map(|value| value.to_string()));
        if alias.target != "help" {
            out.extend(args.iter().skip(1).cloned());
        }
    } else {
        out.extend(args.iter().cloned());
    }
    out
}

/// `agents` routes through `harn persona <action> ...` (see `agents.ts`):
/// default action is `list`. Returns the argv for [`run_native`].
pub fn agents_native_args(args: &[String]) -> Vec<String> {
    persona_native_args(args)
}

/// `persona` defaults to `list` when no args are given (`persona.ts`).
pub fn persona_native_args(args: &[String]) -> Vec<String> {
    let mut out = vec!["persona".to_string()];
    if args.is_empty() {
        out.push("list".to_string());
    } else {
        out.extend(args.iter().cloned());
    }
    out
}

/// `repl` runs `harn repl <args>` (`repl.ts`).
pub fn repl_native_args(args: &[String]) -> Vec<String> {
    let mut out = vec!["repl".to_string()];
    out.extend(args.iter().cloned());
    out
}

/// `pr-monitor` collapses its args into one joined positional arg
/// (`pr-monitor.ts`: `[args.join(" ").trim()].filter(Boolean)`).
pub fn pr_monitor_pipeline_args(args: &[String]) -> Vec<String> {
    let joined = args.join(" ").trim().to_string();
    if joined.is_empty() {
        Vec::new()
    } else {
        vec![joined]
    }
}

/// Normalize env pipeline args before they reach [`pipeline_input`].
///
/// `env` is action-token based, but it also accepts scan filters as bare
/// positionals. Unknown leading tokens therefore stay scan filters instead of
/// becoming unsupported actions.
pub fn env_pipeline_args(args: &[String]) -> Vec<String> {
    let Some(first) = args.first() else {
        return Vec::new();
    };
    let normalized = first.trim().to_ascii_lowercase();
    match normalized.as_str() {
        "show" | "status" => {
            let mut forwarded = vec!["scan".to_string()];
            forwarded.extend(args.iter().skip(1).cloned());
            forwarded
        }
        "--help" | "-h" => {
            let mut forwarded = vec!["help".to_string()];
            forwarded.extend(args.iter().skip(1).cloned());
            forwarded
        }
        "--version" => {
            let mut forwarded = vec!["version".to_string()];
            forwarded.extend(args.iter().skip(1).cloned());
            forwarded
        }
        "scan" | "profile" | "list" | "install" | "host" | "help" | "version" => args.to_vec(),
        _ => {
            let mut forwarded = vec!["scan".to_string()];
            forwarded.extend(args.iter().cloned());
            forwarded
        }
    }
}

/// Parse a `--data` JSON object for `path-metadata set`, surfacing the same
/// validation errors as `path-metadata.ts` (`set` requires an object payload).
pub fn parse_path_metadata_data(raw: &str) -> Result<Value> {
    let value: Value = serde_json::from_str(raw)
        .map_err(|e| usage_err(&format!("path-metadata set: --data JSON parse failed: {e}")))?;
    if !value.is_object() {
        return Err(usage_err(
            "path-metadata set: --data must be a JSON object.",
        ));
    }
    Ok(value)
}

/// Mark a CLI usage error with a stable `[usage]` prefix so the headless runner
/// can map it to exit code 2 without needing a custom error type.
pub fn usage_err(message: &str) -> anyhow::Error {
    anyhow!("[usage] {message}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::harn_driver::test_support::{temp_project, write_provider_catalog};

    #[test]
    fn pipeline_for_known_subcommands() {
        assert_eq!(pipeline_for("eval"), Some("eval/run.harn"));
        assert_eq!(
            pipeline_for("path-metadata-set"),
            Some("path-metadata/set.harn")
        );
        assert_eq!(
            pipeline_for("notification-summary"),
            Some("oneshot/notification-summary.harn")
        );
        assert_eq!(pipeline_for("subagents-list"), Some("subagents/list.harn"));
        assert_eq!(pipeline_for("subagents-stop"), Some("subagents/stop.harn"));
        assert_eq!(
            pipeline_for("context-profile"),
            Some("workspace/context-profile.harn")
        );
        assert_eq!(pipeline_for("skills"), Some("workspace/skills.harn"));
        assert_eq!(pipeline_for("not-a-subcommand"), None);
    }

    #[test]
    fn ensure_json_flag_is_idempotent() {
        assert_eq!(ensure_json_flag(&["--json".into()]), vec!["--json"]);
        assert_eq!(
            ensure_json_flag(&["list".into()]),
            vec!["list".to_string(), "--json".to_string()]
        );
        // Already JSON via --output json: do not double-add.
        assert_eq!(
            ensure_json_flag(&["--output".into(), "json".into()]),
            vec!["--output".to_string(), "json".to_string()]
        );
    }

    #[test]
    fn forced_json_preserves_the_positional_boundary() {
        for value in ["--literal", "--json", "--output=json", "--jsonl"] {
            let args = ["inspect".into(), "--".into(), value.into()];
            assert!(!args_request_json(&args), "positional data: {value}");
            assert_eq!(ensure_json_flag(&args), ["inspect", "--json", "--", value]);
        }
        assert_eq!(
            ensure_json_flag(&[
                "inspect".into(),
                "--json".into(),
                "--".into(),
                "--literal".into()
            ]),
            ["inspect", "--json", "--", "--literal"]
        );
    }

    #[test]
    fn output_format_detection() {
        assert_eq!(output_format_for(&["--json".into()]), "json");
        assert_eq!(output_format_for(&["--jsonl".into()]), "jsonl");
        assert_eq!(
            output_format_for(&["--output".into(), "jsonl".into()]),
            "jsonl"
        );
        assert_eq!(output_format_for(&["list".into()]), "text");
    }

    #[test]
    fn explicit_action_token_only_for_token_subcommands() {
        assert!(has_explicit_action_token("learn", &["list".into()]));
        assert!(!has_explicit_action_token("learn", &["--json".into()]));
        // context is not an action-token subcommand.
        assert!(!has_explicit_action_token("context", &["foo".into()]));
    }

    #[test]
    fn pipeline_input_env_maps_subcommand_to_action() {
        // `env`'s subcommand field is the action (TS: `subcommand === "env" ? action : ...`).
        let input = pipeline_input("env", &["profile".into()], "/proj", &Map::new());
        assert_eq!(input["subcommand"], json!("profile"));
        assert_eq!(input["action"], json!("profile"));
    }

    #[test]
    fn pipeline_input_overlays_extra() {
        let mut extra = Map::new();
        extra.insert("path".into(), json!("src/foo.rs"));
        extra.insert("namespace".into(), json!("burin:enrichment"));
        let input = pipeline_input("path-metadata-get", &["get".into()], "/proj", &extra);
        assert_eq!(input["path"], json!("src/foo.rs"));
        assert_eq!(input["namespace"], json!("burin:enrichment"));
    }

    #[test]
    fn pipeline_input_limits_runtime_diagnostics_to_health_commands() {
        let project = temp_project("runtime-diagnostics-scope");
        write_provider_catalog(&project, &["BURIN_TUI_TEST_API_KEY"], None);

        let health = pipeline_input(
            "diagnose",
            &["--json".into()],
            project.to_str().expect("utf8 project"),
            &Map::new(),
        );
        assert!(health.get("env").is_some());
        assert!(health.get("dotenv").is_some());
        assert!(health.get("mcp_paths").is_some());

        let context = pipeline_input(
            "context",
            &["--json".into()],
            project.to_str().expect("utf8 project"),
            &Map::new(),
        );
        assert!(context.get("env").is_none());
        assert!(context.get("dotenv").is_none());
        assert!(context.get("mcp_paths").is_none());

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn merge_captain_sweep_rewrites_to_run_once() {
        assert_eq!(
            merge_captain_native_args(&["sweep".into()]),
            vec!["merge-captain", "run", "--once"]
        );
        // Empty args default the action to "run" (TS `args[0] ?? "run"`), which
        // is NOT the `sweep` rewrite — it passes through as `merge-captain`.
        assert_eq!(merge_captain_native_args(&[]), vec!["merge-captain"]);
        assert_eq!(
            merge_captain_native_args(&["status".into()]),
            vec!["merge-captain", "help"]
        );
        assert_eq!(
            merge_captain_native_args(&["plan".into()]),
            vec!["merge-captain", "help"]
        );
    }

    #[test]
    fn agents_routes_through_persona() {
        assert_eq!(agents_native_args(&[]), vec!["persona", "list"]);
        assert_eq!(
            agents_native_args(&["show".into(), "abc".into()]),
            vec!["persona", "show", "abc"]
        );
    }

    #[test]
    fn persona_defaults_to_list() {
        assert_eq!(persona_native_args(&[]), vec!["persona", "list"]);
        assert_eq!(
            persona_native_args(&["doctor".into()]),
            vec!["persona", "doctor"]
        );
    }

    #[test]
    fn pr_monitor_joins_args() {
        assert_eq!(
            pr_monitor_pipeline_args(&["owner/repo".into(), "123".into()]),
            vec!["owner/repo 123"]
        );
        assert_eq!(pr_monitor_pipeline_args(&[]), Vec::<String>::new());
    }

    #[test]
    fn env_pipeline_args_preserve_known_actions() {
        assert_eq!(
            env_pipeline_args(&["host".into(), "--json".into()]),
            vec!["host", "--json"]
        );
        assert_eq!(env_pipeline_args(&["version".into()]), vec!["version"]);
    }

    #[test]
    fn env_pipeline_args_normalize_aliases() {
        assert_eq!(env_pipeline_args(&["status".into()]), vec!["scan"]);
        assert_eq!(
            env_pipeline_args(&["--version".into(), "--json".into()]),
            vec!["version", "--json"]
        );
        assert_eq!(
            env_pipeline_args(&["--help".into(), "--json".into()]),
            vec!["help", "--json"]
        );
    }

    #[test]
    fn env_pipeline_args_keep_unknown_tokens_as_scan_filters() {
        assert_eq!(
            env_pipeline_args(&["swift".into(), "zig".into()]),
            vec!["scan", "swift", "zig"]
        );
        assert_eq!(
            env_pipeline_args(&["--json".into(), "swift".into()]),
            vec!["scan", "--json", "swift"]
        );
    }

    #[test]
    fn parse_path_metadata_data_validates_object() {
        assert!(parse_path_metadata_data("{\"k\":1}").is_ok());
        assert!(parse_path_metadata_data("[1,2]").is_err());
        assert!(parse_path_metadata_data("not json").is_err());
    }

    #[test]
    fn only_the_model_calling_one_shots_resolve_launch_credentials() {
        use crate::harn_driver::LaunchCredentials;
        let args = |tokens: &[&str]| tokens.iter().map(|t| t.to_string()).collect::<Vec<_>>();
        for (subcommand, tokens) in [
            ("title-gen", &["--json"][..]),
            ("notification-summary", &["--json"][..]),
            ("learn", &["curate"][..]),
            ("learn", &["Crystallize", "--json"][..]),
        ] {
            assert_eq!(
                pipeline_launch_credentials(subcommand, &args(tokens)),
                LaunchCredentials::Resolved,
                "{subcommand} {tokens:?}"
            );
        }
        for (subcommand, tokens) in [
            ("status", &[][..]),
            ("persona", &[][..]),
            ("subagents-list", &[][..]),
            ("learn", &[][..]),
            ("learn", &["list"][..]),
            ("learn", &["accept", "curate"][..]),
            ("learn", &["--json", "curate"][..]),
        ] {
            assert_eq!(
                pipeline_launch_credentials(subcommand, &args(tokens)),
                LaunchCredentials::Inherited,
                "{subcommand} {tokens:?}"
            );
        }
    }
}
