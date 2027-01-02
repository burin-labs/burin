//! Self-contained subcommand handlers — pure Rust, no in-process engine.
//!
//! Two flavours:
//! - **local** (help, version, echo, commands, session catalog): computed in
//!   Rust from the filesystem / static inventory. Session run report/review
//!   composition lives in the adjacent Harn-delegating adapter.
//! - **harn-CLI-backed** (status, diagnose, preflight, check): invoke the
//!   resolved `harn` binary with `--json` and unwrap its envelope, exactly as
//!   the TS surface did (`runHarnPipelineHeadlessSubcommand`). These are
//!   "self-contained" in that they need no in-process ACP engine — just a
//!   short-lived `harn` subprocess, the same contract the TS surface used.

use super::session_history;
use super::session_receipts::record_delegated_session_mutation;
use std::time::SystemTime;

use anyhow::{anyhow, Result};
pub use burin_tui_util::harn_driver::{find_harn_binary, unwrap_harn_envelope, usage_err};
use serde_json::{json, Map, Value};

use crate::cli::{
    EchoArgs, EnvArgs, OutputArgs, PassthroughArgs, PreflightArgs, SessionsArgs, SubcommandInfo,
    SUBCOMMANDS,
};
use crate::command_error::CommandError;
use crate::exit;
use crate::local_server;
use crate::model_resolve::resolve_model;

// ---- help / version / echo / commands -------------------------------------

/// `help` — usage line + the full subcommand inventory.
pub fn run_help() -> Result<Value> {
    Ok(json!({
        "usage": "burin headless [--project <dir>] [--print-json] <subcommand> [args]",
        "subcommands": inventory_json(),
    }))
}

/// `version` — product and compile-time linked-runtime identity.
pub fn run_version(_project_root: &str) -> Result<Value> {
    let linked_harn = burin_tui_util::product_info::linked_harn();
    let source_age_days = burin_tui_util::product_info::source_age_days(SystemTime::now());
    Ok(json!({
        "name": "burin-tui",
        "version": burin_tui_util::product_info::version(),
        "gitSha": burin_tui_util::product_info::git_sha(),
        "dirty": burin_tui_util::product_info::is_dirty(),
        "buildIdentity": burin_tui_util::product_info::build_identity(),
        "sourceCommitUnix": burin_tui_util::product_info::source_commit_unix(),
        "sourceAgeDays": source_age_days,
        // The profile is part of the identity a timing reader needs: an
        // eval measured on a dev-profile executable runs the Harn VM at
        // opt-level 0, and its wall clock says nothing about a release build.
        "buildProfile": burin_tui_util::product_info::build_profile(),
        "buildOptLevel": burin_tui_util::product_info::build_opt_level(),
        "optimized": burin_tui_util::product_info::is_optimized_build(),
        "linkedHarn": {
            "version": linked_harn.version,
            "revision": linked_harn.revision,
            // Where the linked Harn came from. A source-linked build is not
            // reproducible from a version string, so readers that record run
            // provenance need the checkout and commit, not the release label.
            "source": {
                "kind": linked_harn.source_kind,
                "path": linked_harn.source_path,
                "revision": linked_harn.revision,
            },
        },
    }))
}

/// `commands` — list the subcommand inventory (no harn needed). The TS surface
/// delegated to a harn pipeline, but the inventory itself is the stable answer
/// and the spec calls for a native `commands (list)`.
pub fn run_commands() -> Result<Value> {
    Ok(json!({ "commands": inventory_json() }))
}

/// `gui open` — build the same typed GUI handoff link as the interactive TUI.
pub fn run_gui_handoff(project_root: &str, args: &PassthroughArgs) -> Result<Value> {
    let options =
        burin_tui_util::gui_handoff::parse_gui_handoff_args(project_root, None, &args.args)?;
    let result = burin_tui_util::gui_handoff::build_gui_handoff(options)?;
    Ok(serde_json::to_value(result)?)
}

/// `echo` — echo the task message and optionally the parsed stdin envelopes.
pub fn run_echo(args: &EchoArgs, stdin_lines: &[String]) -> Result<Value> {
    let message = args
        .task
        .clone()
        .filter(|t| !t.trim().is_empty())
        .unwrap_or_else(|| args.message.join(" ").trim().to_string());

    let inputs = if args.stdin {
        stdin_lines
            .iter()
            .map(|line| line.trim())
            .filter(|line| !line.is_empty())
            .map(parse_input_line)
            .collect::<Result<Vec<Value>>>()?
    } else {
        Vec::new()
    };

    Ok(json!({ "message": message, "inputs": inputs }))
}

/// Parse one stdin line as a headless input envelope `{ kind: "input", payload }`
/// and return the inner payload (mirrors `parseHeadlessInputLine` in
/// `envelope.ts`). Errors on malformed JSON / wrong shape.
fn parse_input_line(line: &str) -> Result<Value> {
    let parsed: Value =
        serde_json::from_str(line).map_err(|e| anyhow!("invalid headless stdin JSON: {e}"))?;
    let obj = parsed
        .as_object()
        .ok_or_else(|| anyhow!("headless stdin envelopes must be JSON objects"))?;
    if obj.get("kind").and_then(Value::as_str) != Some("input") {
        return Err(anyhow!(
            "headless stdin envelopes must declare kind=\"input\""
        ));
    }
    let payload = obj
        .get("payload")
        .and_then(Value::as_object)
        .ok_or_else(|| anyhow!("headless stdin input envelopes require an object payload"))?;
    Ok(Value::Object(payload.clone()))
}

fn inventory_json() -> Value {
    Value::Array(
        SUBCOMMANDS
            .iter()
            .filter(|entry| crate::cli::Cli::public_command_visible(entry.name))
            .map(|entry: &SubcommandInfo| {
                json!({
                    "name": entry.name,
                    "summary": entry.summary,
                    "status": entry.status.as_str(),
                })
            })
            .collect(),
    )
}

// ---- sessions (local; reads Harn's canonical project session store) -------

