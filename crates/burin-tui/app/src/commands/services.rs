//! App-service command helpers: rendering notices for the Harn pipeline/native
//! drivers, the subagent lifecycle arg parsing + notices, the `/portal`
//! command body, and the local-policy notice for
//! `/permissions` / `/approvals`.

use serde_json::Value;
use std::io::{BufRead, BufReader};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use burin_tui_protocol::{
    read_connector_setup_event, HarnConnectorSetupEvent, HarnConnectorSetupStatus,
};
use burin_tui_render::{process_env, render_link};
use burin_tui_util::{gui_handoff, harn_driver};

use crate::core::BackgroundUpdate;
use crate::portal::{self, PortalLaunchSource};

/// Own a setup helper until its terminal status has been observed. If the
/// background worker cannot start, dropping this guard stops the already-
/// spawned helper instead of leaving an OAuth callback listener behind.
struct ConnectedServiceSetupProcess {
    child: Box<dyn harn_driver::StreamingChild>,
    exited: bool,
}

impl ConnectedServiceSetupProcess {
    fn new(child: Box<dyn harn_driver::StreamingChild>) -> Self {
        Self {
            child,
            exited: false,
        }
    }

    fn stdout(&mut self) -> Option<Box<dyn std::io::Read + Send>> {
        self.child.take_stdout()
    }

    fn wait(&mut self) -> std::io::Result<std::process::ExitStatus> {
        let status = self.child.wait();
        self.exited = status.is_ok();
        status
    }
}

impl Drop for ConnectedServiceSetupProcess {
    fn drop(&mut self) {
        if !self.exited {
            self.child.kill();
        }
    }
}

pub(super) fn harn_command_notice(value: &Value) -> String {
    if let Some(text) = value.as_str() {
        return text.to_string();
    }
    if let Some(stdout) = value.get("stdout").and_then(Value::as_str) {
        if !stdout.trim().is_empty() {
            return stdout.to_string();
        }
    }
    if let Some(error) = value.get("error").and_then(Value::as_str) {
        return error.to_string();
    }
    value.to_string()
}

pub(super) fn start_connected_service_setup(
    project_root: String,
    plan: burin_tui_util::connectors::ConnectorSetupPlan,
    background: tokio::sync::mpsc::UnboundedSender<BackgroundUpdate>,
    in_progress: Arc<AtomicBool>,
) -> Result<String, String> {
    if in_progress.swap(true, Ordering::SeqCst) {
        return Ok(burin_tui_util::localization::translate(
            "Another connected-service setup is already in progress.",
        )
        .to_string());
    }
    let service = burin_tui_util::connected_services::ConnectedService::parse(&plan.connector)
        .ok_or_else(|| {
            in_progress.store(false, Ordering::SeqCst);
            burin_tui_util::localization::translate(
                "This connected service is installed, but this Burin build cannot enable it yet.",
            )
            .to_string()
        })?;
    let service_name = plan
        .service
        .as_ref()
        .map(|metadata| metadata.name.clone())
        .unwrap_or_else(|| service.short_name().to_string());
    let mut child = match burin_tui_util::connectors::spawn_setup_process(
        &project_root,
        &plan.launch_command,
    ) {
        Ok(child) => ConnectedServiceSetupProcess::new(child),
        Err(error) => {
            in_progress.store(false, Ordering::SeqCst);
            return Err(error);
        }
    };
    let stdout = match child.stdout() {
        Some(stdout) => stdout,
        None => {
            in_progress.store(false, Ordering::SeqCst);
            return Err(burin_tui_util::localization::translate(
                "Connected-service setup did not provide progress output.",
            )
            .to_string());
        }
    };
    let worker_progress = in_progress.clone();
    let expected_connector = plan.connector.clone();
    let initial_message = burin_tui_util::localized_format!(
        "Opening {service_name} sign-in in your browser. Burin will show progress here.",
        service_name = service_name
    );
    let worker_service_name = service_name.clone();
    std::thread::Builder::new()
        .name(format!("burin-service-setup-{service_name}"))
        .spawn(move || {
            let service_name = worker_service_name;
            let terminal_event = consume_connected_service_setup_events(
                BufReader::new(stdout),
                &expected_connector,
                service,
                &service_name,
                &background,
            );
            let status = child.wait();
            worker_progress.store(false, Ordering::SeqCst);
            if !terminal_event {
                let message = match status {
                    Ok(status) if status.success() => {
                        burin_tui_util::localized_format!(
                            "{service_name}: setup ended without a result. Check /services.",
                            service_name = service_name
                        )
                    }
                    _ => burin_tui_util::localized_format!(
                        "{service_name}: setup stopped before the service was connected.",
                        service_name = service_name
                    ),
                };
                let _ = background.send(BackgroundUpdate::Notice(message));
            }
        })
        .map_err(|error| {
            in_progress.store(false, Ordering::SeqCst);
            burin_tui_util::localized_format!(
                "failed to start connected-service setup worker: {error}",
                error = error
            )
        })?;
    Ok(initial_message)
}

