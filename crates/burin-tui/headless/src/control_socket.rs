//! The control endpoint a live one-shot `burin headless agent` run exposes.
//!
//! # The gap this closes
//!
//! [`crate::control_events`] gave headless a mid-run stop and steer, but only
//! ones *declared before the run started* and fired at a settled tool-call
//! threshold. [`crate::interrupt`] added a real operator stop, but only from
//! the signal of a process that shares a terminal or a pid. Neither lets
//! another process on the machine — a fleet controller, a supervisor, an eval
//! driver — stop or steer a run it did not launch. A sidecar packet was a
//! one-shot process nobody could interrupt.
//!
//! [Remote session control](../../../../docs/design/remote-session-control.md)
//! already decided the vocabulary: the five verbs are ACP frames, and a remote
//! controller "emits the *same* frames the TUI keyboard emits. Only the trigger
//! differs." What was missing was a way to *reach* a run that is not served by
//! `burin headless serve`. This module adds that reach and nothing else.
//!
//! # What it is, precisely
//!
//! A Unix domain socket carrying the same JSON-RPC ACP frames, one request per
//! line, one response per line. It is a **transport for the decided frames**,
//! not a fourth control protocol:
//!
//! | Verb | Frame accepted here | Effect |
//! | --- | --- | --- |
//! | stop | `session/cancel` | the notification [`crate::interrupt::StopWatch`] already sends on SIGINT |
//! | steer | `session/prompt`, `delivery: "steer"` | the delivery prompt `--control-events` already sends at a threshold; answered with its `messageId` once Harn inserts it |
//! | status | `session/list` | the run's own typed progress, answered locally |
//! | answer | a JSON-RPC response whose `id` is a pending ask's `requestId` | allows that one call when `result.outcome` is `"allow"`, refuses it otherwise ([`crate::control_asks`]) |
//!
//! Method constants come from [`burin_tui_protocol::method`] and the steer wire
//! word from [`PromptDelivery`], so no string here is spelled inline. `start` and `resume` are deliberately absent: this socket belongs to
//! one already-running turn, and a run cannot start or reload itself. A
//! controller that needs those uses the served endpoint.
//!
//! # Fail-closed parsing
//!
//! Harn rejects a `delivery` it does not advertise. This surface is stricter:
//! only `steer` is served, and an **absent** delivery is an error too, because
//! a plain `session/prompt` would start a new turn rather than redirect this
//! one. A socket that defaulted it would let a controller believe it steered
//! when it did something else, which is the exact "absence reads as success"
//! failure the receipts exist to prevent. The removed `session/inject` is
//! refused like any other method this socket does not serve.
//!
//! # Status is typed, and says when it does not know
//!
//! [`ControlStatus`] reports the run's state, session id, settled tool calls,
//! elapsed wall clock, and the live fired/pending control counts. `state` is
//! `starting` until the ACP session id exists, so a controller can tell "not
//! addressable yet" from "running and quiet" instead of reading an absent
//! session id as a finished run.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::{bail, Context, Result};
use burin_tui_protocol::{method, PromptDelivery};
use serde::Serialize;
use serde_json::{json, Value};
use tokio::sync::{mpsc, oneshot};

#[cfg(unix)]
use crate::control_asks::{decision_from_response, STOPPED};
pub use crate::control_asks::{AskBroker, PendingAsk};
#[cfg(unix)]
use burin_tui_host::ForwardedDecision;

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
#[cfg(unix)]
use tokio::net::{UnixListener, UnixStream};

/// One control a remote controller asked this run to perform.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemoteControlKind {
    Stop,
    Steer,
    /// Move the run's live spend ceiling: the worker pool's re-divide of one
    /// shared ceiling among the workers it started.
    SetBudget,
}

impl RemoteControlKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Stop => "stop",
            Self::Steer => "steer",
            Self::SetBudget => "set_budget",
        }
    }

    pub fn method(self) -> &'static str {
        match self {
            Self::Stop => method::SESSION_CANCEL,
            Self::Steer => method::SESSION_PROMPT,
            Self::SetBudget => method::SESSION_SET_BUDGET,
        }
    }
}