/// `sessions` — `list` (default), `inspect`, report/review, or bundle actions.
/// Reads Harn's canonical project-scoped store. Report/review and
/// export/import/validate delegate to the pinned Harn binary.
pub fn run_sessions(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    if !matches!(args.action.as_str(), "report" | "review") {
        super::session_runs::reject_controls_for_other_action(args)?;
    }
    match args.action.as_str() {
        "list" => burin_tui_util::session_commands::run_session_command(
            project_root,
            &["list".to_string()],
        ),
        "inspect" => {
            let target = args
                .target
                .as_deref()
                .ok_or_else(|| usage_err("sessions inspect requires a session id or id prefix."))?;
            burin_tui_util::session_commands::run_session_command(
                project_root,
                &["inspect".to_string(), target.to_string()],
            )
        }
        "report" => super::session_runs::run_report(project_root, args),
        "review" => super::session_runs::run_review(project_root, args),
        "export" => super::session_export::run_session_export(project_root, args, false),
        "redaction-preview" => super::session_export::run_session_export(project_root, args, true),
        "import" => run_session_import(project_root, args),
        "validate" => run_session_validate(project_root, args),
        "retention" => session_history::run_retention(project_root, args),
        "sweep" => session_history::run_sweep(project_root, args),
        "clear" => session_history::run_clear(project_root, args),
        other => Err(usage_err(&format!(
            "unknown sessions action \"{other}\". Use {}. Remote controls use `burin headless session`.",
            crate::cli::session_actions_with_visibility(|surface| burin_feature_flags::FeatureFlags::new().is_surface_visible(surface)).join(" | ")
        ))),
    }
}

fn run_session_import(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    let bundle = args
        .target
        .as_deref()
        .ok_or_else(|| usage_err("sessions import requires a bundle path."))?;
    let mut harn_args = vec![
        "session".to_string(),
        "import".to_string(),
        bundle.to_string(),
    ];
    if let Some(out) = args.out.as_deref() {
        harn_args.extend(["--out".to_string(), out.to_string()]);
    }
    if args
        .rest
        .iter()
        .any(|arg| arg == "--allow-unsafe-secret-markers")
    {
        harn_args.push("--allow-unsafe-secret-markers".to_string());
    }
    record_delegated_session_mutation(
        project_root,
        "session.import",
        "session-bundle",
        bundle,
        || burin_tui_util::harn_driver::run_native(project_root, &harn_args, false),
    )
}

fn run_session_validate(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    let bundle = args
        .target
        .as_deref()
        .ok_or_else(|| usage_err("sessions validate requires a bundle path."))?;
    let mut harn_args = vec![
        "session".to_string(),
        "validate".to_string(),
        bundle.to_string(),
        "--json".to_string(),
    ];
    if args
        .rest
        .iter()
        .any(|arg| arg == "--allow-unsafe-secret-markers")
    {
        harn_args.push("--allow-unsafe-secret-markers".to_string());
    }
    burin_tui_util::harn_driver::run_native(project_root, &harn_args, true)
}

// ---- harn-CLI-backed: status / env / diagnose / preflight / check ----------

/// `status` — `harn status --json`, envelope unwrapped.
pub fn run_status(project_root: &str, args: &OutputArgs) -> Result<Value> {
    run_harn_pipeline(project_root, "status", &args.to_argv())
}

/// `env` — the deterministic repo environment profile / scan.
///
/// History: C7 (#20) moved this natively into Rust because the standalone
/// `harn` subprocess had NO Burin host bridge and `env.*` host calls failed.
/// The profile derivation has since moved into shared Harn
/// (`lib/host/env-profile.harn`), which needs no host bridge at all, so the
/// pipeline path works standalone again and the native Rust mirror was
/// deleted. The emitted JSON keeps the historical top-level
/// `{schemaVersion, packageManagers, testCommands, …}` shape that the eval
/// best-of-N selector (`run-eval.harn::project_own_test_command`) parses.
/// Derived purely from on-disk markers; never the eval grader.
pub fn run_env(project_root: &str, args: &EnvArgs) -> Result<Value> {
    let action = if args.action.is_empty() || args.action.starts_with('-') {
        "scan"
    } else {
        args.action.as_str()
    };
    let root = std::path::Path::new(project_root);
    match action {
        "profile" => run_env_profile(project_root, &args.rest),
        "commands" | "command" => run_env_commands(project_root, &args.rest),
        "lifecycle" => burin_tui_util::worktree_lifecycle::run_worktree_lifecycle_command_value(
            root, &args.rest,
        )
        .map_err(|err| anyhow!(err)),
        "sync" => run_env_sync(project_root, &args.rest),
        // `scan`/`list`/`install`/`host` are catalog and detection actions the
        // shared `workspace/env.harn` pipeline owns. `scan` used to be answered
        // here with a hard-coded empty tool array, which was a third place
        // telling a caller that this machine has no developer tools at all.
        // Detection now lives in `lib/host/env-detect.harn`, so the pipeline is
        // the only answer and this surface forwards to it.
        _ => {
            let mut raw_args = Vec::with_capacity(args.rest.len() + 1);
            raw_args.push(action.to_string());
            raw_args.extend(args.rest.iter().cloned());
            let mut forwarded = super::harn_driver::env_pipeline_args(&raw_args);
            if !forwarded.iter().any(|a| a == "--json") {
                forwarded.push("--json".to_string());
            }
            run_harn_pipeline(project_root, "env", &forwarded)
        }
    }
}

fn run_env_sync(project_root: &str, args: &[String]) -> Result<Value> {
    let root = std::path::Path::new(project_root);
    let profile = sync_manifest_profile(root);
    burin_tui_util::worktree_sync_manifest::command_value(root, args, &profile)
        .map_err(|error| usage_err(&error))
}

fn run_env_profile(project_root: &str, args: &[String]) -> Result<Value> {
    if let Some(root) = parse_env_profile_doctor_root(project_root, args)? {
        let report = burin_tui_util::env_profile_commands::profile_doctor_report(&root)
            .map_err(|error| anyhow!(error))?;
        return Ok(burin_tui_util::env_profile_commands::profile_doctor_value(
            &report,
        ));
    }
    let options = parse_env_profile_args(project_root, args)?;
    let profile = burin_tui_util::env_profile_commands::derived_env_profile(&options.root)
        .map_err(|error| anyhow!(error))?;
    if options.write {
        burin_tui_util::env_profile_commands::write_saved_profile(&options.root, &profile)
            .map_err(|error| anyhow!(error))?;
    }
    Ok(profile)
}