fn consume_connected_service_setup_events(
    reader: impl BufRead,
    expected_connector: &str,
    service: burin_tui_util::connected_services::ConnectedService,
    service_name: &str,
    background: &tokio::sync::mpsc::UnboundedSender<BackgroundUpdate>,
) -> bool {
    let mut last_sequence = 0;
    let mut reader = reader;
    loop {
        let event = match read_connector_setup_event(&mut reader) {
            Ok(Some(event)) => event,
            Ok(None) => break,
            Err(_) => {
                let _ =
                    background.send(BackgroundUpdate::Notice(burin_tui_util::localized_format!(
                        "{service_name}: setup returned an invalid progress event.",
                        service_name = service_name
                    )));
                continue;
            }
        };
        if event.connector != expected_connector || event.sequence <= last_sequence {
            let _ = background.send(BackgroundUpdate::Notice(burin_tui_util::localized_format!(
                "{service_name}: setup returned an invalid progress sequence.",
                service_name = service_name
            )));
            continue;
        }
        last_sequence = event.sequence;
        let message = render_connected_service_setup_event(&event, service_name);
        match event.status {
            HarnConnectorSetupStatus::Succeeded => {
                let _ =
                    background.send(BackgroundUpdate::ConnectedServiceReady { service, message });
                return true;
            }
            HarnConnectorSetupStatus::Failed
            | HarnConnectorSetupStatus::Cancelled
            | HarnConnectorSetupStatus::TimedOut => {
                let _ = background.send(BackgroundUpdate::Notice(message));
                return true;
            }
            HarnConnectorSetupStatus::InProgress => {
                let _ = background.send(BackgroundUpdate::Notice(message));
            }
        }
    }
    false
}

fn render_connected_service_setup_event(
    event: &HarnConnectorSetupEvent,
    service_name: &str,
) -> String {
    let mut message = format!("{}: {}", service_name.trim(), event.message.trim());
    if matches!(
        event.status,
        HarnConnectorSetupStatus::Failed
            | HarnConnectorSetupStatus::Cancelled
            | HarnConnectorSetupStatus::TimedOut
    ) {
        if let Some(recovery) = event
            .recovery
            .as_deref()
            .filter(|value| !value.trim().is_empty())
        {
            message.push(' ');
            message.push_str(recovery.trim());
        }
    }
    message
}

pub(super) fn subagents_refresh_notice(total_workers: usize, empty_message: &str) -> String {
    if total_workers == 0 && !empty_message.is_empty() {
        return empty_message.to_string();
    }
    burin_tui_util::localized_format!(
        "Loaded {total_workers} subagent(s).",
        total_workers = total_workers
    )
}

