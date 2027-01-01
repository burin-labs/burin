//! Shared ACP session bring-up choreography for both TUI surfaces (burin#3754,
//! PR3 of the session-core cutover).
//!
//! The interactive `app` (`main.rs`) and the `headless` engine driver both walk
//! the SAME startup handshake over the shared [`AcpClientTransport`]:
//! `initialize` -> `session/new` (or `session/load`) -> optional
//! `session/set_mode` + a `session/list` verify -> ready. They differ ONLY in
//! configuration (new-vs-load, and whether a mode is forced), so this module
//! owns the single parameterized driver and both surfaces feed it a
//! [`BringUpConfig`].
//!
//! ## Placement (why here and not `session-core`)
//!
//! `burin-tui-session-core` (the pure per-turn reducer) depends ONLY on the
//! harn-free `protocol` + `util` leaves, which keeps it in the fast
//! `default-members` build lane. Bring-up needs [`await_response`], the
//! [`AcpClientTransport`] trait, and the [`HostResponder`] host pump — all owned
//! by THIS crate (`engine`), which links harn. It does NOT touch the
//! `TurnAccumulator` fold at all. So the choreography lives in `engine`, next to
//! the transport it drives, and `session-core` keeps its harn-free dependency
//! set untouched. The driver takes `&dyn AcpClientTransport` (dependency
//! injection), so the concrete harn-linked transport is always supplied by the
//! caller.

use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};
use tokio::sync::mpsc::UnboundedReceiver;

use burin_tui_protocol::{
    initialize_params, load_session_supported, method, prompt_image_supported,
    session_set_mode_params, RenderEvent,
};

use crate::{await_response, decode_frame, AcpClientTransport, HostResponder};

/// Every bring-up round-trip shares this deadline. All call sites used
/// `Duration::from_secs(30)`; keeping it a single module constant removes a
/// config knob no caller varied.
const BRING_UP_DEADLINE: Duration = Duration::from_secs(30);

/// Which startup session the caller wants brought up.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StartupSessionRequest {
    /// Open a brand-new session via `session/new`.
    New,
    /// Restore an existing session via `session/load`.
    Load { session_id: String },
}

/// Configuration that differentiates the two surfaces' bring-up. Everything else
/// in the handshake is identical and lives in [`bring_up`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BringUpConfig {
    /// New session vs restore.
    pub request: StartupSessionRequest,
    /// Bind the selected model through ACP before the first prompt of a new
    /// session. Loads retain their recorded model configuration.
    pub new_session_model: Option<String>,
    /// When `Some(mode)`, force the session into `mode` via `session/set_mode`
    /// and then confirm it stuck with a `session/list` verify (headless
    /// `--approve auto` forces `code`). `None` leaves the session in its default
    /// mode and skips both control requests (the interactive surface).
    pub set_mode: Option<String>,
    /// The environment policy this session's children run under, sent as
    /// `session/new`'s `environmentPolicy`.
    ///
    /// Every surface that opens a NEW session states one. The headless agent
    /// declares a `granted` policy from its prepared-run intent, so its
    /// children see Harn's allowlist plus exactly the names the run named
    /// (bc#8690); the interactive surfaces state `inherited`, because an
    /// operator driving their own editor expects the agent to see the
    /// toolchain their shell exposes.
    ///
    /// `None` with [`StartupSessionRequest::New`] is refused by [`bring_up`]:
    /// leaving the field off resolves to whatever Harn's default is at the
    /// pinned revision, and that default flipped from `inherited` to the
    /// allowlist in harn#8482. A cold [`StartupSessionRequest::Load`] also
    /// opens a runnable session and must declare authority explicitly: durable
    /// history contains no resolved credentials or launcher snapshot.
    pub environment_policy: Option<harn_serve::adapters::acp::AcpSessionEnvironmentConfig>,
    /// Ask Harn to checkpoint the workspace at each prompt and attribute each
    /// tool call's file changes (`workspaceCheckpoint`). Every prompt must then
    /// carry a `messageId`, which names its boundary.
    pub workspace_checkpoint: bool,
}

