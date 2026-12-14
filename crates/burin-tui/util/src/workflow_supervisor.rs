//! Shared local workflow-supervisor command runner.
//!
//! A Rust port of `tui/src/headless/workflow-supervisor.ts` +
//! `tui/src/util/workflow-center.ts`. Harn remains the semantic owner of both
//! sub-trees exposed by this shared surface:
//!
//! - **supervisor**, where action is
//!   `list | status <id> | drain-dlq | replay <id> | catchup`.
//! - **crystallize**, which forwards project-local trace mining to
//!   `harn crystallize` and projects its versioned candidate bundle back into
//!   structured Burin output.
//!
//! The interactive `/inbox` command uses the same read model to render a
//! notification-oriented view of failed, dead-lettered, stranded, and completed
//! workflow events.
//!
//! Each action loads (or mutates) the local Harn orchestrator state by shelling
//! out to `harn orchestrator <verb> --json --config harn.toml --state-dir
//! .harn/orchestrator`, exactly as the TS `WorkflowCenter` did. There is no
//! pipeline wrapper here — these are native `harn orchestrator` subcommands that
//! print raw JSON to stdout.
//!
//! Output parity: the TS surface emitted NDJSON `result`/`error` envelopes; we
//! return the inner payload value directly. A missing `supervisor` token, a
//! missing harn.toml/binary, or a missing id all map to a `[usage]`-tagged
//! error so headless and interactive callers surface the same failure.

use std::path::Path;

use anyhow::{anyhow, Context, Result};
use clap::{CommandFactory, Parser, Subcommand};
use serde_json::{json, Value};

use crate::harn_driver::{find_harn_binary, usage_err};
use crate::paths::prepare_harn_state_dir;

mod crystallize;
use crystallize::run_crystallize;
mod inbox_notice;
pub use inbox_notice::render_inbox_notice;

const ORCHESTRATOR_STATE_DIR: &str = ".harn/orchestrator";

/// Shared `workflow` entry point. The first token chooses the Harn-owned
/// `supervisor` or `crystallize` subtree.
pub fn run_workflow_command(project_root: &str, args: &[String]) -> Result<Value> {
    match args.first().map(String::as_str) {
        Some("supervisor") => run_supervisor(project_root, &args[1..]),
        Some("crystallize") => run_crystallize(project_root, &args[1..]),
        _ => Err(usage_err(&format!(
            "Unknown workflow subcommand. Use \"workflow supervisor <action>\" or \
             \"workflow crystallize <harn crystallize args>\". (received: {})",
            args.first().map(String::as_str).unwrap_or("<none>")
        ))),
    }
}

/// Interactive `/workflows` shortcut. It is the workflow-center view of the
/// same supervisor tree, so `/workflows list` maps to
/// `workflow supervisor list` and `/workflows` defaults to that list action.
pub fn run_workflows_command(project_root: &str, args: &[String]) -> Result<Value> {
    let forwarded = if args.is_empty() {
        vec!["list".to_string()]
    } else {
        args.to_vec()
    };
    run_supervisor(project_root, &forwarded)
}

/// Interactive `/inbox` entry point. It intentionally remains read-only: replay
/// and recovery still go through the explicit `/workflow supervisor ...`
/// commands that carry the operator action in argv.
pub fn run_inbox_command(project_root: &str, args: &[String]) -> Result<Value> {
    if args.len() > 1 {
        return Err(usage_err("Usage: inbox [list]"));
    }
    match args.first().map(String::as_str) {
        None | Some("list") => {}
        Some("--help") | Some("-h") | Some("help") => {
            return Ok(json!({
                "usage": "inbox [list]",
            }));
        }
        Some(other) => {
            return Err(usage_err(&format!(
                "Unknown inbox subcommand \"{other}\". Usage: inbox [list]",
            )));
        }
    }

    let target = resolve_orchestrator_target(project_root)?;
    let state = load_supervisor_state(&target)?;
    let items = inbox_items(&state);
    Ok(json!({
        "action": "inbox",
        "summary": inbox_summary(&items),
        "items": items,
    }))
}

/// Render a workflow-supervisor payload for interactive notices. Headless keeps
/// the structured JSON; the TUI uses this compact summary for scanability.
pub fn render_workflow_notice(value: &Value) -> String {
    if let Some(usage) = value.get("usage").and_then(Value::as_str) {
        return usage.to_string();
    }
    match value.get("action").and_then(Value::as_str) {
        Some("list") => render_list_notice(value),
        Some("status") => render_status_notice(value),
        Some("drain-dlq") => render_drain_notice(value),
        Some("replay") => render_replay_notice(value),
        Some("catchup") => render_catchup_notice(value),
        Some("crystallize") => render_crystallize_notice(value),
        _ => value.to_string(),
    }
}