pub(super) fn subagent_action_notice(
    action: &str,
    handle: &str,
    value: &Value,
    handoff_recorded: bool,
) -> String {
    if let Some(error) = value.get("error").and_then(Value::as_str) {
        return error.to_string();
    }
    if value.get("ok").and_then(Value::as_bool) == Some(false) {
        return harn_command_notice(value);
    }
    if handoff_recorded {
        return burin_tui_util::localized_format!(
            "Gracefully stopped subagent {handle}; typed handoff rendered in /subagents.",
            handle = handle
        );
    }
    match action {
        "pause" => burin_tui_util::localized_format!(
            "Pause requested for subagent {handle}.",
            handle = handle
        ),
        "resume" => burin_tui_util::localized_format!(
            "Resume requested for subagent {handle}.",
            handle = handle
        ),
        "cancel" => burin_tui_util::localized_format!(
            "Hard cancel requested for subagent {handle}.",
            handle = handle
        ),
        "stop" => burin_tui_util::localized_format!(
            "Stop requested for subagent {handle}.",
            handle = handle
        ),
        _ => harn_command_notice(value),
    }
}

pub(super) fn subagents_usage() -> String {
    burin_tui_util::localization::translate("Usage: /subagents [refresh] | /subagents pause|resume|cancel|stop <handle> | /subagents takeover parent|me")
        .to_string()
}

pub(super) fn has_flag(args: &[String], flag: &str) -> bool {
    args.iter().any(|arg| arg == flag)
}

pub(super) fn flag_value<'a>(args: &'a [String], flag: &str) -> Option<&'a str> {
    let index = args.iter().position(|arg| arg == flag)?;
    args.get(index + 1)
        .map(String::as_str)
        .filter(|value| !value.starts_with("--"))
}

pub(super) fn first_positional_arg(args: &[String]) -> Option<&str> {
    let mut iter = args.iter().peekable();
    while let Some(arg) = iter.next() {
        if arg.starts_with("--") {
            if flag_consumes_value(arg) && iter.peek().is_some_and(|next| !next.starts_with("--")) {
                iter.next();
            }
            continue;
        }
        return Some(arg);
    }
    None
}

fn flag_consumes_value(flag: &str) -> bool {
    matches!(flag, "--input" | "--reason")
}

pub(super) fn strip_usage_sentinel(message: &str) -> String {
    message
        .strip_prefix("[usage] ")
        .unwrap_or(message)
        .to_string()
}

fn project_name(project_root: &str) -> String {
    std::path::Path::new(project_root)
        .file_name()
        .and_then(|name| name.to_str())
        .filter(|name| !name.trim().is_empty())
        .unwrap_or(burin_tui_util::localization::translate("unknown"))
        .to_string()
}

fn portal_usage() -> String {
    burin_tui_util::localization::translate("Usage: /portal [open|status|stop]").to_string()
}

pub(super) fn run_gui_handoff_command(
    project_root: &str,
    session_id: Option<&str>,
    args: &[String],
) -> Result<String, String> {
    let options = gui_handoff::parse_gui_handoff_args(project_root, session_id, args)
        .map_err(|error| error.to_string())?;
    let result = gui_handoff::build_gui_handoff(options).map_err(|error| error.to_string())?;
    let mut lines = vec![
        burin_tui_util::localization::translate("Open in Burin Code GUI:").to_string(),
        render_link(
            &process_env(),
            burin_tui_util::localization::translate("Open GUI handoff"),
            &result.url,
            Some("burin-gui-handoff"),
        ),
        burin_tui_util::localized_format!("Session: {}", result.envelope.source_session_id),
    ];
    if let Some(location) = &result.envelope.editor_location {
        let mut file = burin_tui_util::localized_format!("File:    {}", location.file);
        if let Some(line) = location.line {
            file.push_str(&format!(":{line}"));
            if let Some(column) = location.column {
                file.push_str(&format!(":{column}"));
            }
        }
        lines.push(file);
    }
    Ok(lines.join("\n"))
}