/// The outcome of a completed bring-up handshake. The caller layers its own
/// surface-specific projection on top (the app builds its `SessionStartup`, the
/// headless driver appends `session/prompt` to [`control_requests`] and runs the
/// turn).
///
/// [`control_requests`]: BroughtUpSession::control_requests
#[derive(Clone, Debug)]
pub struct BroughtUpSession {
    /// The session id: the `sessionId` from `session/new`, or the requested load
    /// id for the restore path. On the restore path the caller may override this
    /// from [`restore_result`](Self::restore_result) if it carries a different
    /// id.
    pub session_id: String,
    /// Whether the initialized runtime advertised canonical ACP session load.
    pub load_session_supported: bool,
    /// Whether the initialized runtime advertised image prompt support.
    pub image_input_supported: bool,
    /// The `session/load` JSON-RPC result (restore path only; `None` for a new
    /// session).
    pub restore_result: Option<Value>,
    /// Non-response frames observed while awaiting the `session/load` response —
    /// the transcript to replay into a restored view. Empty for a new session.
    pub replay_events: Vec<RenderEvent>,
    /// The ordered control-request method labels driven during bring-up, e.g.
    /// `["initialize", "session/new", "session/set_mode:code", "session/list"]`.
    /// `session/prompt` is NOT part of bring-up; the caller appends it.
    pub control_requests: Vec<String>,
    /// The verified live mode id after a `set_mode` + `session/list` verify
    /// (`None` when `set_mode` was not requested).
    pub session_mode_id: Option<String>,
}

/// Drive the shared ACP startup handshake to completion.
///
/// Answers any host requests that race the responses (initialize can trigger a
/// `host/capabilities` probe) via the shared [`await_response`] pump. The
/// transport is injected as `&dyn AcpClientTransport`, so the concrete
/// harn-linked transport is owned by the caller.
/// Mount the responder's extra directories on a new or loaded session. Harn
/// admits each one at the session boundary and refuses the whole request if
/// any is invalid, so a grant never half-applies.
fn mount_additional_directories(params: &mut Value, responder: &dyn HostResponder) {
    let directories = responder.session_additional_directories();
    if !directories.is_empty() {
        params["additionalDirectories"] = Value::from(directories);
    }
}

pub async fn bring_up(
    transport: &dyn AcpClientTransport,
    frames: &mut UnboundedReceiver<String>,
    responder: &dyn HostResponder,
    project_root: &str,
    config: BringUpConfig,
) -> Result<BroughtUpSession> {
    bring_up_with_timeout(
        transport,
        frames,
        responder,
        project_root,
        config,
        BRING_UP_DEADLINE,
    )
    .await
}