/// A control that arrived on the socket, plus the channel its ack goes back on.
pub struct RemoteControl {
    pub kind: RemoteControlKind,
    /// The steered instruction. Always `Some` for a steer, always `None` for a
    /// stop; both are enforced when the frame is parsed.
    pub text: Option<String>,
    /// The controller's `messageId` for a steer, which Harn honors and
    /// answers with on insertion.
    pub message_id: Option<String>,
    pub goal: Option<harn_session_store::ControlGoal>,
    /// The new spend ceiling in USD. Always `Some` for a set-budget control,
    /// always `None` otherwise.
    pub budget_usd: Option<f64>,
    ack: Option<oneshot::Sender<Result<Value, String>>>,
}

impl RemoteControl {
    /// Answer the controller. Dropping without answering closes its read with
    /// no response, which the client reports as an unanswered control rather
    /// than a delivered one.
    #[cfg_attr(not(unix), allow(dead_code))]
    pub fn ack(&mut self, result: Result<Value, String>) {
        if let Some(sender) = self.ack.take() {
            let _ = sender.send(result);
        }
    }
}

/// Live, typed progress for one run, readable while the turn is in flight.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ControlStatus {
    /// `starting` before the ACP session exists, `running` while a turn is in
    /// flight, `stopping` after a stop was accepted, `finished` once the
    /// session can no longer be controlled.
    ///
    /// `idle` is the interactive case the one-shot vocabulary had no word for:
    /// the session exists and will accept a steer, but nothing is running. A
    /// long-lived session spends most of its life there, and reporting
    /// `running` throughout tells a controller there is live work to stop when
    /// there is none. Reporting `finished` instead would be the opposite lie,
    /// since the session is still there and still steerable.
    pub state: &'static str,
    /// `None` only while `state == "starting"`.
    pub session_id: Option<String>,
    /// Tool calls that have reached a terminal status so far. This is the same
    /// count the declared control plan triggers on.
    ///
    /// Absent, not zero, on a surface that never publishes it. A measured zero
    /// and no measurement are different facts, and a controller reading a
    /// hardcoded zero would believe a busy session had done nothing.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub settled_tool_calls: Option<u64>,
    pub elapsed_ms: u64,
    /// Controls this socket has accepted, of either kind.
    pub remote_controls_accepted: u64,
    /// Declared control events still waiting for their threshold. Non-zero at
    /// the terminal means a declared control never fired.
    ///
    /// Absent outside a run that declared a control plan, which is a headless
    /// concept: the interactive surface has no such plan to be pending on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub declared_controls_pending: Option<u64>,
    /// Spend after the latest completed model call. Absent until one reports,
    /// so a run that has not priced anything yet never reads as `$0`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub spend: Option<SpendStatus>,
    /// Approval asks waiting for this controller's answer, oldest first. An
    /// empty list is a measured "none waiting". Absent on a surface that does
    /// not forward asks (the interactive TUI, where a person answers them).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_asks: Option<Vec<PendingAsk>>,
}

/// What the run has spent so far, and whether that figure is the whole cost.
#[derive(Debug, Clone, Copy, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SpendStatus {
    /// The priced sum. A floor when `complete` is false.
    pub known_cost_usd: f64,
    /// False when any call had no price, so `known_cost_usd` undercounts.
    pub complete: bool,
    pub model_calls: u64,
}

/// Shared status cell. Cheap atomics for the counters that update per frame,
/// a mutex only for the two rarely-written strings.
#[derive(Debug)]
struct EndpointState {
    started: std::time::Instant,
    state: Mutex<&'static str>,
    session_id: Mutex<Option<String>>,
    settled_tool_calls: AtomicU64,
    /// Whether anything has ever published the count beside this flag. Without
    /// it a surface that does not measure tool calls is indistinguishable from
    /// one that measured none.
    settled_measured: AtomicBool,
    accepted: AtomicU64,
    declared_pending: AtomicU64,
    declared_measured: AtomicBool,
    spend: Mutex<Option<SpendStatus>>,
    asks: Option<Arc<AskBroker>>,
}