fn parse_env_profile_doctor_root(
    project_root: &str,
    args: &[String],
) -> Result<Option<std::path::PathBuf>> {
    let base_root = std::path::Path::new(project_root);
    let mut root = base_root.to_path_buf();
    let mut doctor = false;
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "doctor" | "diagnose" => {
                if doctor {
                    return Err(usage_err("env profile doctor accepts doctor only once."));
                }
                doctor = true;
            }
            "--json" | "--jsonl" => {}
            "--root" => {
                let value = iter
                    .next()
                    .ok_or_else(|| usage_err("env profile doctor --root requires a path."))?;
                root = resolve_env_profile_root(base_root, value);
            }
            other if other.starts_with("--root=") => {
                let value = &other["--root=".len()..];
                if value.trim().is_empty() {
                    return Err(usage_err("env profile doctor --root requires a path."));
                }
                root = resolve_env_profile_root(base_root, value);
            }
            "--help" | "-h" | "help" if doctor => {
                return Err(usage_err("Usage: env profile doctor [--root <path>]"));
            }
            other if doctor => {
                return Err(usage_err(&format!(
                    "unknown env profile doctor argument: {other}. Usage: env profile doctor [--root <path>]"
                )));
            }
            _ => return Ok(None),
        }
    }
    Ok(doctor.then_some(root))
}

fn run_env_commands(project_root: &str, args: &[String]) -> Result<Value> {
    let section = burin_tui_util::env_profile_commands::parse_command_section_args(args)
        .map_err(|error| usage_err(&error))?;
    let root = std::path::Path::new(project_root);
    let profile = active_env_profile(root)?;
    burin_tui_util::env_profile_commands::commands_value(&profile, section.as_deref())
        .map_err(|error| usage_err(&error))
}

fn active_env_profile(root: &std::path::Path) -> Result<Value> {
    match burin_tui_util::env_profile_commands::load_saved_profile(root) {
        Ok(Some(profile)) => Ok(profile),
        Ok(None) => burin_tui_util::env_profile_commands::derived_env_profile(root)
            .map_err(|error| anyhow!(error)),
        Err(error) => Err(anyhow!(error)),
    }
}

fn sync_manifest_profile(root: &std::path::Path) -> Value {
    burin_tui_util::env_profile_commands::load_saved_profile(root)
        .ok()
        .flatten()
        .or_else(|| burin_tui_util::env_profile_commands::derived_env_profile(root).ok())
        .unwrap_or(Value::Null)
}

struct EnvProfileOptions {
    root: std::path::PathBuf,
    write: bool,
}

fn parse_env_profile_args(project_root: &str, args: &[String]) -> Result<EnvProfileOptions> {
    let base_root = std::path::Path::new(project_root);
    let mut root = base_root.to_path_buf();
    let mut write = false;
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--write" => write = true,
            "--json" | "--jsonl" => {}
            "--root" => {
                let value = iter
                    .next()
                    .ok_or_else(|| usage_err("env profile --root requires a path."))?;
                root = resolve_env_profile_root(base_root, value);
            }
            other if other.starts_with("--root=") => {
                let value = &other["--root=".len()..];
                if value.trim().is_empty() {
                    return Err(usage_err("env profile --root requires a path."));
                }
                root = resolve_env_profile_root(base_root, value);
            }
            other if other.starts_with("--") => {
                return Err(usage_err(&format!(
                    "unknown env profile option: {other}. Usage: env profile [--write] [--root <path>]"
                )));
            }
            other => {
                root = resolve_env_profile_root(base_root, other);
            }
        }
    }
    Ok(EnvProfileOptions { root, write })
}

fn resolve_env_profile_root(base_root: &std::path::Path, value: &str) -> std::path::PathBuf {
    let candidate = std::path::PathBuf::from(value);
    if candidate.is_absolute() {
        candidate
    } else {
        base_root.join(candidate)
    }
}

/// `diagnose` — `harn diagnose --json` (forces JSON, per `diagnose.ts`).
pub fn run_diagnose(project_root: &str) -> Result<Value> {
    run_harn_pipeline(project_root, "diagnose", &["--json".to_string()])
}