/// Drive session bring-up with a caller-selected per-round-trip deadline.
///
/// Interactive callers use [`bring_up`]'s stable default. Remote controllers
/// expose an explicit deadline, so every initialize/new/load/mode response must
/// honor the same typed setting instead of only the final control frame doing
/// so.
pub async fn bring_up_with_timeout(
    transport: &dyn AcpClientTransport,
    frames: &mut UnboundedReceiver<String>,
    responder: &dyn HostResponder,
    project_root: &str,
    config: BringUpConfig,
    round_trip_timeout: Duration,
) -> Result<BroughtUpSession> {
    let mut control_requests = Vec::new();

    // 1) initialize
    control_requests.push("initialize".to_string());
    let init_id = transport.request("initialize", initialize_params())?;
    let initialize_result =
        await_response(frames, transport, responder, init_id, round_trip_timeout)
            .await
            .context("initialize round-trip")?;
    let load_session_supported = load_session_supported(&initialize_result);
    let mut image_input_supported = prompt_image_supported(&initialize_result);

    // 2) session/new or session/load
    let (session_id, restore_result, replay_events) = match &config.request {
        StartupSessionRequest::New => {
            control_requests.push("session/new".to_string());
            // Omission is refused here, at the one seam that sends the
            // request: the policy an omitted field resolves to is Harn's
            // default, which flipped in harn#8482 (bc#8908).
            let policy = config
                .environment_policy
                .as_ref()
                .ok_or_else(|| anyhow!("a new session must state its environment policy"))?;
            let mut params =
                crate::run_authority::session_new_params_with_environment(project_root, policy);
            mount_additional_directories(&mut params, responder);
            if config.workspace_checkpoint
                && burin_tui_util::workspace_trust::allows_project_programs(project_root.as_ref())
            {
                params["workspaceCheckpoint"] = Value::Bool(true);
            }
            let new_id = transport.request("session/new", params)?;
            let new_result =
                await_response(frames, transport, responder, new_id, round_trip_timeout)
                    .await
                    .context("session/new round-trip")?;
            let session_id = new_result
                .get("sessionId")
                .and_then(Value::as_str)
                .map(str::to_string)
                .ok_or_else(|| anyhow!("session/new response had no sessionId"))?;
            if let Some(model) = &config.new_session_model {
                control_requests.push("session/set_config_option:model".to_string());
                let model_id = transport.request(
                    method::SESSION_SET_CONFIG_OPTION,
                    burin_tui_protocol::session_set_config_option_params(
                        &session_id,
                        "model",
                        model,
                    ),
                )?;
                await_response(frames, transport, responder, model_id, round_trip_timeout)
                    .await
                    .context("initial session model round-trip")?;
                if let Some(supported) = transport.selected_model_image_support(model) {
                    image_input_supported = supported;
                }
            }
            (session_id, None, Vec::new())
        }
        StartupSessionRequest::Load { session_id } => {
            if !load_session_supported {
                return Err(anyhow!(
                    "Harn runtime does not advertise loadSession; cannot continue {session_id}"
                ));
            }
            let policy = config
                .environment_policy
                .as_ref()
                .ok_or_else(|| anyhow!("a loaded session must state its environment policy"))?;
            control_requests.push("session/load".to_string());
            let mut params = crate::run_authority::session_load_params_with_environment(
                session_id,
                project_root,
                policy,
            );
            mount_additional_directories(&mut params, responder);
            if config.workspace_checkpoint
                && burin_tui_util::workspace_trust::allows_project_programs(project_root.as_ref())
            {
                params["workspaceCheckpoint"] = Value::Bool(true);
            }
            let load_id = transport.request(method::SESSION_LOAD, params)?;
            let (result, replay_events) =
                await_load_response(frames, transport, responder, load_id, round_trip_timeout)
                    .await?;
            (session_id.clone(), Some(result), replay_events)
        }
    };

    // 3) optional session/set_mode + session/list verify
    let session_mode_id = match &config.set_mode {
        Some(mode) => {
            control_requests.push(format!("session/set_mode:{mode}"));
            let mode_id = transport.request(
                "session/set_mode",
                session_set_mode_params(&session_id, mode),
            )?;
            await_response(frames, transport, responder, mode_id, round_trip_timeout)
                .await
                .with_context(|| format!("session/set_mode {mode} round-trip"))?;

            control_requests.push("session/list".to_string());
            let list_id = transport.request("session/list", json!({}))?;
            let list_result =
                await_response(frames, transport, responder, list_id, round_trip_timeout)
                    .await
                    .with_context(|| format!("session/list after session/set_mode {mode}"))?;
            let live_mode = current_mode_from_session_list(&list_result, &session_id)
                .ok_or_else(|| anyhow!("session/list did not include session {session_id}"))?;
            if &live_mode != mode {
                return Err(anyhow!(
                    "session/set_mode {mode} did not stick for session {session_id}: \
                     live mode is {live_mode}"
                ));
            }
            Some(live_mode)
        }
        None => None,
    };

    Ok(BroughtUpSession {
        session_id,
        load_session_supported,
        image_input_supported,
        restore_result,
        replay_events,
        control_requests,
        session_mode_id,
    })
}