pub(super) fn run_portal_command(
    project_root: &str,
    session_id: Option<&str>,
    args: &[String],
) -> Result<String, String> {
    if args.len() > 1 {
        return Err(portal_usage());
    }
    let action = args.first().map(String::as_str).unwrap_or("open");
    match action {
        "status" => {
            let status = portal::portal_status();
            let mut lines = vec![
                burin_tui_util::localization::translate(if status.running {
                    "Portal: running"
                } else {
                    "Portal: stopped"
                })
                .to_string(),
                burin_tui_util::localized_format!("URL:    {}", status.url),
            ];
            if let Some(pid) = status.pid {
                lines.push(burin_tui_util::localized_format!(
                    "PID:    {pid}",
                    pid = pid
                ));
            }
            Ok(lines.join("\n"))
        }
        "stop" => {
            let stopped = portal::stop_portal()?.stopped;
            Ok(if stopped {
                burin_tui_util::localization::translate("Portal stopped.").to_string()
            } else {
                burin_tui_util::localization::translate("Portal was not running.").to_string()
            })
        }
        "open" => {
            let result = portal::ensure_portal_running(project_root)?;
            if result.source == PortalLaunchSource::Noop {
                return Ok(
                    burin_tui_util::localization::translate("Could not locate the portal source tree. Set BURIN_PORTAL_ROOT to the burin-portal directory.")
                        .to_string(),
                );
            }
            let url = match session_id {
                Some(session_id) if !session_id.trim().is_empty() => {
                    portal::session_breakdown_url(&project_name(project_root), session_id)
                }
                _ => portal::sessions_url(),
            };
            let link = render_link(
                &process_env(),
                burin_tui_util::localization::translate("Open session breakdown"),
                &url,
                Some("burin-portal"),
            );
            Ok(if result.already_running {
                burin_tui_util::localized_format!(
                    "Portal already running at {url}.\n{link}",
                    url = result.url,
                    link = link
                )
            } else {
                burin_tui_util::localized_format!(
                    "Started portal at {url}.\n{link}",
                    url = result.url,
                    link = link
                )
            })
        }
        _ => Err(portal_usage()),
    }
}

pub(super) fn run_native_harn_command(
    project_root: &str,
    native_args: Vec<String>,
    force_json: bool,
) -> Result<String, String> {
    let result = harn_driver::run_native(project_root, &native_args, force_json)
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
    Ok(harn_command_notice(&result))
}

pub(super) fn run_workflow_command(project_root: &str, args: &[String]) -> Result<String, String> {
    let result = burin_tui_util::workflow_supervisor::run_workflow_command(project_root, args)
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
    Ok(burin_tui_util::workflow_supervisor::render_workflow_notice(
        &result,
    ))
}

pub(super) fn run_workflows_command(project_root: &str, args: &[String]) -> Result<String, String> {
    let result = burin_tui_util::workflow_supervisor::run_workflows_command(project_root, args)
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
    Ok(burin_tui_util::workflow_supervisor::render_workflow_notice(
        &result,
    ))
}

pub(super) fn run_inbox_command(project_root: &str, args: &[String]) -> Result<String, String> {
    let result = burin_tui_util::workflow_supervisor::run_inbox_command(project_root, args)
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
    Ok(burin_tui_util::workflow_supervisor::render_inbox_notice(
        &result,
    ))
}

pub(super) fn run_session_command(project_root: &str, args: &[String]) -> Result<String, String> {
    let result = burin_tui_util::session_commands::run_session_command(project_root, args)
        .map_err(|error| strip_usage_sentinel(&error.to_string()))?;
    Ok(burin_tui_util::session_commands::render_session_notice(
        &result,
    ))
}

pub(super) fn run_llama_server_command(
    project_root: &str,
    args: &[String],
) -> Result<String, String> {
    let action = args.first().map(String::as_str).unwrap_or("status");
    let environment = |key: &str| std::env::var(key).ok();
    match action {
        "status" | "inspect" => {
            let status =
                burin_tui_util::local_llama_server::status_with(project_root, &environment);
            Ok(burin_tui_util::local_llama_server::render_status(&status))
        }
        "start" | "stop" | "restart" => {
            let run = burin_tui_util::local_llama_server::run_launcher(
                project_root,
                action,
                &environment,
            )?;
            Ok(burin_tui_util::local_llama_server::render_launcher_run(
                &run,
            ))
        }
        _ => Err(burin_tui_util::localization::translate(
            "Usage: /llama-server [status|start|stop|restart]",
        )
        .to_string()),
    }
}

