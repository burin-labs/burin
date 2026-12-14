//! Typed remote lifecycle controls for one served ACP session.
//!
//! `session` is intentionally singular. The existing `sessions` command owns
//! local catalog and bundle operations; this module owns one remote session and
//! projects Harn's ACP lifecycle without inventing another control protocol.

use std::time::Duration;

use anyhow::{anyhow, bail, Context, Result};
use serde::Serialize;
use serde_json::{json, Map, Value};

use burin_tui_engine::{
    await_response, bring_up_with_timeout, AcpClientTransport, BringUpConfig,
    StartupSessionRequest, Transport, WebSocketTransport, WebSocketTransportConfig,
};
use burin_tui_host::{BurinHostResponder, HostConfig};
use burin_tui_permissions::permission_policy::TrustLevel;
use burin_tui_protocol::{
    method, prompt_delivery_receipt, session_attach_params, session_cancel_params,
    session_prompt_delivery_params, session_prompt_params, PromptDelivery, SessionAttachRole,
};

use crate::cli::{
    RemoteSessionEndpointArgs, SessionAction, SessionArgs, SessionStartArgs, SessionSteerArgs,
    SessionTargetArgs,
};

/// Run one typed `burin headless session` action.
pub fn run_session_control(
    project_root: &str,
    args: &SessionArgs,
    explicit_trust: Option<TrustLevel>,
) -> Result<Value> {
    let endpoint = endpoint_for(&args.action);
    let timeout = Duration::from_millis(endpoint.timeout_ms);
    // Two endpoints, one vocabulary. A served ACP WebSocket addresses a session
    // the agent server owns; a run control socket addresses the single live
    // turn of a one-shot `burin headless agent`. The frames and the receipts
    // are the same either way — only the reach differs, which is the whole
    // point of the socket existing.
    if let Some(socket) = endpoint.control_socket.as_deref() {
        return run_over_control_socket(socket, timeout, &args.action);
    }
    let acp_url = endpoint
        .acp_url
        .as_deref()
        .ok_or_else(|| anyhow!("session control needs --acp-url or --control-socket"))?;
    let mut transport = WebSocketTransport::connect_with_config(WebSocketTransportConfig {
        url: acp_url.to_string(),
        api_key: endpoint.api_key.clone(),
    })
    .with_context(|| format!("connect ACP WebSocket at {acp_url}"))?;
    let mut frames = transport
        .take_frames()
        .ok_or_else(|| anyhow!("ACP WebSocket transport exposed no frame stream"))?;
    let responder = BurinHostResponder::with_config(
        project_root,
        HostConfig {
            explicit_workspace_trust: explicit_trust,
            ..HostConfig::default()
        },
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .context("build session-control runtime")?;

    runtime.block_on(async {
        let value = match &args.action {
            SessionAction::Start(start_args) => serde_json::to_value(
                start(
                    &transport,
                    &mut frames,
                    &responder,
                    project_root,
                    start_args,
                    timeout,
                )
                .await?,
            )?,
            SessionAction::Stop(target) => serde_json::to_value(
                stop(
                    &transport,
                    &mut frames,
                    &responder,
                    project_root,
                    target,
                    timeout,
                )
                .await?,
            )?,
            SessionAction::Steer(steer_args) => serde_json::to_value(
                steer(
                    &transport,
                    &mut frames,
                    &responder,
                    project_root,
                    steer_args,
                    timeout,
                )
                .await?,
            )?,
            SessionAction::Resume(target) => serde_json::to_value(
                resume(
                    &transport,
                    &mut frames,
                    &responder,
                    project_root,
                    target,
                    timeout,
                )
                .await?,
            )?,
            SessionAction::Status(target) => serde_json::to_value(
                status(&transport, &mut frames, &responder, target, timeout).await?,
            )?,
        };
        Ok(value)
    })
}

fn endpoint_for(action: &SessionAction) -> &RemoteSessionEndpointArgs {
    match action {
        SessionAction::Start(args) => &args.endpoint,
        SessionAction::Stop(args) | SessionAction::Resume(args) | SessionAction::Status(args) => {
            &args.endpoint
        }
        SessionAction::Steer(args) => &args.endpoint,
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct StartReceipt {
    action: &'static str,
    session_id: String,
    session_mode_id: Option<String>,
    methods: Vec<String>,
    prompt_result: Value,
}

async fn start(
    transport: &dyn AcpClientTransport,
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    project_root: &str,
    args: &SessionStartArgs,
    timeout: Duration,
) -> Result<StartReceipt> {
    if args.task.trim().is_empty() {
        bail!("session start requires a non-empty --task");
    }
    responder.set_task(&args.task);
    let brought = bring_up_with_timeout(
        transport,
        frames,
        responder,
        args.cwd.as_deref().unwrap_or(project_root),
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::New,
            new_session_model: None,
            set_mode: args.session_mode.clone(),
            // Session control brings up a session for an operator to drive
            // interactively; it declares no run environment of its own, and
            // inherits by name rather than by omission.
            environment_policy: Some(burin_tui_engine::inherited_session_environment()),
        },
        timeout,
    )
    .await
    .context("session/new bring-up")?;
    responder.set_agent_session_id(Some(brought.session_id.clone()));
    let prompt_id = transport.request(
        method::SESSION_PROMPT,
        session_prompt_params(&brought.session_id, &args.task),
    )?;
    let prompt_result = await_response(frames, transport, responder, prompt_id, timeout)
        .await
        .context("session/prompt round-trip")?;
    let mut methods = brought.control_requests;
    methods.push(method::SESSION_PROMPT.to_string());

    Ok(StartReceipt {
        action: "start",
        session_id: brought.session_id,
        session_mode_id: brought.session_mode_id,
        methods,
        prompt_result,
    })
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct ControllerAttachment {
    role: &'static str,
    checkpoint_event_id: Option<u64>,
}

async fn attach_controller(
    transport: &dyn AcpClientTransport,
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    project_root: &str,
    session_id: &str,
    timeout: Duration,
) -> Result<ControllerAttachment> {
    // `session/load` is the multi-client attach handshake. Sending initialize
    // first would allocate a different host-owned worker on this connection,
    // then steer or cancel that worker instead of the named live session.
    let load_id = transport.request(
        method::SESSION_LOAD,
        session_attach_params(session_id, project_root, SessionAttachRole::Controller),
    )?;
    let result = await_response(frames, transport, responder, load_id, timeout)
        .await
        .context("session/load controller attach")?;
    let role = result.get("role").and_then(Value::as_str);
    if role != Some("controller") {
        bail!(
            "session/load did not attach as controller; server reported {}",
            role.unwrap_or("no role")
        );
    }
    Ok(ControllerAttachment {
        role: "controller",
        checkpoint_event_id: checkpoint_event_id(&result),
    })
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct StopReceipt {
    action: &'static str,
    method: &'static str,
    session_id: String,
    /// `None` over a run control socket: there is no second connection to
    /// attach as a controller on, because the socket IS the controller channel.
    attachment: Option<ControllerAttachment>,
    delivery: &'static str,
}

async fn stop(
    transport: &dyn AcpClientTransport,
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    project_root: &str,
    args: &SessionTargetArgs,
    timeout: Duration,
) -> Result<StopReceipt> {
    let attachment = attach_controller(
        transport,
        frames,
        responder,
        project_root,
        &args.session_id,
        timeout,
    )
    .await?;
    transport.notify(
        method::SESSION_CANCEL,
        session_cancel_params(&args.session_id),
    )?;

    // A cancel is a notification. This receipt deliberately says `sent`, not
    // `accepted`: only the owner connection sees the prompt's cancelled result.
    // The end-to-end control-event test proves the required conjunction.
    Ok(StopReceipt {
        action: "stop",
        method: method::SESSION_CANCEL,
        session_id: args.session_id.clone(),
        attachment: Some(attachment),
        delivery: "sent",
    })
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct SteerReceipt {
    action: &'static str,
    method: &'static str,
    session_id: String,
    attachment: Option<ControllerAttachment>,
    delivery: &'static str,
    message_id: String,
    /// `inserted` once Harn put the message in the transcript.
    status: &'static str,
}

async fn steer(
    transport: &dyn AcpClientTransport,
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    project_root: &str,
    args: &SessionSteerArgs,
    timeout: Duration,
) -> Result<SteerReceipt> {
    if args.text.trim().is_empty() {
        bail!("session steer requires non-empty --text");
    }
    let attachment = attach_controller(
        transport,
        frames,
        responder,
        project_root,
        &args.session_id,
        timeout,
    )
    .await?;
    // Harn mints the message id and answers with it once the message is in
    // the transcript, so this waits for insertion, not for transmission.
    let params = session_prompt_delivery_params(
        &args.session_id,
        PromptDelivery::Steer,
        vec![json!({"type": "text", "text": args.text})],
        None,
        args.goal.as_deref(),
    );
    let request_id = transport.request(method::SESSION_PROMPT, params)?;
    let result = await_response(frames, transport, responder, request_id, timeout)
        .await
        .context("steer delivery round-trip")?;
    let message_id = prompt_delivery_receipt(&result).ok_or_else(|| {
        anyhow!("the turn ended before Harn inserted the steer; it was not delivered")
    })?;

    Ok(SteerReceipt {
        action: "steer",
        method: method::SESSION_PROMPT,
        session_id: args.session_id.clone(),
        attachment: Some(attachment),
        delivery: PromptDelivery::Steer.as_str(),
        message_id: message_id.to_string(),
        status: "inserted",
    })
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct ResumeCheckpoint {
    event_id: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct ResumeReceipt {
    action: &'static str,
    method: &'static str,
    session_id: String,
    resume_from_checkpoint: ResumeCheckpoint,
    replayed_count: usize,
}

async fn resume(
    transport: &dyn AcpClientTransport,
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    project_root: &str,
    args: &SessionTargetArgs,
    timeout: Duration,
) -> Result<ResumeReceipt> {
    let restored = bring_up_with_timeout(
        transport,
        frames,
        responder,
        project_root,
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::Load {
                session_id: args.session_id.clone(),
            },
            new_session_model: None,
            set_mode: None,
            // The operator-driven session declares the same launch authority
            // as start; durable history does not carry credential grants.
            environment_policy: Some(burin_tui_engine::inherited_session_environment()),
        },
        timeout,
    )
    .await
    .context("session/load resume")?;
    let restore_result = restored
        .restore_result
        .as_ref()
        .ok_or_else(|| anyhow!("session/load returned no restore result"))?;
    let event_id = checkpoint_event_id(restore_result).ok_or_else(|| {
        anyhow!("session/load named no checkpoint; refusing to report a fresh start as resume")
    })?;

    Ok(ResumeReceipt {
        action: "resume",
        method: method::SESSION_LOAD,
        session_id: restored.session_id,
        resume_from_checkpoint: ResumeCheckpoint { event_id },
        replayed_count: restored.replay_events.len(),
    })
}

fn checkpoint_event_id(value: &Value) -> Option<u64> {
    value
        .get("lastEventId")
        .and_then(Value::as_u64)
        .or_else(|| value.get("eventId").and_then(Value::as_u64))
        .or_else(|| value.get("session").and_then(checkpoint_event_id))
        .or_else(|| {
            value
                .get("_meta")
                .and_then(|meta| meta.get("harn"))
                .and_then(checkpoint_event_id)
        })
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct StatusReceipt {
    action: &'static str,
    method: &'static str,
    session_id: String,
    /// How many sessions the server listed. `1` over a run control socket,
    /// which serves exactly one turn.
    sessions_listed: usize,
    /// The typed state the endpoint reported. Over a control socket this is
    /// `ControlStatus`-shaped: `state`, `sessionId`,
    /// `settledToolCalls`, `elapsedMs`, `spend`, and the control counts.
    state: Map<String, Value>,
}

async fn status(
    transport: &dyn AcpClientTransport,
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    responder: &BurinHostResponder,
    args: &SessionTargetArgs,
    timeout: Duration,
) -> Result<StatusReceipt> {
    let request_id = transport.request(method::SESSION_LIST, json!({}))?;
    let result = await_response(frames, transport, responder, request_id, timeout)
        .await
        .context("session/list round-trip")?;
    let sessions = result
        .get("sessions")
        .and_then(Value::as_array)
        .ok_or_else(|| anyhow!("session/list response had no sessions array"))?;
    let entry = sessions
        .iter()
        .find(|entry| entry.get("sessionId").and_then(Value::as_str) == Some(&args.session_id))
        .ok_or_else(|| {
            anyhow!(
                "session {} is not registered on this server; session/list returned {} session(s)",
                args.session_id,
                sessions.len()
            )
        })?;
    let state = entry
        .as_object()
        .cloned()
        .ok_or_else(|| anyhow!("session/list entry was not an object"))?;

    Ok(StatusReceipt {
        action: "status",
        method: method::SESSION_LIST,
        session_id: args.session_id.clone(),
        sessions_listed: sessions.len(),
        state,
    })
}

/// Drive one verb over a live run's control socket.
///
/// Deliberately not a second protocol: the frames are built by the same
/// `burin_tui_protocol` helpers the WebSocket path uses, and the receipts are
/// the same structs. What is missing is `start` and `resume`, and their absence
/// is an explicit refusal rather than a silent no-op — a controller told
/// "resumed" by a socket that cannot resume would be reading a fresh start as a
/// restored session, which is exactly the failure `resume_from_checkpoint`
/// exists to catch.
#[cfg(unix)]
fn run_over_control_socket(
    socket: &str,
    timeout: Duration,
    action: &SessionAction,
) -> Result<Value> {
    match action {
        SessionAction::Start(_) => bail!(
            "a run control socket cannot start a session: it belongs to one already-running \
             turn. Start a run with `burin headless agent`, or use --acp-url against a served \
             endpoint."
        ),
        SessionAction::Resume(_) => bail!(
            "a run control socket cannot resume a session: it belongs to one already-running \
             turn and has no checkpoint to restore from. Use --acp-url against a served endpoint."
        ),
        SessionAction::Status(target) => {
            let (state, session_id) = socket_status(socket, timeout, &target.session_id)?;
            Ok(serde_json::to_value(StatusReceipt {
                action: "status",
                method: method::SESSION_LIST,
                session_id,
                sessions_listed: 1,
                state,
            })?)
        }
        SessionAction::Stop(target) => {
            // Read status first so a stop is never sent at a session the caller
            // did not name. Sending it blind would end somebody else's run when
            // a controller reused a stale socket path.
            let (_, session_id) = socket_status(socket, timeout, &target.session_id)?;
            let accepted = socket_call(
                socket,
                timeout,
                method::SESSION_CANCEL,
                session_cancel_params(&session_id),
            )?;
            Ok(serde_json::to_value(StopReceipt {
                action: "stop",
                method: method::SESSION_CANCEL,
                session_id,
                attachment: None,
                // "accepted", not "sent": unlike the served path, the run
                // answers only after its own drain handed the cancel to the VM,
                // so this is a delivery fact rather than a transmission one.
                delivery: if accepted.get("delivery").and_then(Value::as_str) == Some("accepted") {
                    "accepted"
                } else {
                    "sent"
                },
            })?)
        }
        SessionAction::Steer(steer_args) => {
            if steer_args.text.trim().is_empty() {
                bail!("session steer requires non-empty --text");
            }
            let (_, session_id) = socket_status(socket, timeout, &steer_args.session_id)?;
            // The run answers once Harn inserted the steer, with its id.
            let inserted = socket_call(
                socket,
                timeout,
                method::SESSION_PROMPT,
                session_prompt_delivery_params(
                    &session_id,
                    PromptDelivery::Steer,
                    vec![json!({"type": "text", "text": steer_args.text})],
                    None,
                    steer_args.goal.as_deref(),
                ),
            )?;
            let message_id = prompt_delivery_receipt(&inserted)
                .ok_or_else(|| anyhow!("the run's steer receipt had no messageId"))?
                .to_string();
            Ok(serde_json::to_value(SteerReceipt {
                action: "steer",
                method: method::SESSION_PROMPT,
                session_id,
                attachment: None,
                delivery: PromptDelivery::Steer.as_str(),
                message_id,
                status: "inserted",
            })?)
        }
    }
}

/// Read the run's typed status and resolve which session this socket serves.
///
/// `requested` may be `-`, meaning "whichever session this socket serves" — a
/// run control socket carries exactly one, and a controller that just launched
/// the run has no id yet. Any other value must match, or the call is refused:
/// a socket path outlives the run that bound it, and a stop sent at the wrong
/// session ends work nobody asked to end.
#[cfg(unix)]
fn socket_status(
    socket: &str,
    timeout: Duration,
    requested: &str,
) -> Result<(Map<String, Value>, String)> {
    let state = socket_call(socket, timeout, method::SESSION_LIST, json!({}))?
        .as_object()
        .cloned()
        .ok_or_else(|| anyhow!("run control socket returned a non-object status"))?;
    let actual = state.get("sessionId").and_then(Value::as_str);
    match (requested, actual) {
        (_, None) => bail!(
            "the run on this control socket has no session yet (state {:?}); \
             retry once its status reports \"running\"",
            state.get("state").and_then(Value::as_str).unwrap_or("?")
        ),
        (SOCKET_SESSION_WILDCARD, Some(actual)) => {
            let actual = actual.to_string();
            Ok((state, actual))
        }
        (requested, Some(actual)) if requested == actual => {
            let actual = actual.to_string();
            Ok((state, actual))
        }
        (requested, Some(actual)) => bail!(
            "the run on this control socket is session {actual}, not {requested}; \
             refusing to control a session the caller did not name"
        ),
    }
}

/// Session-id placeholder meaning "the one session this control socket serves".
#[cfg(unix)]
const SOCKET_SESSION_WILDCARD: &str = "-";

#[cfg(not(unix))]
fn run_over_control_socket(
    socket: &str,
    _timeout: Duration,
    _action: &SessionAction,
) -> Result<Value> {
    bail!("a run control socket needs a Unix platform; {socket} cannot be reached here")
}

/// One request, one response, over a fresh connection, through the one
/// control-socket client the worker pool also uses.
#[cfg(unix)]
fn socket_call(socket: &str, timeout: Duration, method_name: &str, params: Value) -> Result<Value> {
    burin_tui_host::control_client::call(std::path::Path::new(socket), timeout, method_name, params)
        .map_err(|message| anyhow!(message))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checkpoint_reads_direct_nested_and_replayed_shapes() {
        assert_eq!(checkpoint_event_id(&json!({"lastEventId": 7})), Some(7));
        assert_eq!(
            checkpoint_event_id(&json!({"session": {"_meta": {"harn": {"lastEventId": 9}}}})),
            Some(9)
        );
    }

    #[test]
    fn absent_checkpoint_is_not_a_resume_receipt() {
        assert_eq!(checkpoint_event_id(&json!({"session": {}})), None);
    }

    #[test]
    fn resume_receipt_names_the_checkpoint() {
        let value = serde_json::to_value(ResumeReceipt {
            action: "resume",
            method: method::SESSION_LOAD,
            session_id: "session-42".to_string(),
            resume_from_checkpoint: ResumeCheckpoint { event_id: 73 },
            replayed_count: 4,
        })
        .expect("serialize receipt");

        assert_eq!(value["resumeFromCheckpoint"]["eventId"], json!(73));
        assert_eq!(value["sessionId"], json!("session-42"));
        assert_eq!(value["replayedCount"], json!(4));
    }
}
