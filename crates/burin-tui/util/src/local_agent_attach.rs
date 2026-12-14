//! Shared local Agents API attach client.
//!
//! Both the interactive TUI `/attach` command and `burin headless attach` use
//! this module to inspect a running `burin headless serve`/Harn Agents API
//! server and optionally submit a task. The server process lifecycle remains in
//! the headless `serve` command; this module is the client side only.

mod http;
mod target;
#[cfg(test)]
mod tests;

use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};

use self::http::{
    create_resource, get_json, get_resource, list_data, normalize_base_url, path_part,
    resource_url, str_field, string_field, CapabilitiesEnvelope, REQUEST_TIMEOUT,
};
use self::target::{resolve_attach_target, AttachTarget};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AttachOptions {
    pub base_url: Option<String>,
    pub api_key: Option<String>,
    pub session_id: Option<String>,
    pub task: Option<String>,
    pub wait: bool,
    pub timeout_ms: u64,
    pub json: bool,
}

impl Default for AttachOptions {
    fn default() -> Self {
        Self {
            base_url: None,
            api_key: None,
            session_id: None,
            task: None,
            wait: false,
            timeout_ms: 120_000,
            json: false,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct AttachOutcome {
    pub summary: Value,
    pub submission: Option<Value>,
}

pub fn attach_help() -> String {
    attach_help_with_usage("Usage: /attach [server-url] [options]")
}

pub fn attach_help_with_usage(usage: &str) -> String {
    let canonical = attach_help_text(usage);
    let locale = crate::localization::locale();
    if locale == crate::localization::Locale::En {
        return canonical;
    }
    let body = attach_help_text("");
    format!(
        "{}\n\n{}{}",
        locale.translate(usage),
        locale.translate(body.trim()),
        if body.ends_with('\n') { "\n" } else { "" }
    )
}

/// The canonical English attach help, headed by `usage`.
pub fn attach_help_text(usage: &str) -> String {
    [
        usage,
        "",
        "Inspects or controls an existing Harn Agents API server. Without a URL,",
        "uses .burin/local-agent-server.json from a running `burin headless serve` in this project.",
        "",
        "Options:",
        "  --url <server-url>       Server URL instead of positional URL",
        "  --api-key <token>        Token for Authorization Bearer",
        "  --session <id>           Existing session to submit --task into",
        "  --task <prompt>          Submit a user task to the attached server",
        "  --wait                   Poll the submitted task until it reaches a terminal status",
        "  --timeout-ms <ms>        How long to wait here, in milliseconds (default: 120000)",
        "  --json                   Render the attach summary as JSON",
        "  -h, --help               Show this help",
        "",
    ]
    .join("\n")
}

pub fn parse_attach_options(args: &[String]) -> Result<AttachOptions> {
    let mut options = AttachOptions::default();
    let mut index = 0;
    while index < args.len() {
        let arg = args[index].as_str();
        match arg {
            "--json" => options.json = true,
            "--wait" => options.wait = true,
            "--remote"
            | "--include-payload"
            | "--no-include-payload"
            | "--websocket"
            | "--sse"
            | "--streamable-http" => {}
            _ => {
                let (name, value, consumed) = parse_value_flag(arg, args.get(index + 1))?;
                match name {
                    Some("--api-key") => options.api_key = Some(value),
                    Some("--url") => options.base_url = Some(value),
                    Some("--session") => options.session_id = Some(value),
                    Some("--task") => options.task = Some(value),
                    Some("--timeout-ms") => {
                        options.timeout_ms = parse_positive_int(&value, "--timeout-ms")?;
                    }
                    Some("--share")
                    | Some("--viewer-role")
                    | Some("--requested-role")
                    | Some("--transport") => {}
                    None => {
                        if !arg.starts_with('-') && options.base_url.is_none() {
                            options.base_url = Some(arg.to_string());
                        } else {
                            return Err(usage_err(&format!("Unknown attach option: {arg}")));
                        }
                    }
                    Some(other) => {
                        return Err(usage_err(&format!("Unknown attach option: {other}")));
                    }
                }
                if consumed {
                    index += 1;
                }
            }
        }
        index += 1;
    }
    Ok(options)
}

pub fn run_attach(options: &AttachOptions, project_root: &str) -> Result<AttachOutcome> {
    let target = resolve_attach_target(options, project_root)?;
    let client = reqwest::blocking::Client::builder()
        .timeout(REQUEST_TIMEOUT)
        .build()
        .context("build Agents API HTTP client")?;

    // Handshake before anything is created. `submit_task` creates a workspace,
    // a session, and a task; running it first means a URL that is not an Agents
    // API server — a typo, a different service, a server that is still starting
    // — gets those writes attempted before anyone has checked, and the caller
    // reads an error that says nothing about what was already sent. The
    // discovery document is the cheapest thing that distinguishes one, and
    // inspection needs it anyway, so this costs no extra request.
    let discovery = handshake(&client, &target)?;

    if options.task.is_none() {
        let summary = inspect_server(&client, &target, &discovery)?;
        return Ok(AttachOutcome {
            summary,
            submission: None,
        });
    }

    let submission = submit_task(&client, options, &target, project_root)?;
    let summary = inspect_server(&client, &target, &discovery)?;
    Ok(AttachOutcome {
        summary,
        submission: Some(submission),
    })
}

pub fn attach_json_output(outcome: &AttachOutcome) -> Value {
    let mut output = outcome.summary.clone();
    if let Some(obj) = output.as_object_mut() {
        obj.insert(
            "submitted_task".to_string(),
            outcome.submission.clone().unwrap_or(Value::Null),
        );
    }
    output
}

pub fn format_attach_summary(outcome: &AttachOutcome) -> String {
    let summary = &outcome.summary;
    let counts = summary.get("counts");
    let count = |key: &str| counts.and_then(|c| c.get(key)).and_then(Value::as_u64);
    let health = summary.get("health");
    let live = summary.get("live_attach");
    let mut lines = vec![
        localized_format!("Attached to {}", str_field(summary, "base_url")),
        localized_format!(
            "Health: {} ({})",
            health
                .and_then(|h| h.get("status"))
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown")),
            health
                .and_then(|h| h.get("version"))
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown version")),
        ),
        localized_format!(
            "Protocol: {}",
            summary
                .get("protocol_version")
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown"))
        ),
    ];
    // A count the server did not publish is left out rather than printed as
    // zero. "Recent events: 0" would tell the reader we looked.
    for (key, label) in [
        ("sessions", crate::localization::translate("Sessions")),
        ("events", crate::localization::translate("Recent events")),
        (
            "workflow_trigger_runs",
            crate::localization::translate("Workflow trigger runs"),
        ),
        (
            "permission_requests",
            crate::localization::translate("Permission requests"),
        ),
        ("tools", crate::localization::translate("Tools")),
        (
            "capabilities",
            crate::localization::translate("Capabilities"),
        ),
    ] {
        if let Some(value) = count(key) {
            lines.push(format!("{label}: {value}"));
        }
    }
    lines.push(localized_format!(
        "Live attach: {} ({})",
        live.and_then(|l| l.get("transport"))
            .and_then(Value::as_str)
            .unwrap_or(crate::localization::translate("unknown")),
        live.and_then(|l| l.get("events_url"))
            .and_then(Value::as_str)
            .unwrap_or(""),
    ));
    if let Some(acp) = live.and_then(|l| l.get("acp_url")).and_then(Value::as_str) {
        lines.push(localized_format!("ACP: {acp}", acp = acp));
    }
    let openapi = summary
        .get("openapi_url")
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| format!("{}/openapi.json", str_field(summary, "base_url")));
    lines.push(localized_format!("OpenAPI: {openapi}", openapi = openapi));
    if let Some(submission) = &outcome.submission {
        let task = submission.get("task");
        lines.push(localized_format!(
            "Submitted task: {}",
            task.and_then(|t| t.get("id"))
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown"))
        ));
        lines.push(localized_format!(
            "Task status: {}",
            task.and_then(|t| t.get("status"))
                .and_then(Value::as_str)
                .unwrap_or(crate::localization::translate("unknown"))
        ));
        if let Some(items) = submission.get("task_events").and_then(Value::as_array) {
            lines.push(format!(
                "{}: {}",
                crate::localization::translate("Task events"),
                items.len()
            ));
        }
    }
    lines.push(String::new());
    lines.join("\n")
}

pub fn format_attach_notice(outcome: &AttachOutcome, json: bool) -> String {
    if json {
        attach_json_output(outcome).to_string()
    } else {
        format_attach_summary(outcome)
    }
}

pub fn wait_timed_out(submission: Option<&Value>) -> bool {
    if let Some(submission) = submission {
        let waited = submission
            .get("waited")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let completed = submission.get("completed");
        return waited && completed == Some(&Value::Bool(false));
    }
    false
}

pub fn live_attach_metadata(
    base_url: &str,
    discovery: &Value,
    capabilities: &[Value],
    auth_required: bool,
) -> Value {
    if let Some(advertised) = parse_advertised_live_attach(discovery.get("live_attach")) {
        return advertised;
    }
    let resources = discovery.get("resources");
    let events_url = resource_url(
        base_url,
        resources
            .and_then(|r| r.get("events"))
            .and_then(Value::as_str)
            .unwrap_or("/v1/events/stream"),
    );
    let sessions_url = resource_url(
        base_url,
        resources
            .and_then(|r| r.get("sessions"))
            .and_then(Value::as_str)
            .unwrap_or("/v1/sessions"),
    );
    let workflow_trigger_runs_url = resource_url(
        base_url,
        resources
            .and_then(|r| r.get("workflow_trigger_runs"))
            .and_then(Value::as_str)
            .unwrap_or("/v1/workflow-trigger-runs"),
    );
    let acp_url = discovery.get("acp_url").and_then(Value::as_str);
    let transport = match acp_url {
        Some(url) if url.starts_with("ws") => "acp-websocket",
        Some(_) => "acp-streamable-http",
        None => "harn-agents-api-sse",
    };
    json!({
        "available": true,
        "transport": transport,
        "acp_url": acp_url.map(|u| json!(u)).unwrap_or(Value::Null),
        "events_url": events_url,
        "sessions_url": sessions_url,
        "workflow_trigger_runs_url": workflow_trigger_runs_url,
        "controls_url": format!("{base_url}/v1"),
        "control_capabilities": control_capabilities(capabilities),
        "auth_required": auth_required,
    })
}

pub fn control_capabilities(capabilities: &[Value]) -> Vec<String> {
    let ids: Vec<&str> = capabilities
        .iter()
        .filter_map(|c| c.get("id").and_then(Value::as_str))
        .collect();
    let mut controls = Vec::new();
    if ids.contains(&"tasks") || ids.contains(&"sessions") {
        controls.push("prompt".to_string());
        controls.push("cancel".to_string());
    }
    if ids.contains(&"permissions") {
        controls.push("permission_response".to_string());
        controls.push("hitl_response".to_string());
    }
    if ids.contains(&"workspace.files") {
        controls.push("workspace_files".to_string());
    }
    if ids.contains(&"workflow_trigger_runs") {
        controls.push("workflow_trigger_runs".to_string());
    }
    controls
}

fn parse_value_flag(
    arg: &str,
    next: Option<&String>,
) -> Result<(Option<&'static str>, String, bool)> {
    const VALUE_FLAGS: &[&str] = &[
        "--api-key",
        "--url",
        "--session",
        "--task",
        "--share",
        "--viewer-role",
        "--requested-role",
        "--transport",
        "--timeout-ms",
    ];
    if arg.starts_with('-') {
        if let Some(eq) = arg.find('=') {
            if eq > 0 {
                let name = &arg[..eq];
                if let Some(known) = VALUE_FLAGS.iter().find(|f| **f == name) {
                    return Ok((Some(*known), arg[eq + 1..].to_string(), false));
                }
                return Ok((None, arg.to_string(), false));
            }
        }
    }
    if let Some(known) = VALUE_FLAGS.iter().find(|f| **f == arg) {
        let value = next.ok_or_else(|| usage_err(&format!("{arg} requires a value")))?;
        return Ok((Some(*known), value.clone(), true));
    }
    Ok((None, arg.to_string(), false))
}

fn parse_positive_int(value: &str, flag: &str) -> Result<u64> {
    value
        .parse::<u64>()
        .ok()
        .filter(|n| *n > 0)
        .ok_or_else(|| usage_err(&format!("{flag} requires a positive integer")))
}

/// Reads the discovery document that says the target is an Agents API server,
/// before anything is created.
///
/// The error deliberately says what the caller did not do. A bare
/// `<url> returned HTTP 404` reads as an outage; the point of probing first is
/// that the caller learns nothing was sent.
fn handshake(client: &reqwest::blocking::Client, target: &AttachTarget) -> Result<Value> {
    let base = normalize_base_url(&target.base_url);
    get_json(client, &format!("{base}/v1"), target.api_key.as_deref()).map_err(|error| {
        anyhow!("{base} did not answer as a local Harn Agents API server ({error}). Nothing was submitted.")
    })
}

/// The lists inspection reads, keyed by the name the attach summary reports.
const LIST_PROBES: &[(&str, &str, &str)] = &[
    ("sessions", "sessions", "/v1/sessions"),
    ("events", "recent_events", "/v1/events"),
    (
        "workflow_trigger_runs",
        "workflow_trigger_runs",
        "/v1/workflow-trigger-runs?limit=100",
    ),
    (
        "permission_requests",
        "permission_requests",
        "/v1/permission-requests",
    ),
    ("tools", "tools", "/v1/tools"),
];

fn inspect_server(
    client: &reqwest::blocking::Client,
    target: &AttachTarget,
    discovery: &Value,
) -> Result<Value> {
    let base = normalize_base_url(&target.base_url);
    let api_key = target.api_key.as_deref();
    let health = get_json(client, &format!("{base}/health"), api_key)?;

    let mut counts = serde_json::Map::new();
    let mut lists = serde_json::Map::new();
    for (key, output_key, path) in LIST_PROBES {
        let data = list_data(client, &base, api_key, path)?;
        counts.insert((*key).to_string(), json!(data.len()));
        lists.insert((*output_key).to_string(), Value::Array(data));
    }

    let envelope: CapabilitiesEnvelope = serde_json::from_value(get_json(
        client,
        &format!("{base}/v1/capabilities"),
        api_key,
    )?)
    .unwrap_or_default();
    counts.insert(
        "capabilities".to_string(),
        json!(envelope.capabilities.len()),
    );

    let live_attach =
        live_attach_metadata(&base, discovery, &envelope.capabilities, api_key.is_some());

    let mut summary = json!({
        "base_url": base,
        "openapi_url": format!("{base}/openapi.json"),
        "live_attach": live_attach,
        "health": {
            "ok": health.get("ok").cloned().unwrap_or(Value::Null),
            "status": health.get("status").cloned().unwrap_or(Value::Null),
            "version": health.get("version").cloned().unwrap_or(Value::Null),
        },
        "protocol_version": discovery.get("protocol_version").cloned().unwrap_or(Value::Null),
        "resources": discovery.get("resources").cloned().unwrap_or(json!({})),
        "counts": Value::Object(counts),
    });
    summary
        .as_object_mut()
        .expect("summary is constructed as an object")
        .extend(lists);
    Ok(summary)
}

fn submit_task(
    client: &reqwest::blocking::Client,
    options: &AttachOptions,
    target: &AttachTarget,
    project_root: &str,
) -> Result<Value> {
    let task = options
        .task
        .as_deref()
        .ok_or_else(|| anyhow!("attach task submission requires --task"))?;
    let base = normalize_base_url(&target.base_url);
    let api_key = target.api_key.as_deref();

    let mut workspace: Value = Value::Null;
    let session: Value = if let Some(session_id) = options.session_id.as_deref() {
        get_resource(
            client,
            &base,
            api_key,
            &format!("/v1/sessions/{}", path_part(session_id)),
        )?
    } else {
        workspace = ensure_workspace(client, &base, api_key, project_root)?;
        let workspace_id = string_field(&workspace, "id")?;
        create_resource(
            client,
            &base,
            api_key,
            "/v1/sessions",
            json!({ "workspace_id": workspace_id, "metadata": { "source": "burin-attach" } }),
        )?
    };

    let session_id = string_field(&session, "id")?;
    let task_body = json!({
        "input": {
            "role": "user",
            "parts": [{ "type": "text", "text": task, "visibility": "public" }],
        },
        "metadata": { "source": "burin-attach" },
    });
    let task_value = create_resource(
        client,
        &base,
        api_key,
        &format!("/v1/sessions/{}/tasks", path_part(&session_id)),
        task_body,
    )?;

    let task_id = string_field(&task_value, "id")?;
    let waited = if options.wait {
        Some(wait_for_task(
            client,
            &base,
            api_key,
            &task_id,
            options.timeout_ms,
        )?)
    } else {
        None
    };
    let task_events = list_data(
        client,
        &base,
        api_key,
        &format!("/v1/tasks/{}/events?limit=100", path_part(&task_id)),
    )?;

    let (final_task, completed) = match waited {
        Some((task, completed)) => (task, Some(completed)),
        None => (task_value, None),
    };
    Ok(json!({
        "workspace": workspace,
        "waited": options.wait,
        "task_events": task_events,
        "session": session,
        "task": final_task,
        "completed": completed,
    }))
}

fn ensure_workspace(
    client: &reqwest::blocking::Client,
    base_url: &str,
    api_key: Option<&str>,
    project_root: &str,
) -> Result<Value> {
    let workspaces = list_data(client, base_url, api_key, "/v1/workspaces?limit=100")?;
    if let Some(existing) = workspaces
        .iter()
        .find(|w| w.get("root").and_then(Value::as_str) == Some(project_root))
    {
        return Ok(existing.clone());
    }
    let name = Path::new(project_root)
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("workspace");
    create_resource(
        client,
        base_url,
        api_key,
        "/v1/workspaces",
        json!({ "name": name, "root": project_root, "metadata": { "source": "burin-attach" } }),
    )
}

fn wait_for_task(
    client: &reqwest::blocking::Client,
    base_url: &str,
    api_key: Option<&str>,
    task_id: &str,
    timeout_ms: u64,
) -> Result<(Value, bool)> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let path = format!("/v1/tasks/{}", path_part(task_id));
    let mut task = get_resource(client, base_url, api_key, &path)?;
    while !terminal_task_status(&task) {
        if Instant::now() >= deadline {
            return Ok((task, false));
        }
        std::thread::sleep(Duration::from_millis(300));
        task = get_resource(client, base_url, api_key, &path)?;
    }
    let completed = task_status(&task) == "COMPLETED";
    Ok((task, completed))
}

/// A task's status, in one casing, so a server that answers in lower case
/// cannot leave a finished task polled until the wait times out.
fn task_status(task: &Value) -> String {
    task.get("status")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_ascii_uppercase()
}

fn terminal_task_status(task: &Value) -> bool {
    matches!(
        task_status(task).as_str(),
        "COMPLETED" | "FAILED" | "CANCELED"
    )
}

fn parse_advertised_live_attach(value: Option<&Value>) -> Option<Value> {
    let record = value?.as_object()?;
    let transport = record.get("transport").and_then(Value::as_str)?;
    if !matches!(
        transport,
        "acp-websocket" | "acp-streamable-http" | "harn-agents-api-sse"
    ) {
        return None;
    }
    let url_value = |key: &str| {
        record
            .get(key)
            .and_then(Value::as_str)
            .map(|url| json!(url))
    };
    let (events_url, sessions_url, controls_url) = if transport == "acp-websocket" {
        (
            url_value("events_url").unwrap_or(Value::Null),
            url_value("sessions_url").unwrap_or(Value::Null),
            url_value("controls_url").unwrap_or(Value::Null),
        )
    } else {
        (
            url_value("events_url")?,
            url_value("sessions_url")?,
            url_value("controls_url")?,
        )
    };
    let capabilities = record
        .get("control_capabilities")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(|s| json!(s))
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    Some(json!({
        "available": record.get("available") == Some(&Value::Bool(true)),
        "transport": transport,
        "acp_url": record.get("acp_url").and_then(Value::as_str).map(|u| json!(u)).unwrap_or(Value::Null),
        "events_url": events_url,
        "sessions_url": sessions_url,
        "controls_url": controls_url,
        "control_capabilities": capabilities,
        "auth_required": record.get("auth_required") == Some(&Value::Bool(true)),
    }))
}

fn usage_err(message: &str) -> anyhow::Error {
    anyhow!("[usage] {message}")
}