fn render_crystallize_notice(value: &Value) -> String {
    if let Some(usage) = value.get("usage").and_then(Value::as_str) {
        return usage.to_string();
    }
    let bundle = value
        .get("bundle_dir")
        .and_then(Value::as_str)
        .unwrap_or("(standalone artifacts)");
    let candidate = value
        .pointer("/manifest/candidate_id")
        .and_then(Value::as_str)
        .unwrap_or("unbundled");
    let status = value
        .pointer("/manifest/promotion/criteria/status")
        .and_then(Value::as_str)
        .unwrap_or("review_required");
    localized_format!(
        "Crystallization candidate {candidate}: {status}, {bundle}",
        bundle = bundle,
        candidate = candidate,
        status = status
    )
}

fn run_supervisor(project_root: &str, args: &[String]) -> Result<Value> {
    match parse_supervisor_command(args)? {
        SupervisorAction::Help => Ok(json!({
            "usage": supervisor_command().render_long_help().to_string(),
            "actions": supervisor_command().get_subcommands().filter(|command| command.get_name() != "help")
                .map(|command| json!({ "name": command.get_name() })).collect::<Vec<_>>(),
        })),
        SupervisorAction::List => run_list(project_root),
        SupervisorAction::Status { id } => run_status(project_root, Some(&id)),
        SupervisorAction::DrainDlq { force, discard } => {
            run_drain_dlq(project_root, force, discard)
        }
        SupervisorAction::Replay { id } => run_replay(project_root, Some(&id)),
        SupervisorAction::Catchup { apply } => run_catchup(project_root, apply),
    }
}

fn render_list_notice(value: &Value) -> String {
    let state = value.get("state").unwrap_or(&Value::Null);
    let summary = state.get("summary").unwrap_or(&Value::Null);
    let scheduled = summary
        .get("scheduled")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let active = summary.get("active").and_then(Value::as_i64).unwrap_or(0);
    let blocked = summary.get("blocked").and_then(Value::as_i64).unwrap_or(0);
    let recent_runs = summary
        .get("recent_runs")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let bindings = state
        .get("bindings")
        .and_then(Value::as_array)
        .map(Vec::len)
        .unwrap_or(0);
    let dlq = state
        .get("dlq_entries")
        .and_then(Value::as_array)
        .map(Vec::len)
        .unwrap_or(0);
    let stranded = state
        .get("stranded")
        .and_then(Value::as_array)
        .map(Vec::len)
        .unwrap_or(0);
    let mut lines = vec![localized_format!("Workflow supervisor: {scheduled} scheduled, {active} active, {blocked} blocked, {recent_runs} recent run(s).\nBindings: {bindings}, DLQ: {dlq}, stranded: {stranded}", active = active, bindings = bindings, blocked = blocked, dlq = dlq, recent_runs = recent_runs, scheduled = scheduled, stranded = stranded)];
    let placement_lines = placement_notice_lines(state, 5);
    if !placement_lines.is_empty() {
        lines.push(crate::localization::translate("Placement:").to_string());
        lines.extend(placement_lines);
    }
    lines.join("\n")
}

fn render_status_notice(value: &Value) -> String {
    let id = value
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("<unknown>");
    let mut lines = vec![localized_format!(
        "Workflow supervisor entry: {id}",
        id = id
    )];
    for (label, key) in [
        ("binding", "binding"),
        ("run", "run"),
        ("DLQ", "dlq_entry"),
        ("stranded", "stranded_envelope"),
    ] {
        if let Some(object) = value.get(key).and_then(Value::as_object) {
            if object.is_empty() {
                continue;
            }
            let detail = object
                .get("state")
                .or_else(|| object.get("status"))
                .or_else(|| object.get("kind"))
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("present"));
            lines.push(format!("- {label}: {detail}"));
            if let Some(placement) = placement_summary(&Value::Object(object.clone())) {
                lines.push(localized_format!(
                    "  placement: {placement}",
                    placement = placement
                ));
            }
        }
    }
    lines.join("\n")
}

fn render_drain_notice(value: &Value) -> String {
    let mode = value
        .get("mode")
        .and_then(Value::as_str)
        .unwrap_or("replay");
    let drained = value.get("drained").and_then(Value::as_i64).unwrap_or(0);
    let failures = value
        .get("failures")
        .and_then(Value::as_array)
        .map(Vec::len)
        .unwrap_or(0);
    localized_format!(
        "Workflow DLQ {mode}: drained {drained}, failures {failures}.",
        drained = drained,
        failures = failures,
        mode = mode
    )
}

fn render_replay_notice(value: &Value) -> String {
    let id = value
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("<unknown>");
    localized_format!("Workflow DLQ replay requested for {id}.", id = id)
}

fn render_catchup_notice(value: &Value) -> String {
    let mode = value
        .get("mode")
        .and_then(Value::as_str)
        .unwrap_or("dry-run");
    localized_format!("Workflow catchup completed in {mode} mode.", mode = mode)
}

#[derive(Debug, Parser)]
#[command(name = "workflow supervisor", disable_help_subcommand = true)]
struct SupervisorArgs {
    #[command(subcommand)]
    action: Option<SupervisorAction>,
}

/// The shared adapter's argument owner. Headless help projects this same tree.
pub fn supervisor_command() -> clap::Command {
    SupervisorArgs::command().name("supervisor")
}