impl EndpointState {
    fn snapshot(&self) -> ControlStatus {
        ControlStatus {
            state: *self.state.lock().expect("control status state lock"),
            session_id: self
                .session_id
                .lock()
                .expect("control status session lock")
                .clone(),
            settled_tool_calls: self
                .settled_measured
                .load(Ordering::Relaxed)
                .then(|| self.settled_tool_calls.load(Ordering::Relaxed)),
            elapsed_ms: self.started.elapsed().as_millis() as u64,
            remote_controls_accepted: self.accepted.load(Ordering::Relaxed),
            declared_controls_pending: self
                .declared_measured
                .load(Ordering::Relaxed)
                .then(|| self.declared_pending.load(Ordering::Relaxed)),
            spend: *self.spend.lock().expect("control status spend lock"),
            pending_asks: self.asks.as_ref().map(|asks| asks.pending()),
        }
    }
}

/// The handle the driver keeps: publish progress, take the next control.
///
/// Cloneable because the run's runtime config is cloned per relocation attempt;
/// every clone addresses the one bound socket.
#[derive(Clone)]
pub struct ControlHandle {
    state: Arc<EndpointState>,
    inbox: Arc<Mutex<Option<mpsc::UnboundedReceiver<RemoteControl>>>>,
    path: PathBuf,
    /// Kept only for its `Drop`: the last clone tears the endpoint down.
    #[allow(dead_code)]
    accept: Arc<AcceptTask>,
}

impl std::fmt::Debug for ControlHandle {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("ControlHandle")
            .field("path", &self.path)
            .finish_non_exhaustive()
    }
}

impl ControlHandle {
    pub fn socket_path(&self) -> &Path {
        &self.path
    }

    /// Name the ACP session once bring-up produced it. Until this is called the
    /// status reads `starting`, so a controller never mistakes a run that is
    /// not yet addressable for one that already ended.
    pub fn publish_session(&self, session_id: &str) {
        *self
            .state
            .session_id
            .lock()
            .expect("control status session lock") = Some(session_id.to_string());
        *self.state.state.lock().expect("control status state lock") = "running";
    }

    pub fn publish_settled_tool_calls(&self, settled: u64) {
        self.state
            .settled_tool_calls
            .store(settled, Ordering::Relaxed);
        self.state.settled_measured.store(true, Ordering::Relaxed);
    }

    pub fn publish_declared_pending(&self, pending: u64) {
        self.state
            .declared_pending
            .store(pending, Ordering::Relaxed);
        self.state.declared_measured.store(true, Ordering::Relaxed);
    }

    pub fn publish_spend(&self, spend: SpendStatus) {
        *self.state.spend.lock().expect("control status spend lock") = Some(spend);
    }

    /// A turn is in flight on the session already published.
    ///
    /// Separate from [`ControlHandle::publish_session`] because a long-lived
    /// session changes turn state many times without its identity changing.
    pub fn publish_running(&self) {
        *self.state.state.lock().expect("control status state lock") = "running";
    }

    /// The session exists and no turn is in flight.
    pub fn publish_idle(&self) {
        *self.state.state.lock().expect("control status state lock") = "idle";
    }

    pub fn publish_stopping(&self) {
        *self.state.state.lock().expect("control status state lock") = "stopping";
    }

    pub fn publish_finished(&self) {
        *self.state.state.lock().expect("control status state lock") = "finished";
    }

    pub fn record_accepted(&self) {
        self.state.accepted.fetch_add(1, Ordering::Relaxed);
    }

    pub fn status(&self) -> ControlStatus {
        self.state.snapshot()
    }

    /// Take the inbox for the turn that will race it at its frame-receive
    /// point. Returns `None` on a second call: only one drain owns the stream.
    pub fn take_inbox(&self) -> Option<mpsc::UnboundedReceiver<RemoteControl>> {
        self.inbox.lock().expect("control inbox lock").take()
    }
}

/// Longest control-socket path that binds everywhere Burin runs.
///
/// A Unix socket address is a fixed-size struct, so the path has a hard byte
/// ceiling: 104 on macOS and the BSDs, 108 on Linux, both including the
/// trailing NUL. The smaller one is used so a path that works on the
/// developer's Mac also works on a Linux runner, rather than failing only
/// there.
pub const MAX_SOCKET_PATH_BYTES: usize = 103;