/// `preflight` — `health/preflight.harn`. The TS `preflight.ts` injects a
/// `{ task, selected_model, timeout_seconds }` pipeline-input overlay (the
/// pipeline reads these, not argv), so we mirror that via the driver. The
/// declared verifier (`--verify-command`, or the legacy `BURIN_VERIFY_COMMAND`)
/// lands in pipeline input under the same key the agent turn uses, so
/// health/preflight derives required-output lane targets exactly the way the
/// agent runtime does. `BURIN_PREFLIGHT_PIPELINE_INPUT_JSON` lets eval launchers
/// pass the full agent overlay too, avoiding preflight/agent context drift.
pub fn run_preflight(project_root: &str, args: &PreflightArgs) -> Result<Value> {
    let mut forwarded: Vec<String> = Vec::new();
    if let Some(model) = &args.model {
        forwarded.push("--model".to_string());
        forwarded.push(model.clone());
    }
    if let Some(timeout) = args.timeout {
        forwarded.push("--timeout".to_string());
        forwarded.push(timeout.to_string());
    }
    forwarded.extend(args.rest.iter().cloned());

    let task = args.rest.join(" ").trim().to_string();
    let mut extra = preflight_pipeline_input_overlay_from_env()?;
    // Preflight is a deterministic, credential-isolated helper. Letting the
    // shared task-intent reader dispatch its utility LLM here creates a noisy
    // missing-key fallback and makes readiness depend on provider health. The
    // real agent run classifies intent inside its credential-brokered engine;
    // preflight derives required outputs from the explicit task/overlay below.
    extra.insert("task_intent_classifier_enabled".to_string(), json!(false));
    extra.insert("task".to_string(), json!(task.clone()));
    extra.insert(
        "selected_model".to_string(),
        json!(args.model.clone().unwrap_or_default()),
    );
    extra.insert(
        "timeout_seconds".to_string(),
        json!(args.timeout.unwrap_or(0)),
    );
    let selected_model_facts = selected_preflight_model_facts(project_root, args.model.as_deref());
    if !extra.contains_key("selected_provider") {
        if let Some(facts) = selected_model_facts.as_ref() {
            extra.insert(
                "selected_provider".to_string(),
                json!(facts.provider.clone()),
            );
            extra
                .entry("selected_model_provider".to_string())
                .or_insert_with(|| json!(facts.provider.clone()));
        }
    }
    if !extra.contains_key("selected_tool_format") {
        if let Some(SelectedPreflightModelFacts {
            tool_format: Some(tool_format),
            ..
        }) = selected_model_facts.as_ref()
        {
            extra.insert("selected_tool_format".to_string(), json!(tool_format));
        }
    }
    crate::session_goal_input::SessionGoalInput::resolve(
        args.verify_command.as_deref(),
        None,
        None,
        args.needs_link,
    )
    .insert_into(&mut extra);

    let workspace_service = super::harn_driver::workspace_service_status(project_root);
    extra.insert("workspace_service".to_string(), workspace_service.clone());
    let skill_catalog = burin_tui_util::skill_catalog::skill_catalog_diagnostics(project_root);
    extra.insert("external_skill_catalog".to_string(), skill_catalog.clone());

    let local_runtime_success_text =
        if let Some(SelectedPreflightModelFacts {
            provider, model_id, ..
        }) = selected_model_facts.as_ref()
        {
            match local_server::preflight_readiness(project_root, provider, model_id) {
                Ok(local_server::LocalEndpointCheck::Verified(readiness)) => Some(
                    local_server::render_preflight_success_message(&readiness, model_id),
                ),
                // Surface the skip in `preflight_text` rather than swallowing it.
                // This is the only place an operator sees the endpoint verdict, so
                // an invisible skip would read as a verified endpoint.
                Ok(local_server::LocalEndpointCheck::Skipped { reason }) => {
                    Some(local_server::render_skipped_check_message(&reason))
                }
                Ok(local_server::LocalEndpointCheck::NotApplicable) => None,
                Err(message) => {
                    let result = json!({
                        "action": "preflight",
                        "ok": false,
                        "status": "failed",
                        "error": message.clone(),
                        "preflight_text": message,
                        "workspace_service": workspace_service,
                        "skill_catalog": skill_catalog,
                        "raw": Value::Null,
                    });
                    return Err(CommandError::new(exit::ERROR, result).into());
                }
            }
        } else {
            None
        };

    if task.is_empty() {
        if let Some(preflight_text) = local_runtime_success_text {
            return Ok(json!({
                "action": "preflight",
                "ok": true,
                "status": "passed",
                "error": Value::Null,
                "preflight_text": format!(
                    "{preflight_text}\nNo task input was provided, so task-level preflight checks were skipped."
                ),
                "workspace_service": workspace_service,
                "skill_catalog": skill_catalog,
                "raw": Value::Null,
            }));
        }
    }

    let payload =
        super::harn_driver::run_pipeline(project_root, "preflight", &forwarded, false, &extra)?;
    let preflight_text = preflight_text_from_payload(&payload);

    let ok = preflight_ok_from_payload(&payload, &preflight_text);
    let error = if ok {
        Value::Null
    } else {
        json!(preflight_failure_message(&preflight_text))
    };
    let result = json!({
        "action": "preflight",
        "ok": ok,
        "status": if ok { "passed" } else { "failed" },
        "error": error,
        "preflight_text": preflight_text,
        "workspace_service": workspace_service,
        "skill_catalog": skill_catalog,
        "raw": payload,
    });
    if ok {
        Ok(result)
    } else {
        Err(CommandError::new(exit::ERROR, result).into())
    }
}

fn preflight_ok_from_payload(payload: &Value, text: &str) -> bool {
    if let Some((transport_ok, data)) = harn_envelope_data(payload) {
        if !transport_ok {
            return false;
        }
        return preflight_ok_from_payload(data, &preflight_text_from_payload(data));
    }
    if let Some(exit_code) = payload.get("exit_code").and_then(Value::as_i64) {
        if exit_code != 0 {
            return false;
        }
    }
    if let Some(stdout) = payload.get("stdout").and_then(Value::as_str) {
        if let Some(parsed) = parse_json_value(stdout) {
            if !preflight_ok_from_payload(&parsed, &preflight_text_from_payload(&parsed)) {
                return false;
            }
        }
    }
    if let Some(ok) = payload.get("ok").and_then(Value::as_bool) {
        return ok;
    }
    if let Some(status) = payload.get("status").and_then(Value::as_str) {
        let normalized = status.trim().to_ascii_lowercase();
        if matches!(normalized.as_str(), "failed" | "fail" | "error") {
            return false;
        }
        if matches!(normalized.as_str(), "passed" | "pass" | "ok" | "success") {
            return true;
        }
    }

    let normalized = text.trim().to_ascii_lowercase();
    if normalized.is_empty() {
        return false;
    }
    if normalized.starts_with("preflight failed:")
        || normalized.contains("\npreflight failed:")
        || normalized.contains("preflight: fail")
    {
        return false;
    }
    true
}

fn preflight_text_from_payload(payload: &Value) -> String {
    if let Some(text) = payload.as_str() {
        return text.to_string();
    }
    if let Some((_, data)) = harn_envelope_data(payload) {
        return preflight_text_from_payload(data);
    }
    for key in ["preflight_text", "stdout", "message", "text"] {
        if let Some(text) = payload.get(key).and_then(Value::as_str) {
            if let Some(parsed) = parse_json_value(text) {
                return preflight_text_from_payload(&parsed);
            }
            return text.to_string();
        }
    }
    payload.to_string()
}

fn harn_envelope_data(payload: &Value) -> Option<(bool, &Value)> {
    let object = payload.as_object()?;
    if !(object.contains_key("ok") && object.contains_key("data")) {
        return None;
    }
    Some((
        payload.get("ok").and_then(Value::as_bool)?,
        payload.get("data")?,
    ))
}

fn parse_json_value(text: &str) -> Option<Value> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        serde_json::from_str(trimmed).ok()
    }
}

fn preflight_failure_message(text: &str) -> String {
    text.lines()
        .find(|line| !line.trim().is_empty())
        .map(|line| line.trim().to_string())
        .unwrap_or_else(|| "preflight failed without diagnostic output".to_string())
}