#[derive(Debug, PartialEq, Eq, Subcommand)]
enum SupervisorAction {
    /// Show supervisor usage.
    Help,
    /// List local workflow state.
    List,
    /// Inspect one run or binding.
    Status { id: String },
    /// Replay or discard dead-lettered events.
    DrainDlq {
        #[arg(long, short = 'f')]
        force: bool,
        #[arg(long)]
        discard: bool,
    },
    /// Replay one event.
    Replay { id: String },
    /// Preview stranded events, or apply their recovery.
    Catchup {
        #[arg(long, alias = "replay")]
        apply: bool,
    },
}

fn parse_supervisor_command(raw_args: &[String]) -> Result<SupervisorAction> {
    if matches!(raw_args, [help] if help == "--help" || help == "-h") {
        return Ok(SupervisorAction::Help);
    }
    SupervisorArgs::try_parse_from(
        std::iter::once("workflow supervisor").chain(raw_args.iter().map(String::as_str)),
    )
    .map(|parsed| parsed.action.unwrap_or(SupervisorAction::Help))
    .map_err(|error| usage_err(&error.to_string()))
}

// ---- orchestrator target resolution ----------------------------------------

struct OrchestratorTarget {
    binary: crate::harn_driver::HarnBinary,
    common: Vec<String>,
    project_root: String,
}

/// Mirror `resolveOrchestratorTarget`: requires a `harn.toml` in the workspace
/// and a resolvable harn binary; returns the shared `--config/--state-dir` args.
fn resolve_orchestrator_target(project_root: &str) -> Result<OrchestratorTarget> {
    if !Path::new(project_root).join("harn.toml").exists() {
        return Err(usage_err(
            "Workflow Center unavailable: no harn.toml found in this workspace.",
        ));
    }
    let binary = find_harn_binary(project_root)
        .ok_or_else(|| usage_err("Workflow Center unavailable: no Harn binary found."))?;
    Ok(OrchestratorTarget {
        binary,
        common: vec![
            "--config".to_string(),
            "harn.toml".to_string(),
            "--state-dir".to_string(),
            ORCHESTRATOR_STATE_DIR.to_string(),
        ],
        project_root: project_root.to_string(),
    })
}

/// Run a `harn orchestrator ...` command with the shared `--config/--state-dir`
/// flags appended after `base_args`, returning `(stdout, stderr)`. This matches
/// the TS arg order for `inspect` / `dlq` / `recover` (`[...verb, ...common]`).
fn run_orchestrator(target: &OrchestratorTarget, base_args: &[&str]) -> Result<(String, String)> {
    let mut args: Vec<String> = base_args.iter().map(|s| s.to_string()).collect();
    args.extend(target.common.iter().cloned());
    run_orchestrator_raw(target, &args)
}

/// Run `harn <args>` verbatim (args already fully assembled, including the
/// shared flags in their exact position). Used by the `queue` read, where the
/// TS surface places the common flags *before* the `ls --json` tail.
fn run_orchestrator_raw(target: &OrchestratorTarget, args: &[String]) -> Result<(String, String)> {
    let output = crate::harn_driver::run_harn_child(
        target
            .binary
            .command()
            .args(args)
            .current_dir(&target.project_root)
            .env("HARN_PROJECT_ROOT", &target.project_root)
            .env(
                "HARN_STATE_DIR",
                prepare_harn_state_dir(&target.project_root),
            )
            .env("TERM", "dumb"),
        None,
    )
    .with_context(|| format!("spawn {} {}", target.binary.display(), args.join(" ")))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(anyhow!(
            "Workflow Center command failed ({}): {}",
            args.join(" "),
            if stderr.trim().is_empty() {
                "(no output)"
            } else {
                stderr.trim()
            }
        ));
    }
    Ok((
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    ))
}

/// Run a `harn orchestrator ...` command and parse stdout as JSON (default to
/// `{}` for empty output, mirroring `runJSON`'s `|| "{}"`).
fn run_orchestrator_json(target: &OrchestratorTarget, base_args: &[&str]) -> Result<Value> {
    let (stdout, _stderr) = run_orchestrator(target, base_args)?;
    parse_orchestrator_json(&stdout, &base_args.join(" "))
}

/// Parse orchestrator stdout as JSON, defaulting empty output to `{}`
/// (mirroring `runJSON`'s `JSON.parse(result.stdout || "{}")`).
fn parse_orchestrator_json(stdout: &str, label: &str) -> Result<Value> {
    let trimmed = stdout.trim();
    if trimmed.is_empty() {
        return Ok(json!({}));
    }
    serde_json::from_str(trimmed).with_context(|| format!("parse orchestrator JSON ({label})"))
}

// ---- state aggregation ------------------------------------------------------

/// The aggregated supervisor state, mirroring `WorkflowSupervisorState`.
struct SupervisorState {
    bindings: Vec<Value>,
    runs: Vec<Value>,
    dlq_entries: Vec<Value>,
    stranded: Vec<Value>,
    worker_queues: Vec<Value>,
}