/// Refuse an unbindable path at the command boundary.
///
/// Called before the run prepares anything, because the kernel's own refusal
/// arrives from `bind` — after model resolution, workspace preparation, and the
/// run-authority envelope — where it reads as a late executor failure rather
/// than as the argument mistake it is.
pub fn check_path(path: &Path) -> Result<()> {
    let length = path.as_os_str().as_encoded_bytes().len();
    if length > MAX_SOCKET_PATH_BYTES {
        // Do not offer `$TMPDIR` as the example. On macOS it is already about
        // 49 bytes before anything is added to it, so it is the usual reason a
        // path arrives here over the ceiling, and the old wording pointed the
        // operator back at the directory that caused the refusal.
        // Tagged as a usage error so the command exits with `exit::USAGE`:
        // the refusal is about the argument, not about the run.
        bail!(
            "[usage] --control-socket path is {length} bytes; a Unix socket path must be at most \
             {MAX_SOCKET_PATH_BYTES}, because the kernel's socket address is a fixed-size \
             struct. Refused: {}. Choose a short absolute path such as /tmp/burin-run.sock; \
             on macOS $TMPDIR alone spends about half the ceiling.",
            path.display()
        );
    }
    Ok(())
}

/// Bind the run's control socket and start accepting controllers.
///
/// Refuses an occupied path rather than unlinking it: a live run's socket is
/// the only thing that can be there, and stealing it would leave that run
/// uncontrollable while reading as success here. A stale socket from a dead
/// run fails its connect probe and is replaced.
///
/// Must be called from inside a tokio runtime; the accept loop is spawned onto
/// it and is aborted when the last [`ControlHandle`] clone drops.
pub fn bind(path: &Path) -> Result<ControlHandle> {
    bind_with_asks(path, None)
}

/// [`bind`], also serving the approval asks `asks` parks: they are listed in
/// `session/list` status and answered by a JSON-RPC response frame whose `id`
/// is the ask's `requestId`. A stop accepted here refuses every waiting ask.
#[cfg(unix)]
pub fn bind_with_asks(path: &Path, asks: Option<Arc<AskBroker>>) -> Result<ControlHandle> {
    check_path(path)?;
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("create control socket directory {}", parent.display()))?;
        }
    }
    if path.exists() {
        match std::os::unix::net::UnixStream::connect(path) {
            Ok(_) => bail!(
                "control socket {} is already served by a live run; \
                 choose another --control-socket path",
                path.display()
            ),
            Err(_) => std::fs::remove_file(path)
                .with_context(|| format!("remove stale control socket {}", path.display()))?,
        }
    }
    let listener = UnixListener::bind(path)
        .with_context(|| format!("bind control socket {}", path.display()))?;
    // The socket is a control channel for this operator's run: nobody else on
    // a shared machine gets to stop it.
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))
        .with_context(|| format!("restrict control socket {}", path.display()))?;

    let state = Arc::new(EndpointState {
        started: std::time::Instant::now(),
        state: Mutex::new("starting"),
        session_id: Mutex::new(None),
        settled_tool_calls: AtomicU64::new(0),
        settled_measured: AtomicBool::new(false),
        accepted: AtomicU64::new(0),
        declared_pending: AtomicU64::new(0),
        declared_measured: AtomicBool::new(false),
        spend: Mutex::new(None),
        asks,
    });
    let (sender, inbox) = mpsc::unbounded_channel();
    let accept_state = Arc::clone(&state);
    let accept_task = tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                return;
            };
            let connection_state = Arc::clone(&accept_state);
            let connection_sender = sender.clone();
            tokio::spawn(async move {
                let _ = serve_connection(stream, connection_state, connection_sender).await;
            });
        }
    });

    Ok(ControlHandle {
        state,
        inbox: Arc::new(Mutex::new(Some(inbox))),
        path: path.to_path_buf(),
        accept: Arc::new(AcceptTask {
            task: accept_task,
            path: path.to_path_buf(),
        }),
    })
}

/// Windows has no Unix domain socket, and Burin does not ship a second control
/// transport to cover it. Refusing here is the honest answer: a run that
/// silently ignored `--control-socket` would look controllable and never
/// answer a control.
#[cfg(not(unix))]
pub fn bind_with_asks(path: &Path, _asks: Option<Arc<AskBroker>>) -> Result<ControlHandle> {
    bail!(
        "a run control socket needs a Unix platform; {} cannot be bound here",
        path.display()
    )
}