/// The model this preflight describes, answered by the one resolver every run
/// uses: an explicit `--model`, else the ambient `HARN_LLM_*` pin, else the
/// catalog default. `None` only when nothing resolves, so the receipt's
/// `selected_provider` and the local-endpoint probe follow what the run would
/// actually do rather than which branch happened to answer (bc#8894).
fn selected_preflight_model_facts(
    project_root: &str,
    model: Option<&str>,
) -> Option<SelectedPreflightModelFacts> {
    let model = model.map(str::trim).filter(|model| !model.is_empty());
    let resolved = resolve_model(project_root, model).ok()?;
    Some(SelectedPreflightModelFacts {
        provider: resolved.provider,
        model_id: resolved.model_id,
        tool_format: resolved.tool_format,
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct SelectedPreflightModelFacts {
    provider: String,
    model_id: String,
    tool_format: Option<String>,
}

fn preflight_pipeline_input_overlay_from_env() -> Result<Map<String, Value>> {
    let Ok(raw) = std::env::var("BURIN_PREFLIGHT_PIPELINE_INPUT_JSON") else {
        return Ok(Map::new());
    };
    if raw.trim().is_empty() {
        return Ok(Map::new());
    }
    let parsed: Value = serde_json::from_str(&raw)
        .map_err(|e| anyhow!("BURIN_PREFLIGHT_PIPELINE_INPUT_JSON must be valid JSON: {e}"))?;
    match parsed {
        Value::Object(map) => Ok(map),
        _ => Err(anyhow!(
            "BURIN_PREFLIGHT_PIPELINE_INPUT_JSON must be a JSON object"
        )),
    }
}

/// `check` — `harn check --json`.
pub fn run_check(project_root: &str) -> Result<Value> {
    run_harn_pipeline(project_root, "check", &["--json".to_string()])
}

/// Drive a subcommand through its `.harn` pipeline and unwrap the `--json`
/// envelope into the inner `data`. The TS surface ran these via
/// `harn run <pipeline.harn> -- <args>` with a `BURIN_PIPELINE_INPUT_JSON` env
/// (see `tui/src/headless/harn-cli-invocation.ts` -> `runHarnPipelineInvocation`),
/// **not** `harn <subcommand>` (which is not a real harn subcommand). We
/// delegate to the shared driver so status/env/diagnose/preflight/check share
/// the exact pipeline-dispatch path used by the other delegated subcommands.
fn run_harn_pipeline(project_root: &str, subcommand: &str, args: &[String]) -> Result<Value> {
    super::harn_driver::run_pipeline(project_root, subcommand, args, false, &Map::new())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::{EchoArgs, EnvArgs};
    use burin_tui_util::test_dir::TestDir;
    use burin_tui_util::test_env::EnvGuard;

    fn temp_project(name: &str) -> TestDir {
        TestDir::new(&format!("burin-headless-{name}-"))
    }

    #[test]
    fn help_lists_every_subcommand() {
        let value = run_help().expect("help");
        let subs = value["subcommands"].as_array().expect("array");
        assert_eq!(
            subs.len(),
            SUBCOMMANDS
                .iter()
                .filter(|entry| crate::cli::Cli::public_command_visible(entry.name))
                .count()
        );
        assert!(subs.iter().any(|row| row["name"] == "agent"));
        assert!(!subs.iter().any(|row| row["name"] == "merge-captain"));
        assert!(subs
            .iter()
            .all(|s| s["name"].is_string() && s["status"].is_string()));
    }

    #[test]
    fn commands_matches_inventory_length() {
        let value = run_commands().expect("commands");
        assert_eq!(
            value["commands"].as_array().expect("array").len(),
            SUBCOMMANDS
                .iter()
                .filter(|entry| crate::cli::Cli::public_command_visible(entry.name))
                .count()
        );
    }

    #[test]
    fn version_has_name_and_version() {
        let value = run_version("/nonexistent/project/root").expect("version");
        assert_eq!(value["name"], json!("burin-tui"));
        assert_eq!(
            value["version"],
            json!(burin_tui_util::product_info::version())
        );
        assert_eq!(
            value["gitSha"],
            json!(burin_tui_util::product_info::git_sha())
        );
        let linked_harn = burin_tui_util::product_info::linked_harn();
        assert_eq!(value["linkedHarn"]["version"], json!(linked_harn.version));
        assert_eq!(value["linkedHarn"]["revision"], json!(linked_harn.revision));
        assert_eq!(
            value["linkedHarn"]["source"]["kind"],
            json!(linked_harn.source_kind)
        );
        assert_eq!(
            value["linkedHarn"]["source"]["revision"],
            json!(linked_harn.revision)
        );
        assert!(value["buildIdentity"]
            .as_str()
            .is_some_and(|id| id.contains(burin_tui_util::product_info::version())));
        assert_eq!(
            value["sourceCommitUnix"],
            json!(burin_tui_util::product_info::source_commit_unix())
        );
        assert!(value["sourceAgeDays"].is_u64() || value["sourceAgeDays"].is_null());
        let profile = value["buildProfile"]
            .as_str()
            .expect("buildProfile is a string");
        assert!(
            profile == "debug" || profile == "release",
            "the build script stamps Cargo's profile name, got {profile:?}"
        );
        let opt_level = value["buildOptLevel"]
            .as_str()
            .expect("buildOptLevel is a string");
        assert!(
            !opt_level.is_empty(),
            "the build script stamps the opt-level"
        );
        assert_eq!(value["optimized"], json!(opt_level != "0"));
    }

    #[test]
    fn echo_joins_positional_message() {
        let args = EchoArgs {
            task: None,
            stdin: false,
            message: vec!["hello".into(), "world".into()],
        };
        let value = run_echo(&args, &[]).expect("echo");
        assert_eq!(value["message"], json!("hello world"));
        assert_eq!(value["inputs"], json!([]));
    }

    #[test]
    fn echo_prefers_task_flag() {
        let args = EchoArgs {
            task: Some("explicit task".into()),
            stdin: false,
            message: vec!["ignored".into()],
        };
        let value = run_echo(&args, &[]).expect("echo");
        assert_eq!(value["message"], json!("explicit task"));
    }

    #[test]
    fn echo_parses_stdin_input_envelopes() {
        let args = EchoArgs {
            task: Some("t".into()),
            stdin: true,
            message: vec![],
        };
        let lines = vec![
            r#"{"kind":"input","payload":{"a":1}}"#.to_string(),
            "   ".to_string(),
            r#"{"kind":"input","payload":{"b":"x"}}"#.to_string(),
        ];
        let value = run_echo(&args, &lines).expect("echo");
        assert_eq!(value["inputs"], json!([{ "a": 1 }, { "b": "x" }]));
    }

    #[test]
    fn echo_rejects_non_input_envelope() {
        let args = EchoArgs {
            task: None,
            stdin: true,
            message: vec![],
        };
        let lines = vec![r#"{"kind":"result","payload":{}}"#.to_string()];
        assert!(run_echo(&args, &lines).is_err());
    }

    /// Point the pipeline runner at the repo's pinned harn binary + bundled
    /// pipelines so profile derivation (now Harn-side) works in tests.
    /// Returns `None` (test skips) when the binary has not been fetched —
    /// e.g. the CI harn-linked lane builds harn crates from source but has
    /// no CLI binary on disk.
    ///
    /// The returned guard is the point, not a formality. These two names were
    /// once written bare, on the reasoning that every caller writes the same
    /// constant so parallel writes are benign. They are benign between these
    /// tests and nowhere else: `BURIN_PIPELINE_DIR` is the third step of
    /// provider-catalog precedence, so a sibling that needs it unset resolves
    /// against this repository's own catalog instead of the fixture it wrote,
    /// and reads a provider neither test ever named. Whether that happens is
    /// decided by how many threads libtest runs, which is the host's core
    /// count: it never fired on a 16-core runner and fires on an 8-core one.
    /// Taking the shared environment lock and restoring on drop is what makes
    /// the write belong to the test that makes it. Bind it for the whole test.
    #[must_use]
    fn pinned_harn_env_or_skip(name: &str) -> Option<EnvGuard> {
        let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("..")
            .join("..");
        let binary = repo_root.join("Sources/BurinCore/Resources/bin/harn");
        let pipelines = repo_root.join("Sources/BurinCore/Resources/pipelines");
        if !binary.exists() || !pipelines.join("mode/auto.harn").exists() {
            // Zero-skip campaign: emit a machine-readable marker (not a silent
            // early return) so CI fails the harn-linked lane on an unexpected
            // skip instead of reporting a false green. See
            // `burin_tui_util::test_skip` and the `Fail on unexpected test
            // skips` gate in `.github/workflows/ci.yml`.
            burin_tui_util::test_skip::emit_test_skip(name, "pinned-harn-not-fetched");
            return None;
        }
        let guard = EnvGuard::new(&["BURIN_HARN_BINARY", "BURIN_PIPELINE_DIR"]);
        guard.set("BURIN_HARN_BINARY", &binary);
        guard.set("BURIN_PIPELINE_DIR", &pipelines);
        Some(guard)
    }

    #[test]
    fn env_profile_write_persists_native_profile() {
        let Some(_pinned_harn) =
            pinned_harn_env_or_skip("env_profile_write_persists_native_profile")
        else {
            return;
        };
        let project = temp_project("env-profile-write");
        std::fs::write(
            project.join("package.json"),
            r#"{"scripts":{"test":"vitest","dev":"vite"}}"#,
        )
        .expect("package json");
        std::fs::write(project.join("pnpm-lock.yaml"), "").expect("lockfile");
        let args = EnvArgs {
            action: "profile".to_string(),
            rest: vec!["--write".to_string(), "--json".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env profile");
        let profile_path = project.join(".burin/environment-profile.json");
        let written: Value =
            serde_json::from_str(&std::fs::read_to_string(profile_path).expect("profile"))
                .expect("json");

        assert_eq!(value, written);
        assert_eq!(written["schemaVersion"], json!(1));
        assert!(written["packageManagers"]
            .as_array()
            .expect("package managers")
            .contains(&json!("pnpm")));

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn env_profile_write_resolves_relative_root_under_project() {
        let Some(_pinned_harn) =
            pinned_harn_env_or_skip("env_profile_write_resolves_relative_root_under_project")
        else {
            return;
        };
        let project = temp_project("env-profile-root");
        let frontend = project.join("frontend");
        std::fs::create_dir_all(&frontend).expect("frontend");
        std::fs::write(
            frontend.join("package.json"),
            r#"{"scripts":{"start":"vite"}}"#,
        )
        .expect("package json");
        std::fs::write(frontend.join("package-lock.json"), "{}").expect("lockfile");
        let args = EnvArgs {
            action: "profile".to_string(),
            rest: vec![
                "--write".to_string(),
                "--root".to_string(),
                "frontend".to_string(),
            ],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env profile");

        assert!(frontend.join(".burin/environment-profile.json").exists());
        assert!(!project.join(".burin/environment-profile.json").exists());
        assert!(value["serviceCommands"]
            .as_array()
            .expect("service commands")
            .iter()
            .any(|command| command["command"] == json!("npm start")));

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn env_profile_root_requires_value() {
        let err = run_env(
            "/tmp",
            &EnvArgs {
                action: "profile".to_string(),
                rest: vec!["--root".to_string()],
            },
        )
        .expect_err("missing root");
        assert!(err.to_string().contains("[usage]"));
    }

    #[test]
    fn env_commands_lists_detected_profile_commands() {
        let Some(_pinned_harn) =
            pinned_harn_env_or_skip("env_commands_lists_detected_profile_commands")
        else {
            return;
        };
        let project = temp_project("env-commands-detected");
        std::fs::write(
            project.join("package.json"),
            r#"{"scripts":{"test":"vitest run","dev":"vite"}}"#,
        )
        .expect("package json");
        std::fs::write(project.join("pnpm-lock.yaml"), "").expect("lockfile");
        let args = EnvArgs {
            action: "commands".to_string(),
            rest: vec!["test".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env commands");

        assert_eq!(value["kind"], json!("env.commands"));
        assert_eq!(value["section"], json!("test"));
        assert!(value["commands"]
            .as_array()
            .expect("commands")
            .iter()
            .any(|command| command["id"] == json!("node-test-root")
                && command["tuiHint"] == json!("!pnpm test")));
        assert!(value["text"]
            .as_str()
            .expect("text")
            .contains("run: !pnpm test"));

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn env_commands_reads_saved_profile_before_detection() {
        let project = temp_project("env-commands-saved");
        std::fs::write(
            project.join("package.json"),
            r#"{"scripts":{"dev":"vite"}}"#,
        )
        .expect("package json");
        std::fs::write(project.join("package-lock.json"), "{}").expect("lockfile");
        let burin_dir = project.join(".burin");
        std::fs::create_dir_all(&burin_dir).expect("burin dir");
        std::fs::write(
            burin_dir.join("environment-profile.json"),
            r#"{
              "schemaVersion": 1,
              "serviceCommands": [
                {
                  "id": "custom-service",
                  "label": "Run custom stack",
                  "command": "make stack",
                  "workingDirectory": "ops"
                }
              ]
            }"#,
        )
        .expect("saved profile");
        let args = EnvArgs {
            action: "commands".to_string(),
            rest: vec!["--section=service".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env commands");

        assert_eq!(value["count"], json!(1));
        assert_eq!(value["commands"][0]["id"], json!("custom-service"));
        assert_eq!(
            value["commands"][0]["tuiHint"],
            json!("!cd ops && make stack")
        );
        assert!(!value["text"]
            .as_str()
            .expect("text")
            .contains("npm run dev"));

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn env_profile_doctor_reports_detected_profile_without_writing() {
        let Some(_pinned_harn) =
            pinned_harn_env_or_skip("env_profile_doctor_reports_detected_profile_without_writing")
        else {
            return;
        };
        let project = temp_project("env-profile-doctor");
        std::fs::write(
            project.join("package.json"),
            r#"{"scripts":{"test":"vitest run"}}"#,
        )
        .expect("package json");
        std::fs::write(project.join("pnpm-lock.yaml"), "").expect("lockfile");
        let args = EnvArgs {
            action: "profile".to_string(),
            rest: vec!["doctor".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env profile");

        assert_eq!(value["kind"], json!("env.profile.doctor"));
        assert_eq!(value["doctor"]["profileExists"], json!(false));
        assert_eq!(value["doctor"]["valid"], json!(true));
        assert!(value["text"]
            .as_str()
            .expect("text")
            .contains("Environment profile doctor"));
        assert!(!project.join(".burin/environment-profile.json").exists());

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn env_profile_doctor_resolves_relative_root() {
        let Some(_pinned_harn) =
            pinned_harn_env_or_skip("env_profile_doctor_resolves_relative_root")
        else {
            return;
        };
        let project = temp_project("env-profile-doctor-root");
        let frontend = project.join("frontend");
        std::fs::create_dir_all(&frontend).expect("frontend");
        std::fs::write(
            frontend.join("package.json"),
            r#"{"scripts":{"start":"vite"}}"#,
        )
        .expect("package json");
        std::fs::write(frontend.join("package-lock.json"), "{}").expect("lockfile");
        let args = EnvArgs {
            action: "profile".to_string(),
            rest: vec![
                "doctor".to_string(),
                "--root".to_string(),
                "frontend".to_string(),
            ],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env profile");

        assert_eq!(value["kind"], json!("env.profile.doctor"));
        assert!(value["doctor"]["profilePath"]
            .as_str()
            .is_some_and(|path| path.ends_with("frontend/.burin/environment-profile.json")));
        assert!(value["doctor"]["valid"].as_bool().unwrap_or(false));
        assert!(!frontend.join(".burin/environment-profile.json").exists());

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn env_profile_doctor_reports_invalid_saved_profile_without_erroring() {
        let Some(_pinned_harn) = pinned_harn_env_or_skip(
            "env_profile_doctor_reports_invalid_saved_profile_without_erroring",
        ) else {
            return;
        };
        let project = temp_project("env-profile-doctor-invalid");
        let burin_dir = project.join(".burin");
        std::fs::create_dir_all(&burin_dir).expect("burin dir");
        std::fs::write(
            burin_dir.join("environment-profile.json"),
            r#"{"schemaVersion":1,"serviceCommands":[{"command":"make stack"}]}"#,
        )
        .expect("saved profile");
        let args = EnvArgs {
            action: "profile".to_string(),
            rest: vec!["doctor".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env profile");

        assert_eq!(value["doctor"]["profileExists"], json!(true));
        assert_eq!(value["doctor"]["valid"], json!(false));
        assert!(value["doctor"]["issues"]
            .as_array()
            .expect("issues")
            .iter()
            .any(|issue| issue == "serviceCommands[0].id must be a non-empty string."));

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn env_commands_rejects_unknown_section() {
        let err = run_env(
            "/tmp",
            &EnvArgs {
                action: "commands".to_string(),
                rest: vec!["deploy".to_string()],
            },
        )
        .expect_err("unknown section");
        assert!(err.to_string().contains("[usage]"));
        assert!(err.to_string().contains("unknown env command section"));
    }

    #[test]
    fn env_lifecycle_show_is_served_natively() {
        let project = temp_project("env-lifecycle");
        std::fs::write(project.join("package.json"), "{}").expect("package json");
        std::fs::write(project.join("package-lock.json"), "{}").expect("lockfile");
        let args = EnvArgs {
            action: "lifecycle".to_string(),
            rest: vec!["show".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env lifecycle");

        assert_eq!(value["kind"], json!("env.lifecycle"));
        assert_eq!(value["action"], json!("show"));
        assert!(value["planPath"]
            .as_str()
            .is_some_and(|path| { path.ends_with(".burin/worktree-lifecycle.toml") }));
        let text = value["text"].as_str().expect("text");
        assert!(text.contains("Worktree lifecycle:"));
        assert!(text.contains("npm ci"));
        assert!(project.join(".burin/worktree-lifecycle.toml").exists());
    }

    #[test]
    fn env_lifecycle_doctor_is_structured_and_side_effect_free() {
        let project = temp_project("env-lifecycle-doctor");
        let args = EnvArgs {
            action: "lifecycle".to_string(),
            rest: vec!["doctor".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env lifecycle");

        assert_eq!(value["kind"], json!("env.lifecycle"));
        assert_eq!(value["action"], json!("doctor"));
        assert_eq!(value["doctor"]["planExists"], json!(false));
        assert!(value["text"]
            .as_str()
            .expect("text")
            .contains("Worktree lifecycle doctor"));
        assert!(!project.join(".burin/worktree-lifecycle.toml").exists());
    }

    #[test]
    fn env_sync_doctor_is_structured_and_side_effect_free() {
        let project = temp_project("env-sync-doctor");
        std::fs::write(
            project.join("package.json"),
            r#"{"scripts":{"test":"vitest run"}}"#,
        )
        .expect("package json");
        std::fs::write(project.join("pnpm-lock.yaml"), "").expect("lockfile");
        let args = EnvArgs {
            action: "sync".to_string(),
            rest: vec!["doctor".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env sync");

        assert_eq!(value["kind"], json!("env.sync"));
        assert_eq!(value["action"], json!("doctor"));
        assert_eq!(value["doctor"]["manifestExists"], json!(false));
        assert_eq!(value["doctor"]["valid"], json!(true));
        assert!(value["text"]
            .as_str()
            .expect("text")
            .contains("Worktree sync doctor"));
        assert!(!project.join(".worktreesync.toml").exists());
    }

    #[test]
    fn env_sync_show_leaves_the_inspected_project_untouched() {
        let project = temp_project("env-sync-show");
        std::fs::write(project.join("package.json"), "{}").expect("package json");
        std::fs::write(project.join("package-lock.json"), "{}").expect("lockfile");
        let args = EnvArgs {
            action: "sync".to_string(),
            rest: vec!["show".to_string()],
        };

        let value = run_env(project.to_str().expect("utf8 path"), &args).expect("env sync");

        assert_eq!(value["kind"], json!("env.sync"));
        assert_eq!(value["action"], json!("show"));
        assert!(value["manifestPath"]
            .as_str()
            .is_some_and(|path| path.ends_with(".worktreesync.toml")));
        assert!(value["text"]
            .as_str()
            .expect("text")
            .contains(".burin/worktree-lifecycle.toml"));
        assert_eq!(value["manifestExists"], json!(false));
        assert!(
            !project.join(".worktreesync.toml").exists(),
            "an inspect action must not write the manifest into the project"
        );
        assert!(
            !project.join(".burin").exists(),
            "an inspect action must not create .burin in the project"
        );
    }

    #[test]
    fn unwrap_envelope_returns_data_on_ok() {
        let stdout = r#"{"ok":true,"data":{"healthy":true},"error":null,"warnings":[]}"#;
        let data = unwrap_harn_envelope(stdout).expect("ok envelope");
        assert_eq!(data["healthy"], json!(true));
    }

    #[test]
    fn unwrap_envelope_errors_on_not_ok() {
        let stdout = r#"{"ok":false,"data":null,"error":{"message":"boom"},"warnings":[]}"#;
        let err = unwrap_harn_envelope(stdout).expect_err("not ok");
        assert!(err.to_string().contains("boom"));
    }

    #[test]
    fn unwrap_envelope_skips_leading_log_lines() {
        let stdout = "info: starting\n{\"ok\":true,\"data\":{\"x\":1}}\n";
        let data = unwrap_harn_envelope(stdout).expect("ok");
        assert_eq!(data["x"], json!(1));
    }

    #[test]
    fn preflight_semantic_status_comes_from_payload_or_text() {
        assert!(preflight_ok_from_payload(
            &json!({"ok": true}),
            "Preflight failed: ignored because structured ok wins"
        ));
        assert!(!preflight_ok_from_payload(
            &json!({"ok": false}),
            "Preflight: PASS"
        ));
        assert!(!preflight_ok_from_payload(
            &json!({
                "schemaVersion": 1,
                "ok": true,
                "data": "Preflight failed: missing task input.",
                "error": null,
                "warnings": []
            }),
            ""
        ));
        assert!(!preflight_ok_from_payload(
            &json!("Preflight failed: missing task input."),
            "Preflight failed: missing task input."
        ));
        assert!(preflight_ok_from_payload(
            &json!("Preflight: PASS\nUnified loop: enabled"),
            "Preflight: PASS\nUnified loop: enabled"
        ));
        assert!(!preflight_ok_from_payload(&Value::Null, ""));
    }

    #[test]
    fn sessions_list_empty_when_no_dir() {
        let value = run_sessions(
            "/nonexistent/project/root",
            &SessionsArgs {
                action: "list".into(),
                ..SessionsArgs::default()
            },
        )
        .expect("list");
        assert_eq!(value["sessions"], json!([]));
    }

    #[test]
    fn sessions_list_uses_canonical_store_and_ignores_legacy_files() {
        let root = temp_project("sessions-list");
        let conversations = root.join(".burin").join("conversations");
        std::fs::create_dir_all(&conversations).expect("conversations");
        std::fs::write(
            conversations.join("old.json"),
            json!({
                "id": "old",
                "title": "Old",
                "updatedAt": "2026-05-31T00:00:00.000Z"
            })
            .to_string(),
        )
        .expect("old snapshot");
        std::fs::write(
            conversations.join("new.ndjson"),
            json!({
                "type": "snapshot",
                "conversation": {
                    "id": "new",
                    "title": "New",
                    "updatedAt": "2026-06-01T00:00:00.000Z",
                    "messages": [{ "role": "user", "text": "hi" }]
                }
            })
            .to_string(),
        )
        .expect("new log");
        burin_tui_util::conversation_store::persist_interactive_session_open(
            &root.to_string_lossy(),
            &burin_tui_util::conversation_store::InteractiveConversationSeed {
                session_id: "canonical",
                parent_session_id: None,
                title: Some("Canonical"),
                provider: "fixture",
                model: "fixture",
                source: "test",
            },
        )
        .expect("canonical session");

        let value = run_sessions(
            &root.to_string_lossy(),
            &SessionsArgs {
                action: "list".into(),
                ..SessionsArgs::default()
            },
        )
        .expect("list");
        assert_eq!(value["sessions"].as_array().map(Vec::len), Some(1));
        assert_eq!(value["sessions"][0]["id"], json!("canonical"));
        assert_eq!(value["sessions"][0]["message_count"], json!(0));

        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn sessions_inspect_requires_target() {
        let err = run_sessions(
            "/tmp",
            &SessionsArgs {
                action: "inspect".into(),
                ..SessionsArgs::default()
            },
        )
        .expect_err("needs target");
        assert!(err.to_string().contains("[usage]"));
    }
}