pub(super) fn run_ollama_command(project_root: &str, args: &[String]) -> Result<String, String> {
    burin_tui_util::local_ollama::run_command(project_root, args)
}

pub(super) fn local_policy_notice(command: &str, value: &Value) -> String {
    if let Some(lines) = value.get("summary").and_then(Value::as_array) {
        let text = lines
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join("\n");
        if !text.trim().is_empty() {
            return text;
        }
    }
    if let Some(usage) = value.get("usage").and_then(Value::as_str) {
        return usage.to_string();
    }
    if value.get("valid").and_then(Value::as_bool) == Some(true) {
        let user_rules = value.get("user_rules").and_then(Value::as_u64).unwrap_or(0);
        let workspace_rules = value
            .get("workspace_rules")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        return burin_tui_util::localized_format!("Permission policies valid: {user_rules} user rule(s), {workspace_rules} workspace rule(s).", user_rules = user_rules, workspace_rules = workspace_rules);
    }
    if let Some(decision) = value.get("decision") {
        let action = decision
            .get("action")
            .and_then(Value::as_str)
            .unwrap_or("allow");
        let reason = decision.get("reason").and_then(Value::as_str).unwrap_or(
            burin_tui_util::localization::translate("No reason supplied."),
        );
        return burin_tui_util::localized_format!(
            "Permission decision: {action} - {reason}",
            action = action,
            reason = reason
        );
    }
    if let Some(rule_id) = value
        .get("rule")
        .and_then(|rule| rule.get("id"))
        .and_then(Value::as_str)
    {
        let layer = value
            .get("layer")
            .and_then(Value::as_str)
            .unwrap_or("policy");
        return burin_tui_util::localized_format!(
            "Added {layer} permission rule {rule_id}.",
            layer = layer,
            rule_id = rule_id
        );
    }
    if let Some(removed) = value.get("removed").and_then(Value::as_str) {
        let layer = value
            .get("layer")
            .and_then(Value::as_str)
            .unwrap_or("policy");
        return burin_tui_util::localized_format!(
            "Removed {layer} permission rule {removed}.",
            layer = layer,
            removed = removed
        );
    }
    burin_tui_util::localized_format!("{command} completed.", command = command)
}

#[cfg(test)]
mod connected_service_setup_tests {
    use super::*;
    use burin_tui_util::connected_services::ConnectedService;
    use serde_json::json;
    use std::io::Cursor;

    fn event_line(sequence: u64, stage: &str, status: &str, message: &str) -> String {
        serde_json::to_string(&json!({
            "schemaVersion": 1,
            "ok": true,
            "data": {
                "schema": "harn.connector_setup.event.v1",
                "sequence": sequence,
                "connector": "google_workspace",
                "stage": stage,
                "status": status,
                "interaction": if stage == "waiting_for_user" { "browser" } else { "none" },
                "message": message
            },
            "error": null,
            "warnings": []
        }))
        .unwrap()
    }

    #[test]
    fn typed_setup_stream_emits_exactly_one_ready_transition() {
        let input = [
            event_line(
                1,
                "waiting_for_user",
                "in_progress",
                "Finish sign-in in your browser.",
            ),
            event_line(2, "ready", "succeeded", "The service is connected."),
            event_line(3, "ready", "succeeded", "Duplicate terminal event."),
        ]
        .join("\n");
        let (sender, mut receiver) = tokio::sync::mpsc::unbounded_channel();

        assert!(consume_connected_service_setup_events(
            Cursor::new(input),
            "google_workspace",
            ConnectedService::parse("google_workspace").unwrap(),
            "google",
            &sender,
        ));
        drop(sender);

        assert!(matches!(
            receiver.try_recv(),
            Ok(BackgroundUpdate::Notice(_))
        ));
        assert!(matches!(
            receiver.try_recv(),
            Ok(BackgroundUpdate::ConnectedServiceReady {
                service,
                ..
            }) if service.id() == "google_workspace"
        ));
        assert!(receiver.try_recv().is_err());
    }
}