/// Await the `session/load` response while capturing every non-response frame as
/// a replay event (the restored transcript). Host requests that race the load
/// response are pumped through the same [`HostResponder`].
pub(crate) async fn await_load_response(
    frames: &mut UnboundedReceiver<String>,
    transport: &dyn AcpClientTransport,
    responder: &dyn HostResponder,
    want_id: u64,
    deadline: Duration,
) -> Result<(Value, Vec<RenderEvent>)> {
    let expires_at = tokio::time::Instant::now() + deadline;
    let mut replay_events = Vec::new();
    loop {
        let raw = match tokio::time::timeout_at(expires_at, frames.recv()).await {
            Ok(Some(raw)) => raw,
            Ok(None) => {
                return Err(anyhow!(
                    "engine frame stream closed before session/load response id={want_id}"
                ));
            }
            Err(_) => {
                return Err(anyhow!(
                    "timed out waiting for session/load response id={want_id}"
                ))
            }
        };
        match decode_frame(&raw) {
            RenderEvent::Response { id, result } if id.as_u64() == Some(want_id) => {
                return Ok((result, replay_events));
            }
            RenderEvent::Error {
                id,
                code,
                message,
                data,
            } if id.as_u64() == Some(want_id) => {
                // The same typed refusal `await_response` returns, so a resume
                // (`--continue`) names the accepted methods too (bc#6538).
                if let Some(refusal) =
                    crate::auth_required::AcpAuthRequired::from_error(code, &message, data.as_ref())
                {
                    return Err(refusal.into());
                }
                return Err(anyhow!("session/load error [{code}]: {message}"));
            }
            RenderEvent::HostRequest { id, method, params } => {
                transport.pump_host_request(responder, id, &method, &params)?;
            }
            RenderEvent::EngineExited { reason } => {
                return Err(anyhow!(
                    "engine exited before session/load response id={want_id}: {}",
                    reason.unwrap_or_else(|| "clean stop".to_string())
                ));
            }
            event => replay_events.push(event),
        }
    }
}