/// Aborts the accept loop and unlinks the socket when the last handle clone
/// drops, so a finished run never leaves a path that answers a connect probe
/// and makes the next `bind` refuse.
#[derive(Debug)]
struct AcceptTask {
    task: tokio::task::JoinHandle<()>,
    path: PathBuf,
}

impl Drop for AcceptTask {
    fn drop(&mut self) {
        self.task.abort();
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Unlink a socket path. The handle's own teardown does this; exposed so a
/// command that binds and then fails before the turn can clean up too.
pub fn unlink(path: &Path) {
    let _ = std::fs::remove_file(path);
}

#[cfg(unix)]
async fn serve_connection(
    stream: UnixStream,
    state: Arc<EndpointState>,
    sender: mpsc::UnboundedSender<RemoteControl>,
) -> Result<()> {
    let (read_half, mut write_half) = stream.into_split();
    let mut lines = BufReader::new(read_half).lines();
    while let Some(line) = lines.next_line().await? {
        if line.trim().is_empty() {
            continue;
        }
        let response = handle_request(&line, &state, &sender).await;
        let mut encoded = serde_json::to_string(&response)?;
        encoded.push('\n');
        write_half.write_all(encoded.as_bytes()).await?;
        write_half.flush().await?;
    }
    Ok(())
}

#[cfg(unix)]
async fn handle_request(
    line: &str,
    state: &Arc<EndpointState>,
    sender: &mpsc::UnboundedSender<RemoteControl>,
) -> Value {
    let request: Value = match serde_json::from_str(line) {
        Ok(value) => value,
        Err(error) => return error_frame(Value::Null, -32700, &format!("parse error: {error}")),
    };
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let Some(method_name) = request.get("method").and_then(Value::as_str) else {
        if request.get("result").is_some() || request.get("error").is_some() {
            return answer_ask(id, &request, state);
        }
        return error_frame(id, -32600, "request had no method");
    };

    match method_name {
        method::SESSION_LIST => {
            let status = state.snapshot();
            match serde_json::to_value(&status) {
                Ok(value) => result_frame(id, value),
                Err(error) => error_frame(id, -32603, &format!("encode status: {error}")),
            }
        }
        method::SESSION_CANCEL => {
            dispatch(
                id,
                sender,
                state,
                RemoteControlKind::Stop,
                Payload::default(),
            )
            .await
        }
        method::SESSION_PROMPT => {
            let params = request.get("params").cloned().unwrap_or(Value::Null);
            match parse_steer(&params) {
                Ok((text, message_id, goal)) => {
                    dispatch(
                        id,
                        sender,
                        state,
                        RemoteControlKind::Steer,
                        Payload {
                            text: Some(text),
                            message_id,
                            goal,
                            budget_usd: None,
                        },
                    )
                    .await
                }
                Err(message) => error_frame(id, -32602, &message),
            }
        }
        method::SESSION_SET_BUDGET => {
            let budget = request
                .pointer("/params/llm_cost_usd")
                .and_then(Value::as_f64)
                .filter(|usd| usd.is_finite() && *usd >= 0.0);
            match budget {
                Some(usd) => {
                    dispatch(
                        id,
                        sender,
                        state,
                        RemoteControlKind::SetBudget,
                        Payload {
                            budget_usd: Some(usd),
                            ..Payload::default()
                        },
                    )
                    .await
                }
                None => error_frame(
                    id,
                    -32602,
                    "session/set_budget requires a non-negative `llm_cost_usd`",
                ),
            }
        }
        other => error_frame(
            id,
            -32601,
            &format!(
                "{other} is not a control this run serves; \
                 accepted: {}, {}, {}, {}",
                method::SESSION_CANCEL,
                method::SESSION_PROMPT,
                method::SESSION_SET_BUDGET,
                method::SESSION_LIST
            ),
        ),
    }
}

/// Read the steered text and the controller's message id out of a
/// `session/prompt` delivery, fail-closed on the delivery.
#[cfg_attr(not(unix), allow(dead_code))]
fn parse_steer(
    params: &Value,
) -> Result<
    (
        String,
        Option<String>,
        Option<harn_session_store::ControlGoal>,
    ),
    String,
> {
    let steer = PromptDelivery::Steer.as_str();
    match params.get("delivery").and_then(Value::as_str) {
        Some(delivery) if delivery == steer => {}
        Some(other) => {
            return Err(format!(
                "session/prompt delivery {other:?} is not served on a run control socket; \
                 only {steer:?} reaches the running turn"
            ))
        }
        None => {
            return Err(
                "session/prompt on a run control socket requires delivery \"steer\"".to_string(),
            )
        }
    }
    // `prompt` is the key `burin_tui_protocol::session_prompt_delivery_params`
    // writes. Reading anything else here lets the parser drift from the one
    // builder every surface uses; `a_frame_from_the_shared_builder_parses`
    // pins them together.
    let text: String = params
        .get("prompt")
        .and_then(Value::as_array)
        .map(|blocks| {
            blocks
                .iter()
                .filter_map(|block| block.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("")
        })
        .unwrap_or_default();
    if text.trim().is_empty() {
        return Err("a steer requires non-empty text in its `prompt` blocks".to_string());
    }
    let message_id = params
        .get("messageId")
        .and_then(Value::as_str)
        .map(str::to_string);
    let goal = params
        .pointer("/_meta/harn/goal")
        .filter(|value| !value.is_null())
        .map(harn_session_store::ControlGoal::parse)
        .transpose()?;
    Ok((text, message_id, goal))
}

/// What a control carries besides its kind; see [`RemoteControl`].
#[derive(Default)]
#[cfg_attr(not(unix), allow(dead_code))]
struct Payload {
    text: Option<String>,
    message_id: Option<String>,
    goal: Option<harn_session_store::ControlGoal>,
    budget_usd: Option<f64>,
}

#[cfg(unix)]
async fn dispatch(
    id: Value,
    sender: &mpsc::UnboundedSender<RemoteControl>,
    state: &Arc<EndpointState>,
    kind: RemoteControlKind,
    payload: Payload,
) -> Value {
    let Payload {
        text,
        message_id,
        goal,
        budget_usd,
    } = payload;
    if state.session_id.lock().expect("session lock").is_none() {
        return error_frame(
            id,
            -32002,
            "this run has no ACP session yet; retry once status reports state \"running\"",
        );
    }
    let (ack_sender, ack_receiver) = oneshot::channel();
    let control = RemoteControl {
        kind,
        text,
        message_id,
        goal,
        budget_usd,
        ack: Some(ack_sender),
    };
    if sender.send(control).is_err() {
        return error_frame(
            id,
            -32003,
            "the run's turn already ended; control not delivered",
        );
    }
    // A waiting approval holds the drain that would act on this stop, so
    // refuse it now; the stop is already queued for the drain's next receive.
    if kind == RemoteControlKind::Stop {
        if let Some(asks) = state.asks.as_ref() {
            asks.deny_all(STOPPED);
        }
    }
    match ack_receiver.await {
        Ok(Ok(value)) => result_frame(id, value),
        Ok(Err(message)) => error_frame(id, -32004, &message),
        Err(_) => error_frame(
            id,
            -32003,
            "the run ended before it answered this control; control not delivered",
        ),
    }
}

/// Settle a waiting ask from the controller's JSON-RPC response frame.
///
/// Answered with a receipt even though JSON-RPC sends nothing back for a
/// response: a controller must be able to tell "settled" from "arrived after
/// the timeout already refused it", and silence would read as the first.
#[cfg(unix)]
fn answer_ask(id: Value, frame: &Value, state: &EndpointState) -> Value {
    let Some(asks) = state.asks.as_ref() else {
        return error_frame(id, -32601, "this run does not forward approval asks");
    };
    let Some(request_id) = id.as_str().map(str::to_string) else {
        return error_frame(
            id,
            -32602,
            "an ask answer needs the ask's requestId as its string id",
        );
    };
    let decision = decision_from_response(frame);
    let label = match &decision {
        ForwardedDecision::AllowOnce => "allow_once",
        ForwardedDecision::Deny(_) => "deny",
    };
    match asks.answer(&request_id, decision) {
        Ok(()) => result_frame(id, json!({ "ask": request_id, "decision": label })),
        Err(message) => error_frame(id, -32005, &message),
    }
}

#[cfg(unix)]
fn result_frame(id: Value, result: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

#[cfg(unix)]
fn error_frame(id: Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

#[cfg(test)]
#[path = "control_socket_tests.rs"]
mod tests;