/// Port of `loadWorkflowSupervisorState`: fan out the three orchestrator reads
/// and fold them into the supervisor state.
fn load_supervisor_state(target: &OrchestratorTarget) -> Result<SupervisorState> {
    let inspect = run_orchestrator_json(target, &["orchestrator", "inspect", "--json"])?;
    let dlq = run_orchestrator_json(target, &["orchestrator", "dlq", "--json", "--list"])?;
    // The TS surface assembled the queue read as
    // `["orchestrator", "queue", ...common, "ls", "--json"]` — common flags
    // ahead of the `ls` tail — so build the args explicitly here.
    let mut queue_args = vec!["orchestrator".to_string(), "queue".to_string()];
    queue_args.extend(target.common.iter().cloned());
    queue_args.push("ls".to_string());
    queue_args.push("--json".to_string());
    let (queue_stdout, _) = run_orchestrator_raw(target, &queue_args)?;
    let queue: Value = parse_orchestrator_json(&queue_stdout, "queue ls")?;

    let bindings = array_field(&inspect, "bindings")
        .filter(|b| !b.is_empty())
        .or_else(|| array_field(&inspect, "triggers"))
        .unwrap_or_default();
    let runs = array_field(&inspect, "recent_dispatches").unwrap_or_default();
    let dlq_entries = array_field(&dlq, "entries").unwrap_or_default();
    let stranded = queue
        .get("dispatcher")
        .and_then(|d| d.get("stranded_envelopes"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let worker_queues = array_field(&queue, "worker_queues").unwrap_or_default();

    Ok(SupervisorState {
        bindings,
        runs,
        dlq_entries,
        stranded,
        worker_queues,
    })
}

fn array_field(value: &Value, key: &str) -> Option<Vec<Value>> {
    value.get(key).and_then(Value::as_array).cloned()
}

fn summary_payload(state: &SupervisorState) -> Value {
    let active = state
        .bindings
        .iter()
        .filter(|b| binding_metric(b, "in_flight") > 0)
        .count();
    let blocked = state
        .bindings
        .iter()
        .filter(|b| binding_metric(b, "dlq") > 0)
        .count()
        + state.dlq_entries.len()
        + state.stranded.len();
    let scheduled = state
        .bindings
        .iter()
        .filter(|b| b.get("state").and_then(Value::as_str) == Some("active"))
        .count();
    json!({
        "scheduled": scheduled,
        "active": active,
        "blocked": blocked,
        "recent_runs": state.runs.len(),
    })
}

fn binding_metric(binding: &Value, key: &str) -> i64 {
    binding
        .get("metrics")
        .and_then(|m| m.get(key))
        .and_then(Value::as_i64)
        .unwrap_or(0)
}

// ---- payload normalizers (parity with workflow-supervisor.ts) --------------

fn state_to_payload(state: &SupervisorState) -> Value {
    json!({
        "summary": summary_payload(state),
        "bindings": state.bindings.iter().map(binding_to_payload).collect::<Vec<_>>(),
        "runs": state.runs.iter().map(run_to_payload).collect::<Vec<_>>(),
        "dlq_entries": state.dlq_entries.iter().map(dlq_to_payload).collect::<Vec<_>>(),
        "stranded": state.stranded.iter().map(stranded_to_payload).collect::<Vec<_>>(),
        "worker_queues": state.worker_queues.iter().map(worker_queue_to_payload).collect::<Vec<_>>(),
    })
}

fn inbox_items(state: &SupervisorState) -> Vec<Value> {
    let mut items: Vec<Value> = Vec::new();
    items.extend(state.dlq_entries.iter().map(dlq_to_inbox_item));
    items.extend(state.stranded.iter().map(stranded_to_inbox_item));
    items.extend(state.runs.iter().filter_map(run_to_inbox_item));
    items
}

fn inbox_summary(items: &[Value]) -> Value {
    json!({
        "total": items.len(),
        "failed": count_items(items, "failed"),
        "dlq": count_items(items, "dlq"),
        "catchup": count_items(items, "catchup"),
        "completed": count_items(items, "completed"),
    })
}

fn count_items(items: &[Value], kind: &str) -> usize {
    items
        .iter()
        .filter(|item| item.get("kind").and_then(Value::as_str) == Some(kind))
        .count()
}

fn run_to_inbox_item(run: &Value) -> Option<Value> {
    let status = string_field(run, "status")
        .or_else(|| string_field(run, "kind").map(|kind| kind.replacen("dispatch_", "", 1)))
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    let kind = if matches!(
        status.as_str(),
        "succeeded" | "success" | "ok" | "completed" | "dispatched"
    ) {
        "completed"
    } else if matches!(
        status.as_str(),
        "failed" | "error" | "timeout" | "timed_out" | "cancelled" | "canceled"
    ) {
        "failed"
    } else {
        return None;
    };
    let event_id = string_field(run, "event_id").unwrap_or_else(|| "unknown-event".to_string());
    let trigger_id =
        string_field(run, "trigger_id").unwrap_or_else(|| "unknown-trigger".to_string());
    let detail = string_field(run, "error");
    Some(json!({
        "id": event_id,
        "kind": kind,
        "title": if kind == "completed" {
            format!("Workflow completed: {trigger_id}")
        } else {
            format!("Workflow failed: {trigger_id}")
        },
        "detail": detail.unwrap_or_default(),
        "trigger_id": trigger_id,
        "event_id": event_id,
    }))
}

fn dlq_to_inbox_item(entry: &Value) -> Value {
    let id = string_field(entry, "id")
        .or_else(|| string_field(entry, "event_id"))
        .unwrap_or_else(|| "unknown-dlq-entry".to_string());
    let trigger_id = string_field(entry, "binding_id")
        .or_else(|| string_field(entry, "trigger_id"))
        .unwrap_or_else(|| "unknown-trigger".to_string());
    json!({
        "id": id,
        "kind": "dlq",
        "title": format!("Workflow event dead-lettered: {trigger_id}"),
        "detail": string_field(entry, "error").unwrap_or_default(),
        "trigger_id": trigger_id,
        "event_id": string_field(entry, "event_id").unwrap_or_default(),
    })
}

fn stranded_to_inbox_item(envelope: &Value) -> Value {
    let event_id =
        string_field(envelope, "event_id").unwrap_or_else(|| "unknown-event".to_string());
    let trigger_id = string_field(envelope, "trigger_id")
        .or_else(|| string_field(envelope, "provider"))
        .unwrap_or_else(|| "unknown-trigger".to_string());
    let received = string_field(envelope, "received_at")
        .map(|value| format!("Received {value}."))
        .unwrap_or_default();
    json!({
        "id": event_id,
        "kind": "catchup",
        "title": format!("Missed workflow trigger: {trigger_id}"),
        "detail": received,
        "trigger_id": trigger_id,
        "event_id": event_id,
    })
}

fn string_field(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .filter(|text| !text.trim().is_empty())
        .map(ToOwned::to_owned)
}

fn binding_to_payload(binding: &Value) -> Value {
    let metrics = binding.get("metrics").filter(|m| m.is_object()).map(|m| {
        json!({
            "received": num_or_zero(m, "received"),
            "dispatched": num_or_zero(m, "dispatched"),
            "failed": num_or_zero(m, "failed"),
            "dlq": num_or_zero(m, "dlq"),
            "in_flight": num_or_zero(m, "in_flight"),
            "last_received_ms": m.get("last_received_ms").cloned().unwrap_or(Value::Null),
        })
    });
    json!({
        "id": str_or_null(binding, "id"),
        "provider": str_or_null(binding, "provider"),
        "kind": str_or_null(binding, "kind"),
        "state": str_or_null(binding, "state"),
        "handler_kind": str_or_null(binding, "handler_kind"),
        "metrics": metrics.unwrap_or(Value::Null),
        "placement": placement_or_null(binding),
    })
}

fn run_to_payload(run: &Value) -> Value {
    json!({
        "event_id": str_or_null(run, "event_id"),
        "trigger_id": str_or_null(run, "trigger_id"),
        "status": str_or_null(run, "status"),
        "kind": str_or_null(run, "kind"),
        "attempt": run.get("attempt").cloned().unwrap_or(Value::Null),
        "replay_of_event_id": str_or_null(run, "replay_of_event_id"),
        "error": str_or_null(run, "error"),
        "placement": placement_or_null(run),
    })
}

fn dlq_to_payload(entry: &Value) -> Value {
    json!({
        "id": str_or_null(entry, "id"),
        "event_id": str_or_null(entry, "event_id"),
        "binding_id": str_or_null(entry, "binding_id"),
        "provider": str_or_null(entry, "provider"),
        "kind": str_or_null(entry, "kind"),
        "state": str_or_null(entry, "state"),
        "error": str_or_null(entry, "error"),
    })
}

fn stranded_to_payload(envelope: &Value) -> Value {
    json!({
        "event_id": str_or_null(envelope, "event_id"),
        "trigger_id": str_or_null(envelope, "trigger_id"),
        "provider": str_or_null(envelope, "provider"),
        "kind": str_or_null(envelope, "kind"),
        "received_at": str_or_null(envelope, "received_at"),
    })
}

fn worker_queue_to_payload(queue: &Value) -> Value {
    json!({
        "queue": str_or_null(queue, "queue"),
        "ready": num_or_zero(queue, "ready"),
        "in_flight": num_or_zero(queue, "in_flight"),
        "placement": placement_or_null(queue),
    })
}

fn placement_or_null(value: &Value) -> Value {
    value
        .get("placement")
        .filter(|placement| {
            placement
                .as_object()
                .map(|object| !object.is_empty())
                .unwrap_or(false)
        })
        .cloned()
        .unwrap_or(Value::Null)
}

fn placement_notice_lines(state: &Value, limit: usize) -> Vec<String> {
    let mut entries = Vec::new();
    for (collection, label, id_key) in [
        ("bindings", "binding", "id"),
        ("runs", "run", "event_id"),
        ("worker_queues", "queue", "queue"),
    ] {
        let Some(items) = state.get(collection).and_then(Value::as_array) else {
            continue;
        };
        for item in items {
            let Some(summary) = placement_summary(item) else {
                continue;
            };
            let id = item.get(id_key).and_then(Value::as_str).unwrap_or("-");
            entries.push(format!("- {label} {id}: {summary}"));
        }
    }

    let total = entries.len();
    let mut lines = entries.into_iter().take(limit).collect::<Vec<_>>();
    if total > limit {
        lines.push(localized_format!(
            "... {} more placement descriptor(s).",
            total - limit
        ));
    }
    lines
}

fn placement_summary(value: &Value) -> Option<String> {
    let placement = value.get("placement")?.as_object()?;
    let known = ["loop", "verify", "build", "inference"];
    let mut parts = Vec::new();
    for key in known {
        if let Some(target) = placement.get(key).and_then(Value::as_str) {
            parts.push(format!("{key}={target}"));
        }
    }

    let mut extra_parts = placement
        .iter()
        .filter(|(key, _)| !known.contains(&key.as_str()))
        .filter_map(|(key, value)| value.as_str().map(|target| format!("{key}={target}")))
        .collect::<Vec<_>>();
    extra_parts.sort();
    parts.extend(extra_parts);

    if parts.is_empty() {
        None
    } else {
        Some(parts.join(", "))
    }
}

fn str_or_null(value: &Value, key: &str) -> Value {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(|s| json!(s))
        .unwrap_or(Value::Null)
}

fn num_or_zero(value: &Value, key: &str) -> i64 {
    value.get(key).and_then(Value::as_i64).unwrap_or(0)
}

// ---- actions ----------------------------------------------------------------

fn run_list(project_root: &str) -> Result<Value> {
    let target = resolve_orchestrator_target(project_root)?;
    let state = load_supervisor_state(&target)?;
    Ok(json!({
        "action": "list",
        "state": state_to_payload(&state),
    }))
}

fn run_status(project_root: &str, raw_id: Option<&String>) -> Result<Value> {
    let id = raw_id.map(|s| s.trim()).filter(|s| !s.is_empty());
    let Some(id) = id else {
        return Err(usage_err(
            "Missing run/binding id. Usage: workflow supervisor status <id>",
        ));
    };
    let target = resolve_orchestrator_target(project_root)?;
    let state = load_supervisor_state(&target)?;

    let binding = state
        .bindings
        .iter()
        .find(|b| b.get("id").and_then(Value::as_str) == Some(id));
    let run = state
        .runs
        .iter()
        .find(|r| r.get("event_id").and_then(Value::as_str) == Some(id));
    let dlq = state.dlq_entries.iter().find(|e| {
        e.get("id").and_then(Value::as_str) == Some(id)
            || e.get("event_id").and_then(Value::as_str) == Some(id)
    });
    let stranded = state
        .stranded
        .iter()
        .find(|s| s.get("event_id").and_then(Value::as_str) == Some(id));

    if binding.is_none() && run.is_none() && dlq.is_none() && stranded.is_none() {
        return Err(usage_err(&format!(
            "No supervisor entry found for id \"{id}\"."
        )));
    }

    Ok(json!({
        "action": "status",
        "id": id,
        "binding": binding.map(binding_to_payload).unwrap_or(Value::Null),
        "run": run.map(run_to_payload).unwrap_or(Value::Null),
        "dlq_entry": dlq.map(dlq_to_payload).unwrap_or(Value::Null),
        "stranded_envelope": stranded.map(stranded_to_payload).unwrap_or(Value::Null),
    }))
}

fn run_drain_dlq(project_root: &str, force: bool, discard: bool) -> Result<Value> {
    let mode = if discard { "discard" } else { "replay" };
    let target = resolve_orchestrator_target(project_root)?;
    let state = load_supervisor_state(&target)?;
    let entries = &state.dlq_entries;
    if entries.is_empty() {
        return Ok(json!({
            "action": "drain-dlq",
            "drained": 0,
            "mode": mode,
            "entries": [],
            "failures": [],
        }));
    }
    if !force {
        return Err(usage_err(&format!(
            "Refusing to {mode} {} DLQ entry/entries without --force.",
            entries.len()
        )));
    }
    let mut drained: Vec<Value> = Vec::new();
    let mut failures: Vec<Value> = Vec::new();
    for entry in entries {
        let Some(id) = entry.get("id").and_then(Value::as_str) else {
            failures
                .push(json!({ "entry": dlq_to_payload(entry), "error": "DLQ entry has no id." }));
            continue;
        };
        let verb = if discard { "--discard" } else { "--replay" };
        match run_orchestrator(&target, &["orchestrator", "dlq", "--json", verb, id]) {
            Ok((stdout, _)) => {
                drained.push(json!({ "id": id, "mode": mode, "raw": stdout.trim() }));
            }
            Err(error) => {
                failures.push(json!({ "id": id, "error": error.to_string() }));
            }
        }
    }
    let mut payload = json!({
        "action": "drain-dlq",
        "mode": mode,
        "drained": drained.len(),
        "entries": drained,
        "failures": failures.clone(),
    });
    // The TS surface returns exit 1 if any failure; tag the value so callers can
    // observe partial failure (the runner exit-code mapping is by sentinel, and
    // there is no non-fatal exit-1 path here, so surface it as a field).
    if !failures.is_empty() {
        if let Some(obj) = payload.as_object_mut() {
            obj.insert("ok".to_string(), json!(false));
        }
    }
    Ok(payload)
}

fn run_replay(project_root: &str, raw_id: Option<&String>) -> Result<Value> {
    let id = raw_id.map(|s| s.trim()).filter(|s| !s.is_empty());
    let Some(id) = id else {
        return Err(usage_err(
            "Missing DLQ entry id. Usage: workflow supervisor replay <id>",
        ));
    };
    let target = resolve_orchestrator_target(project_root)?;
    let (stdout, _) =
        run_orchestrator(&target, &["orchestrator", "dlq", "--json", "--replay", id])?;
    Ok(json!({
        "action": "replay",
        "id": id,
        "raw": stdout.trim(),
    }))
}

fn run_catchup(project_root: &str, apply: bool) -> Result<Value> {
    let target = resolve_orchestrator_target(project_root)?;
    // `recoverStrandedEnvelopes`: --envelope-age 0s --json, then --dry-run or --yes.
    let mut args: Vec<&str> = vec!["orchestrator", "recover", "--envelope-age", "0s", "--json"];
    if apply {
        args.push("--yes");
    } else {
        args.push("--dry-run");
    }
    let (stdout, _) = run_orchestrator(&target, &args)?;
    Ok(json!({
        "action": "catchup",
        "mode": if apply { "apply" } else { "dry-run" },
        "raw": stdout.trim(),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(raw: &[&str]) -> Vec<String> {
        raw.iter().map(|arg| arg.to_string()).collect()
    }

    #[test]
    fn unknown_workflow_subtree_is_usage_error() {
        let err = run_workflow_command("/tmp", &args(&["list"])).expect_err("usage");
        assert!(err.to_string().contains("[usage]"));
        assert!(err.to_string().contains("supervisor"));
        assert!(err.to_string().contains("crystallize"));
    }

    #[test]
    fn missing_token_is_usage_error() {
        let err = run_workflow_command("/tmp", &[]).expect_err("usage");
        assert!(err.to_string().contains("[usage]"));
    }

    #[test]
    fn supervisor_help_lists_actions() {
        let value = run_workflow_command("/tmp", &args(&["supervisor"])).expect("help");
        let actions = value["actions"].as_array().expect("actions array");
        assert_eq!(
            actions.len(),
            supervisor_command()
                .get_subcommands()
                .filter(|command| command.get_name() != "help")
                .count()
        );
        assert!(value["usage"].as_str().unwrap().contains("drain-dlq"));
    }

    #[test]
    fn crystallize_notice_projects_candidate_and_gate_status() {
        let notice = render_workflow_notice(&json!({
            "action": "crystallize",
            "bundle_dir": ".burin/crystallization/internal-api",
            "manifest": {
                "candidate_id": "candidate_internal_api",
                "promotion": {"criteria": {"status": "ready"}},
            },
        }));
        assert!(notice.contains("candidate_internal_api"));
        assert!(notice.contains("ready"));
        assert!(notice.contains(".burin/crystallization/internal-api"));
    }

    #[test]
    fn workflows_shortcut_defaults_to_supervisor_list() {
        let err = run_workflows_command("/tmp", &[]).expect_err("unavailable");
        assert!(err.to_string().contains("no harn.toml"));
    }

    #[test]
    fn parse_separates_positional_and_flags() {
        let parsed = parse_supervisor_command(&[
            "drain-dlq".to_string(),
            "--force".to_string(),
            "--discard".to_string(),
        ])
        .expect("typed drain action");
        assert_eq!(
            parsed,
            SupervisorAction::DrainDlq {
                force: true,
                discard: true
            }
        );
    }

    #[test]
    fn unknown_action_and_unknown_flags_are_usage_errors() {
        for words in [["bogus", "--json"], ["list", "--bogus"]] {
            let error = parse_supervisor_command(&args(&words)).expect_err("typed refusal");
            assert!(error.to_string().contains("[usage]"));
        }
    }

    #[test]
    fn status_without_id_is_usage_error() {
        let err =
            run_workflow_command("/tmp", &args(&["supervisor", "status"])).expect_err("usage");
        assert!(err.to_string().contains("<ID>"));
    }

    #[test]
    fn replay_without_id_is_usage_error() {
        let err =
            run_workflow_command("/tmp", &args(&["supervisor", "replay"])).expect_err("usage");
        assert!(err.to_string().contains("<ID>"));
    }

    #[test]
    fn missing_harn_toml_is_usage_error() {
        let err =
            run_workflow_command("/tmp", &args(&["supervisor", "list"])).expect_err("unavailable");
        assert!(err.to_string().contains("no harn.toml"));
    }

    #[test]
    fn summary_counts_blocked_and_active() {
        let state = SupervisorState {
            bindings: vec![
                json!({ "state": "active", "metrics": { "in_flight": 2, "dlq": 0 } }),
                json!({ "state": "idle", "metrics": { "in_flight": 0, "dlq": 3 } }),
            ],
            runs: vec![json!({ "event_id": "r1" })],
            dlq_entries: vec![json!({ "id": "d1" })],
            stranded: vec![],
            worker_queues: vec![],
        };
        let summary = summary_payload(&state);
        assert_eq!(summary["active"], json!(1));
        assert_eq!(summary["scheduled"], json!(1));
        // 1 binding w/ dlq>0 + 1 dlq entry + 0 stranded = 2.
        assert_eq!(summary["blocked"], json!(2));
        assert_eq!(summary["recent_runs"], json!(1));
    }

    #[test]
    fn inbox_items_project_actionable_workflow_state() {
        let state = SupervisorState {
            bindings: vec![],
            runs: vec![
                json!({ "event_id": "ok-1", "trigger_id": "nightly", "status": "ok" }),
                json!({
                    "event_id": "fail-1",
                    "trigger_id": "review",
                    "kind": "dispatch_failed",
                    "error": "approval timed out",
                }),
                json!({ "event_id": "running-1", "trigger_id": "deploy", "status": "running" }),
            ],
            dlq_entries: vec![json!({
                "id": "dlq-1",
                "event_id": "evt-dlq",
                "binding_id": "github-pr",
                "error": "rate limited",
            })],
            stranded: vec![json!({
                "event_id": "evt-stranded",
                "trigger_id": "slack-review",
                "received_at": "2026-06-01T12:00:00Z",
            })],
            worker_queues: vec![],
        };

        let items = inbox_items(&state);
        let summary = inbox_summary(&items);

        assert_eq!(summary["total"], json!(4));
        assert_eq!(summary["completed"], json!(1));
        assert_eq!(summary["failed"], json!(1));
        assert_eq!(summary["dlq"], json!(1));
        assert_eq!(summary["catchup"], json!(1));
        assert!(!items.iter().any(|item| item["id"] == json!("running-1")));
    }

    #[test]
    fn payload_normalizers_preserve_placement_descriptors() {
        let placement = json!({
            "loop": "customer-node:acme",
            "verify": "cloud:fly",
            "inference": "cloud:fireworks",
        });

        let binding = binding_to_payload(&json!({
            "id": "binding-1",
            "placement": placement.clone(),
        }));
        let run = run_to_payload(&json!({
            "event_id": "run-1",
            "placement": placement.clone(),
        }));
        let queue = worker_queue_to_payload(&json!({
            "queue": "default",
            "placement": placement.clone(),
        }));

        assert_eq!(binding["placement"], placement);
        assert_eq!(run["placement"], placement);
        assert_eq!(queue["placement"], placement);
        assert_eq!(
            binding_to_payload(&json!({ "id": "binding-2", "placement": [] }))["placement"],
            Value::Null
        );
    }

    #[test]
    fn workflow_notices_render_placement_descriptors() {
        let list_notice = render_workflow_notice(&json!({
            "action": "list",
            "state": {
                "summary": {
                    "scheduled": 1,
                    "active": 1,
                    "blocked": 0,
                    "recent_runs": 1,
                },
                "bindings": [{
                    "id": "binding-1",
                    "placement": {
                        "loop": "laptop",
                        "verify": "cloud:fly",
                        "inference": "cloud:fireworks",
                    },
                }],
                "runs": [{
                    "event_id": "run-1",
                    "placement": {
                        "loop": "customer-node:acme",
                        "verify": "cloud:fly",
                    },
                }],
                "worker_queues": [{
                    "queue": "default",
                    "placement": {
                        "loop": "customer-node:edge",
                    },
                }],
            },
        }));

        assert!(list_notice.contains("Placement:"));
        assert!(list_notice.contains(
            "binding binding-1: loop=laptop, verify=cloud:fly, inference=cloud:fireworks"
        ));
        assert!(list_notice.contains("run run-1: loop=customer-node:acme, verify=cloud:fly"));
        assert!(list_notice.contains("queue default: loop=customer-node:edge"));

        let status_notice = render_workflow_notice(&json!({
            "action": "status",
            "id": "run-1",
            "run": {
                "status": "ok",
                "placement": {
                    "loop": "customer-node:acme",
                    "verify": "cloud:fly",
                    "inference": "cloud:fireworks",
                },
            },
        }));
        assert!(status_notice.contains("- run: ok"));
        assert!(status_notice.contains(
            "placement: loop=customer-node:acme, verify=cloud:fly, inference=cloud:fireworks"
        ));
    }

    #[test]
    fn binding_payload_falls_back_to_triggers() {
        // load_supervisor_state prefers bindings, else triggers; verify the
        // fallback selection here at the value level.
        let inspect = json!({ "triggers": [{ "id": "t" }], "bindings": [] });
        let bindings = array_field(&inspect, "bindings")
            .filter(|b| !b.is_empty())
            .or_else(|| array_field(&inspect, "triggers"))
            .unwrap_or_default();
        assert_eq!(bindings.len(), 1);
        assert_eq!(bindings[0]["id"], json!("t"));
    }
}