/// The live mode id a `session/list` result reports for `session_id`, tolerating
/// its absence. Shared by the `set_mode` verify above.
fn current_mode_from_session_list(result: &Value, session_id: &str) -> Option<String> {
    result
        .get("sessions")?
        .as_array()?
        .iter()
        .find(|session| session.get("sessionId").and_then(Value::as_str) == Some(session_id))
        .and_then(|session| session.get("currentModeId"))
        .and_then(Value::as_str)
        .map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{HostResponse, LocalHostResponder, Transport};
    use serde_json::Map;
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::{Arc, Mutex};
    use tokio::sync::mpsc::{self, UnboundedSender};

    /// A transport with no engine thread: it records each outbound request
    /// method in order and, on `send`, immediately pushes a canned response
    /// frame back onto the inbound `frames` channel so `await_response` settles.
    /// This makes the bring-up choreography observable as an ordered method log
    /// without a live harn engine.
    struct MockTransport {
        next_id: AtomicU64,
        methods: Arc<Mutex<Vec<String>>>,
        params: Mutex<Vec<Value>>,
        frames_tx: UnboundedSender<String>,
        session_id: String,
        advertise_load: bool,
    }

    impl MockTransport {
        fn canned_result(&self, method: &str, _params: &Value) -> Value {
            match method {
                "initialize" => {
                    let mut caps = Map::new();
                    caps.insert("loadSession".to_string(), json!(self.advertise_load));
                    json!({ "protocolVersion": 1, "agentCapabilities": caps })
                }
                "session/new" => json!({ "sessionId": self.session_id }),
                "session/load" => json!({ "sessionId": self.session_id }),
                "session/set_config_option" => json!({}),
                "session/set_mode" => json!({}),
                "session/list" => json!({
                    "sessions": [
                        { "sessionId": self.session_id, "currentModeId": "code" }
                    ]
                }),
                other => panic!("unexpected bring-up method {other}"),
            }
        }
    }

    impl Transport for MockTransport {
        fn send(&self, request: Value) -> Result<()> {
            let method = request["method"]
                .as_str()
                .expect("request frame has a method")
                .to_string();
            let id = request["id"].clone();
            let result = self.canned_result(&method, &request["params"]);
            self.params.lock().unwrap().push(request["params"].clone());
            self.methods
                .lock()
                .expect("methods mutex")
                .push(method.clone());
            let response = if method == "session/set_config_option"
                && request["params"]["value"] == "rejected:model"
            {
                json!({ "jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": "model refused"} })
            } else {
                json!({ "jsonrpc": "2.0", "id": id, "result": result })
            };
            self.frames_tx
                .send(response.to_string())
                .expect("push canned response frame");
            Ok(())
        }

        fn take_frames(&mut self) -> Option<UnboundedReceiver<String>> {
            None
        }
    }

    impl AcpClientTransport for MockTransport {
        fn next_id(&self) -> u64 {
            self.next_id.fetch_add(1, Ordering::Relaxed)
        }
    }

    struct NoopResponder;
    impl HostResponder for NoopResponder {
        fn respond(&self, _method: &str, _params: &Value) -> HostResponse {
            LocalHostResponder::new().respond(_method, _params)
        }
    }

    fn harness(
        advertise_load: bool,
    ) -> (
        MockTransport,
        UnboundedReceiver<String>,
        Arc<Mutex<Vec<String>>>,
    ) {
        let (frames_tx, frames_rx) = mpsc::unbounded_channel::<String>();
        let methods = Arc::new(Mutex::new(Vec::new()));
        let transport = MockTransport {
            next_id: AtomicU64::new(1),
            methods: methods.clone(),
            params: Mutex::new(Vec::new()),
            frames_tx,
            session_id: "sess-mock".to_string(),
            advertise_load,
        };
        (transport, frames_rx, methods)
    }

    #[tokio::test]
    async fn new_session_drives_initialize_then_session_new() {
        let (transport, mut frames, methods) = harness(false);
        let brought = bring_up(
            &transport,
            &mut frames,
            &NoopResponder,
            "/proj",
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: None,
                set_mode: None,
                environment_policy: Some(crate::inherited_session_environment()),
            },
        )
        .await
        .expect("bring up new session");

        assert_eq!(brought.control_requests, vec!["initialize", "session/new"]);
        assert_eq!(
            *methods.lock().unwrap(),
            vec!["initialize", "session/new"],
            "wire methods match the recorded control requests"
        );
        assert_eq!(brought.session_id, "sess-mock");
        assert_eq!(brought.session_mode_id, None);
        assert!(brought.restore_result.is_none());
        assert!(brought.replay_events.is_empty());
    }

    #[tokio::test]
    async fn refused_initial_model_stops_before_mode_or_prompt() {
        let (transport, mut frames, methods) = harness(false);
        let error = bring_up(
            &transport,
            &mut frames,
            &NoopResponder,
            "/proj",
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: Some("rejected:model".into()),
                set_mode: Some("code".into()),
                environment_policy: Some(crate::inherited_session_environment()),
            },
        )
        .await
        .expect_err("a refused model must not silently use a default");
        assert!(format!("{error:#}").contains("model refused"));
        assert_eq!(
            *methods.lock().unwrap(),
            vec!["initialize", "session/new", "session/set_config_option"]
        );
    }

    #[tokio::test]
    async fn a_new_session_without_an_environment_policy_is_refused_before_the_request() {
        // Negative control for the seam above: an omitted policy would have
        // resolved to Harn's default, which flipped in harn#8482 (bc#8908).
        let (transport, mut frames, methods) = harness(false);
        let error = bring_up(
            &transport,
            &mut frames,
            &NoopResponder,
            "/proj",
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: None,
                set_mode: None,
                environment_policy: None,
            },
        )
        .await
        .expect_err("omission must be refused");
        assert!(
            error
                .to_string()
                .contains("must state its environment policy"),
            "unexpected error: {error}"
        );
        assert_eq!(
            *methods.lock().unwrap(),
            vec!["initialize"],
            "session/new must never be sent without a policy"
        );
    }

    #[test]
    fn session_new_params_carry_the_policy_harn_serializes() {
        let params = crate::run_authority::session_new_params_with_environment(
            "/proj",
            &crate::inherited_session_environment(),
        );
        assert_eq!(params["cwd"], "/proj");
        assert_eq!(params["environmentPolicy"]["kind"], "inherited");
    }

    #[tokio::test]
    async fn code_mode_new_session_sets_mode_and_verifies_via_list() {
        let (transport, mut frames, methods) = harness(false);
        let brought = bring_up(
            &transport,
            &mut frames,
            &NoopResponder,
            "/proj",
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: None,
                set_mode: Some("code".to_string()),
                environment_policy: Some(crate::inherited_session_environment()),
            },
        )
        .await
        .expect("bring up code-mode session");

        assert_eq!(
            brought.control_requests,
            vec![
                "initialize",
                "session/new",
                "session/set_mode:code",
                "session/list"
            ]
        );
        // The wire-method log carries the bare `session/set_mode`, while the
        // control-request label annotates it with the mode (`:code`).
        assert_eq!(
            *methods.lock().unwrap(),
            vec![
                "initialize",
                "session/new",
                "session/set_mode",
                "session/list"
            ]
        );
        assert_eq!(brought.session_mode_id, Some("code".to_string()));
    }

    #[tokio::test]
    async fn load_session_drives_initialize_then_session_load() {
        let (transport, mut frames, methods) = harness(true);
        let brought = bring_up(
            &transport,
            &mut frames,
            &NoopResponder,
            "/proj",
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::Load {
                    session_id: "sess-mock".to_string(),
                },
                new_session_model: Some("startup:must-not-override".into()),
                set_mode: None,
                environment_policy: Some(harn_serve::adapters::acp::AcpSessionEnvironmentConfig {
                    kind: harn_vm::security::EnvironmentPolicyKind::Isolated,
                    grants: Vec::new(),
                }),
            },
        )
        .await
        .expect("bring up loaded session");

        assert_eq!(brought.control_requests, vec!["initialize", "session/load"]);
        assert_eq!(*methods.lock().unwrap(), brought.control_requests);
        assert!(brought.restore_result.is_some());
        assert!(brought.load_session_supported);
        assert_eq!(
            transport.params.lock().unwrap()[1],
            json!({
                "sessionId": "sess-mock", "cwd": "/proj",
                "mcpServers": [],
                "environmentPolicy": {"kind": "isolated"},
            }),
            "the actual outgoing Load must project the supplied authority",
        );
    }

    #[tokio::test]
    async fn load_without_declared_authority_refuses_before_sending_load() {
        let (transport, mut frames, methods) = harness(true);
        let error = bring_up(
            &transport,
            &mut frames,
            &NoopResponder,
            "/proj",
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::Load {
                    session_id: "sess-mock".into(),
                },
                new_session_model: None,
                set_mode: None,
                environment_policy: None,
            },
        )
        .await
        .expect_err("missing authority must not send Load");
        assert!(error.to_string().contains("environment policy"));
        assert_eq!(*methods.lock().unwrap(), vec!["initialize"]);
    }

    #[test]
    fn extracts_current_mode_from_session_list() {
        let result = json!({
            "sessions": [
                { "sessionId": "s1", "currentModeId": "ask" },
                { "sessionId": "s2", "currentModeId": "code" }
            ]
        });
        assert_eq!(
            current_mode_from_session_list(&result, "s2").as_deref(),
            Some("code")
        );
    }

    #[test]
    fn ignores_noncanonical_mode_metadata() {
        let result = json!({
            "sessions": [
                { "sessionId": "s1", "_meta": { "harn": { "currentModeId": "architect" } } }
            ]
        });
        assert_eq!(
            current_mode_from_session_list(&result, "s1").as_deref(),
            None
        );
    }

    #[tokio::test]
    async fn load_without_advertised_support_is_rejected_after_initialize() {
        let (transport, mut frames, methods) = harness(false);
        let err = bring_up(
            &transport,
            &mut frames,
            &NoopResponder,
            "/proj",
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::Load {
                    session_id: "sess-mock".to_string(),
                },
                new_session_model: None,
                set_mode: None,
                environment_policy: None,
            },
        )
        .await
        .expect_err("load must be rejected when unsupported");
        assert!(err.to_string().contains("loadSession"));
        // Only `initialize` should have been sent — we refuse before `session/load`.
        assert_eq!(*methods.lock().unwrap(), vec!["initialize"]);
    }
}
