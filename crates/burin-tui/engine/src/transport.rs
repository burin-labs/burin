//! The two ACP transports: an in-process channel and a WebSocket.
//!
//! Both own a thread or task that must be detached rather than joined when a
//! shutdown races an in-flight turn.
//!
//! Split out of the former 2563-line `engine/src/lib.rs`.

use super::*;
use crate::auth_required::AcpAuthRequired;
use crate::model_child_capability::OwnedEngineControl;
use crate::redaction::{env_flag_enabled, traced_response_channel, AcpTrace};

#[path = "transport_client.rs"]
mod client;

#[path = "transport_environment.rs"]
mod environment;
#[cfg(test)]
pub(crate) use environment::launcher_environment;
pub(crate) use environment::{grant_launch_overlay, provider_launcher_environment};
pub use environment::{
    CapturedRuntimeRoots, EngineRuntimeProjection, PreparedEngineLaunch,
    SessionEnvironmentDeclaration,
};

#[cfg(test)]
#[path = "transport_privacy_tests.rs"]
mod privacy_tests;

pub(crate) const CHANNEL_TRANSPORT_SHUTDOWN_JOIN_GRACE: Duration = Duration::from_secs(2);
pub(crate) const CHANNEL_TRANSPORT_DROP_JOIN_GRACE: Duration = Duration::from_millis(100);
pub(crate) const CHANNEL_TRANSPORT_JOIN_POLL_INTERVAL: Duration = Duration::from_millis(5);

/// In-process transport: runs `run_acp_channel_server` on a dedicated OS thread
/// with its own current-thread tokio runtime, and wires the mpsc ends.
///
/// Why a dedicated thread (not `tokio::spawn`): the ACP server future is
/// `!Send` — it holds an `AcpServer` plus a `tokio::task::LocalSet` and uses
/// `spawn_local`, so it cannot migrate across multi-thread-runtime workers.
/// This mirrors how harn's own orchestrator embeds the channel server
/// (crates/harn-cli/src/commands/orchestrator/listener/acp_hub.rs:
/// `runtime::Builder::new_current_thread().build().block_on(run_acp_channel_server(..))`
/// on a named `std::thread`). Dropping the `ChannelTransport` closes the
/// request channel, which lets the engine task drain and the thread exit.
pub struct ChannelTransport {
    startup_observation: crate::startup_observation::StartupObservation,
    compiler_wrapper_observation:
        Option<crate::compiler_wrapper_observation::CompilerWrapperObservation>,
    /// `Option` so `Drop` can drop the sender *before* joining the engine
    /// thread — the thread's request loop only returns once every sender is
    /// gone, so we must close ours first to avoid a join deadlock.
    request_tx: Option<UnboundedSender<Value>>,
    response_rx: Option<UnboundedReceiver<String>>,
    next_id: AtomicU64,
    acp_trace: Option<AcpTrace>,
    /// Joined on drop so the engine thread is reaped deterministically.
    engine_thread: Option<std::thread::JoinHandle<Result<(), String>>>,
    /// Harn's explicit cross-thread shutdown signal. Closing the request
    /// channel alone cannot preempt a still-running local prompt task.
    engine_control: Option<OwnedEngineControl>,
    /// Joined on drop when tracing wraps the engine response channel.
    response_trace_thread: Option<std::thread::JoinHandle<()>>,
    /// The environment policy installed on the engine thread, which every
    /// `session/new` and `session/load` on this engine must declare.
    session_policy: Option<harn_serve::adapters::acp::AcpSessionEnvironmentConfig>,
    github_login_can_be_offered: bool,
}

/// ACP-over-WebSocket transport for an already-running persistent Harn server.
pub struct WebSocketTransport {
    private_inputs_allowed: bool,
    request_tx: Option<UnboundedSender<Value>>,
    response_rx: Option<UnboundedReceiver<String>>,
    next_id: AtomicU64,
    acp_trace: Option<AcpTrace>,
    worker_thread: Option<std::thread::JoinHandle<()>>,
    response_trace_thread: Option<std::thread::JoinHandle<()>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WebSocketTransportConfig {
    pub url: String,
    /// Bearer token for servers that gate the WebSocket upgrade with the same
    /// API key used by the Agents API.
    pub api_key: Option<String>,
}

/// Sends the engine one-way notifications from another thread, such as a host
/// fact that has to wake an idle session.
///
/// Holds the request channel weakly, so it never keeps an engine alive past
/// its transport: once the transport is dropped, `notify` returns false.
#[derive(Clone)]
pub struct EngineNotifier {
    request_tx: tokio::sync::mpsc::WeakUnboundedSender<Value>,
}

impl EngineNotifier {
    pub fn notify(&self, method: &str, params: Value) -> bool {
        let Some(request_tx) = self.request_tx.upgrade() else {
            return false;
        };
        request_tx
            .send(json!({"jsonrpc": "2.0", "method": method, "params": params}))
            .is_ok()
    }
}

impl ChannelTransport {
    pub fn notifier(&self) -> Option<EngineNotifier> {
        self.request_tx.as_ref().map(|request_tx| EngineNotifier {
            request_tx: request_tx.downgrade(),
        })
    }

    pub fn startup_index_observation(&self) -> Option<crate::WorkspaceIndexPreparation> {
        self.startup_observation.report()
    }

    pub fn compiler_wrapper_applications(&self) -> Option<crate::CompilerWrapperApplications> {
        self.compiler_wrapper_observation
            .as_ref()
            .map(|observer| observer.report())
    }

    /// The local runtime's captured model-helper authority, never ACP data.
    pub fn model_child_capability(&self) -> Option<crate::ModelChildCapability> {
        self.engine_control.as_ref()?.model_children.clone()
    }
    /// Spawn the ACP channel server for `pipeline` (the path to a `.harn`
    /// agent pipeline, e.g. `.../pipelines/mode/auto.harn`). Pass `None` to run
    /// the server in inline-prompt mode (no slash commands, prompt is wrapped
    /// in a synthetic `pipeline main()`).
    ///
    /// Does not require an ambient tokio runtime — it builds its own on a
    /// dedicated thread, so it composes with any caller (sync `main`, a
    /// multi-thread runtime, etc.).
    pub fn spawn(pipeline: Option<String>) -> Self {
        Self::spawn_with_budget(pipeline, BudgetConfig::default())
    }

    pub fn try_spawn(pipeline: Option<String>) -> Result<Self> {
        Self::try_spawn_with_budget(pipeline, BudgetConfig::default())
    }

    /// Like [`ChannelTransport::spawn`], but configures a hard per-session
    /// spend cap enforced by harn's ACP dispatch budget (burin#1480).
    pub fn spawn_with_budget(pipeline: Option<String>, budget: BudgetConfig) -> Self {
        Self::try_spawn_with_budget(pipeline, budget)
            .expect("load Burin engine config and spawn in-process ACP engine")
    }

    pub fn try_spawn_with_budget(pipeline: Option<String>, budget: BudgetConfig) -> Result<Self> {
        let config =
            EngineConfig::from_process_with_budget(EngineConfig::process_project_root(), budget)?;
        Self::spawn_with_config(pipeline, config)
    }

    pub fn spawn_with_config(
        pipeline: Option<String>,
        engine_config: EngineConfig,
    ) -> Result<Self> {
        Self::spawn_with_config_and_environment(
            pipeline,
            engine_config,
            SessionEnvironmentDeclaration::Operator,
        )
    }

    /// Like [`ChannelTransport::spawn_with_config`], but also installs the
    /// session environment policy ON THE ENGINE THREAD.
    ///
    /// Declaring the policy on `session/new` is not sufficient by itself, and
    /// that is the whole reason this entry point exists (bc#8690). Harn reads
    /// the live policy from a thread-local at the spawn seam, so the install
    /// has to happen on the thread that will run the VM. This is that thread:
    /// the ACP server, the interpreter, and every subprocess a tool call
    /// spawns all live here.
    ///
    /// Resolved here from the captured workspace, replay, and provider inputs
    /// before the thread starts. The same immutable launcher then owns both
    /// the declared census and the ACP server's session policy.
    pub fn spawn_with_config_and_environment(
        pipeline: Option<String>,
        engine_config: EngineConfig,
        declared_environment: SessionEnvironmentDeclaration,
    ) -> Result<Self> {
        let project_root = engine_config.resolved_project_root();
        let launch = PreparedEngineLaunch::capture(&engine_config, &project_root)?;
        Self::spawn_with_prepared_launch(pipeline, engine_config, declared_environment, launch)
    }

    /// Dispatch an already prepared run without recapturing host inputs.
    pub fn spawn_with_prepared_launch(
        pipeline: Option<String>,
        engine_config: EngineConfig,
        declared_environment: SessionEnvironmentDeclaration,
        launch: PreparedEngineLaunch,
    ) -> Result<Self> {
        let llm_mock_mode = engine_config.llm_mock.prepare()?;
        let (session_environment, session_policy) = declared_environment.resolve(&launch)?;
        let session_environment = Some(session_environment);
        let session_projection = crate::SessionRunRecordProjection::capture(&launch)?;
        let model_children = crate::ModelChildCapability::capture(&launch, &session_environment)?;
        // One read of the saved ceiling bounds both the turn and its helpers.
        let boundary = model_children.inference_boundary()?;
        let PreparedEngineLaunch {
            project_root,
            launcher,
            provider_credentials,
            github_login,
        } = launch;
        let acp_trace = AcpTrace::from_process_env();

        let (request_tx, request_rx) = mpsc::unbounded_channel::<Value>();
        let (response_tx, response_rx, response_trace_thread) =
            traced_response_channel(acp_trace.clone());
        if let Some(login) = &github_login {
            login.report_first_use_to(&response_tx);
        }
        let github_login_can_be_offered = github_login
            .as_ref()
            .is_some_and(|login| login.can_be_offered());
        // Clone kept for the panic path: if the engine thread unwinds, we emit a
        // `$/engineExited` frame so the UI sees a concrete error instead of just
        // a silently-closed response channel.
        let exit_tx = response_tx.clone();

        let (control_tx, control_rx) = std_mpsc::sync_channel(1);
        let startup_observation = crate::startup_observation::StartupObservation::default();
        let configured_observation = startup_observation.clone();
        let compiler_wrapper_observation =
            crate::compiler_wrapper_observation::CompilerWrapperObservation::default();
        let configured_wrapper_observation = compiler_wrapper_observation.clone();
        let engine_thread = std::thread::Builder::new()
            .name("burin-tui-engine-acp".to_string())
            .stack_size(HARN_ENGINE_THREAD_STACK_SIZE)
            .spawn(move || {
                let run = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    llm_mock_mode.install_on_engine_thread();
                    let config = build_acp_server_config(
                        pipeline,
                        engine_config,
                        &project_root,
                        provider_credentials,
                        boundary,
                        Some(configured_observation),
                        HarnLogs::Silenced,
                    )?
                    .with_launcher_environment(launcher);
                    harn_vm::stdlib::process::set_session_environment(session_environment);
                    configure_harn_event_sinks(HarnLogs::Silenced);
                    let runtime = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                        .expect("build current-thread runtime for in-process ACP engine");
                    let (server, control) =
                        run_acp_channel_server_with_handle(config, request_rx, response_tx);
                    let _ = control_tx.send(Ok(control));
                    // Capture observation inside the active Studio branch scope.
                    let server = async {
                        harn_vm::run_events::scope(
                            Arc::new(configured_wrapper_observation.clone()),
                            server,
                        )
                        .await
                    };
                    // A Studio branch serves its recorded prefix only to the
                    // execution that enters its scope.
                    match crate::run_tape::armed_branch() {
                        Some(branch) => runtime.block_on(branch.run(server)),
                        None => runtime.block_on(server),
                    }
                    configured_wrapper_observation.finish();
                    let persist_result = llm_mock_mode.persist();
                    harn_vm::llm::clear_cli_llm_mock_mode();
                    persist_result
                }));
                match run {
                    Ok(Ok(())) => Ok(()),
                    Ok(Err(error)) => {
                        let _ = control_tx.send(Err(error.to_string()));
                        emit_engine_exited(&exit_tx, Some(error.to_string()));
                        Err(error.to_string())
                    }
                    Err(payload) => {
                        let reason = panic_reason(payload)
                            .unwrap_or_else(|| "engine thread panicked".to_string());
                        let _ = control_tx.send(Err(reason.clone()));
                        emit_engine_exited(&exit_tx, Some(reason.clone()));
                        Err(reason)
                    }
                }
            })
            .expect("spawn in-process ACP engine thread");

        Ok(Self {
            startup_observation,
            compiler_wrapper_observation: Some(compiler_wrapper_observation),
            request_tx: Some(request_tx),
            response_rx: Some(response_rx),
            next_id: AtomicU64::new(1),
            acp_trace,
            engine_thread: Some(engine_thread),
            engine_control: Some(OwnedEngineControl {
                session_projection: Some(session_projection),
                handle: control_rx
                    .recv()
                    .context("receive in-process ACP engine control handle")?
                    .map_err(|reason| anyhow!("engine startup refused: {reason}"))?,
                model_children: Some(model_children),
            }),
            response_trace_thread,
            session_policy: Some(session_policy),
            github_login_can_be_offered,
        })
    }

    /// Close the in-process engine and surface any prompt-time engine failure.
    ///
    /// Most callers can rely on `Drop`, but deterministic harness paths such as
    /// LLM fixture recording need write errors from the VM thread to reach the
    /// command result. Shutdown is bounded: if Harn has already returned a turn
    /// but its ACP thread does not quiesce promptly, detach it so teardown cannot
    /// erase the caller's already-captured outcome.
    pub fn shutdown(&mut self) -> Result<()> {
        self.shutdown_with_join_grace(CHANNEL_TRANSPORT_SHUTDOWN_JOIN_GRACE)
    }

    fn shutdown_with_join_grace(&mut self, join_grace: Duration) -> Result<()> {
        if let Some(control) = self.engine_control.take() {
            control.shutdown();
        }
        self.request_tx.take();
        let mut result = Ok(());
        let mut engine_finished = true;
        if let Some(handle) = self.engine_thread.take() {
            if wait_for_thread_finish(&handle, join_grace) {
                result = match handle.join() {
                    Ok(Ok(())) => Ok(()),
                    Ok(Err(reason)) => Err(anyhow!("engine exited: {reason}")),
                    Err(payload) => Err(anyhow!(
                        "engine thread panicked: {}",
                        panic_reason(payload).unwrap_or_else(|| "unknown panic".to_string())
                    )),
                };
            } else {
                engine_finished = false;
                warn_detached_thread("in-process ACP engine", join_grace);
            }
        }
        if let Some(handle) = self.response_trace_thread.take() {
            let trace_grace = if engine_finished {
                join_grace
            } else {
                CHANNEL_TRANSPORT_DROP_JOIN_GRACE
            };
            if wait_for_thread_finish(&handle, trace_grace) {
                let _ = handle.join();
            } else {
                warn_detached_thread("ACP trace forwarder", trace_grace);
            }
        }
        result
    }

    /// Build a transport with NO engine thread, backed by a plain in-memory
    /// request channel whose receiving end is returned to the caller. Frames
    /// sent via [`Transport::send`] / [`AcpClientTransport::request`] /
    /// [`AcpClientTransport::respond_to_host`] land on the returned receiver so a
    /// test can assert what the app enqueued without spinning up harn.
    ///
    /// This is a test seam for the app/headless layers (the engine's own tests
    /// construct the private struct directly); it is `cfg(not(...))`-free so
    /// downstream `#[cfg(test)]` modules in *other* crates can use it.
    pub fn for_test() -> (Self, UnboundedReceiver<Value>) {
        let (request_tx, request_rx) = mpsc::unbounded_channel::<Value>();
        let transport = Self {
            request_tx: Some(request_tx),
            response_rx: None,
            next_id: AtomicU64::new(1),
            acp_trace: None,
            engine_thread: None,
            engine_control: None,
            response_trace_thread: None,
            startup_observation: Default::default(),
            compiler_wrapper_observation: None,
            session_policy: None,
            github_login_can_be_offered: false,
        };
        (transport, request_rx)
    }

    /// Attach an actual owned worker to the existing downstream test seam.
    /// Retirement and Drop use their normal join and timeout paths.
    #[doc(hidden)]
    pub fn with_test_engine(mut self, worker: std::thread::JoinHandle<Result<(), String>>) -> Self {
        self.engine_thread = Some(worker);
        self
    }
}

/// Who reads this process's stderr, which decides where Harn's log events go.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum HarnLogs {
    /// The terminal the TUI draws on: Harn logs would land in its cell grid, so
    /// they are dropped unless `BURIN_TUI_DEBUG` or `BURIN_TUI_ACP_TRACE` asks.
    Silenced,
    /// An embedding host's pipe: Harn's stderr sink applies `HARN_LOG_LEVEL`,
    /// which the host sets.
    Stderr,
}

pub(crate) fn configure_harn_event_sinks(logs: HarnLogs) {
    if logs == HarnLogs::Stderr || embedded_harn_stderr_logs_enabled() {
        return;
    }
    harn_vm::events::clear_event_sinks();
}

pub(crate) fn embedded_harn_stderr_logs_enabled() -> bool {
    std::env::var(BURIN_TUI_DEBUG_ENV)
        .ok()
        .is_some_and(|value| env_flag_enabled(&value))
        || std::env::var(BURIN_TUI_ACP_TRACE_ENV)
            .ok()
            .is_some_and(|value| env_flag_enabled(&value))
}

impl WebSocketTransport {
    pub fn connect(url: impl Into<String>) -> Result<Self> {
        Self::connect_with_config(WebSocketTransportConfig {
            url: url.into(),
            api_key: None,
        })
    }

    pub fn connect_with_config(config: WebSocketTransportConfig) -> Result<Self> {
        validate_websocket_url(&config.url)?;
        let private_inputs_allowed = config.url.starts_with("wss://")
            && config.api_key.as_ref().is_some_and(|key| !key.is_empty());

        let acp_trace = AcpTrace::from_process_env();
        let (request_tx, request_rx) = mpsc::unbounded_channel::<Value>();
        let (response_tx, response_rx, response_trace_thread) =
            traced_response_channel(acp_trace.clone());
        let (ready_tx, ready_rx) = std_mpsc::sync_channel::<Result<(), String>>(1);

        let worker_thread = std::thread::Builder::new()
            .name("burin-tui-acp-websocket".to_string())
            .stack_size(HARN_ENGINE_THREAD_STACK_SIZE)
            .spawn(move || {
                let runtime = match tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    Ok(runtime) => runtime,
                    Err(error) => {
                        let _ = ready_tx.send(Err(format!(
                            "build current-thread runtime for ACP WebSocket: {error}"
                        )));
                        return;
                    }
                };
                runtime.block_on(run_websocket_transport(
                    config,
                    request_rx,
                    response_tx,
                    ready_tx,
                ));
            })
            .context("spawn ACP WebSocket transport thread")?;

        match ready_rx.recv_timeout(Duration::from_secs(15)) {
            Ok(Ok(())) => Ok(Self {
                private_inputs_allowed,
                request_tx: Some(request_tx),
                response_rx: Some(response_rx),
                next_id: AtomicU64::new(1),
                acp_trace,
                worker_thread: Some(worker_thread),
                response_trace_thread,
            }),
            Ok(Err(error)) => {
                drop(request_tx);
                let _ = worker_thread.join();
                if let Some(handle) = response_trace_thread {
                    let _ = handle.join();
                }
                Err(anyhow!(error))
            }
            Err(error) => {
                drop(request_tx);
                drop(response_rx);
                drop(response_trace_thread);
                drop(worker_thread);
                Err(anyhow!("timed out connecting ACP WebSocket: {error}"))
            }
        }
    }
}

pub(crate) fn validate_websocket_url(url: &str) -> Result<()> {
    if url.starts_with("ws://") || url.starts_with("wss://") {
        Ok(())
    } else {
        Err(anyhow!("ACP WebSocket URL must start with ws:// or wss://"))
    }
}

pub(crate) async fn run_websocket_transport(
    config: WebSocketTransportConfig,
    mut request_rx: UnboundedReceiver<Value>,
    response_tx: UnboundedSender<String>,
    ready_tx: std_mpsc::SyncSender<Result<(), String>>,
) {
    let request = match websocket_upgrade_request(&config) {
        Ok(request) => request,
        Err(error) => {
            let _ = ready_tx.send(Err(error.to_string()));
            return;
        }
    };

    let (socket, _) = match connect_async(request).await {
        Ok(connected) => connected,
        Err(error) => {
            let _ = ready_tx.send(Err(format!(
                "connect ACP WebSocket {}: {error}",
                config.url
            )));
            return;
        }
    };
    let _ = ready_tx.send(Ok(()));

    let (mut writer, mut reader) = socket.split();
    let mut closing_from_drop = false;
    loop {
        tokio::select! {
            biased;
            outbound = request_rx.recv() => {
                match outbound {
                    Some(frame) => {
                        if writer.send(Message::Text(frame.to_string().into())).await.is_err() {
                            emit_engine_exited(
                                &response_tx,
                                Some("ACP WebSocket send failed".to_string()),
                            );
                            break;
                        }
                    }
                    None => {
                        closing_from_drop = true;
                        let _ = writer.send(Message::Close(None)).await;
                        break;
                    }
                }
            }
            inbound = reader.next() => {
                match inbound {
                    Some(Ok(Message::Text(text))) => {
                        if response_tx.send(text.to_string()).is_err() {
                            break;
                        }
                    }
                    Some(Ok(Message::Binary(_))) => {
                        emit_engine_exited(
                            &response_tx,
                            Some("ACP WebSocket received a binary frame".to_string()),
                        );
                        break;
                    }
                    Some(Ok(Message::Ping(payload))) => {
                        if writer.send(Message::Pong(payload)).await.is_err() {
                            emit_engine_exited(
                                &response_tx,
                                Some("ACP WebSocket pong failed".to_string()),
                            );
                            break;
                        }
                    }
                    Some(Ok(Message::Pong(_))) => {}
                    Some(Ok(Message::Close(_))) => {
                        emit_engine_exited(
                            &response_tx,
                            Some("ACP WebSocket closed by peer".to_string()),
                        );
                        break;
                    }
                    Some(Ok(_)) => {}
                    Some(Err(error)) => {
                        emit_engine_exited(
                            &response_tx,
                            Some(format!("ACP WebSocket read failed: {error}")),
                        );
                        break;
                    }
                    None => {
                        emit_engine_exited(
                            &response_tx,
                            Some("ACP WebSocket stream ended".to_string()),
                        );
                        break;
                    }
                }
            }
        }
    }

    if !closing_from_drop {
        let _ = writer.send(Message::Close(None)).await;
    }
}

pub(crate) fn websocket_upgrade_request(
    config: &WebSocketTransportConfig,
) -> Result<tokio_tungstenite::tungstenite::handshake::client::Request> {
    let mut request = config
        .url
        .as_str()
        .into_client_request()
        .with_context(|| format!("build ACP WebSocket request {}", config.url))?;
    request.headers_mut().insert(
        "Harn-Agents-Protocol-Version",
        HeaderValue::from_static(burin_tui_protocol::AGENTS_PROTOCOL_VERSION),
    );
    if let Some(api_key) = config.api_key.as_deref().filter(|key| !key.is_empty()) {
        let value = HeaderValue::from_str(&format!("Bearer {api_key}"))
            .context("build ACP WebSocket Authorization header")?;
        request.headers_mut().insert("Authorization", value);
    }
    Ok(request)
}

pub(crate) fn emit_engine_exited(response_tx: &UnboundedSender<String>, reason: Option<String>) {
    let _ = response_tx.send(
        json!({
            "jsonrpc": "2.0",
            "method": "$/engineExited",
            "params": { "reason": reason },
        })
        .to_string(),
    );
}

/// Drain frames until the JSON-RPC response/error for `want_id` arrives,
/// answering server->client host requests in the meantime.
/// Startup flows share this loop because notifications and host requests can
/// arrive before the response; centralizing it keeps exit and timeout handling
/// consistent.
pub async fn await_response(
    frames: &mut UnboundedReceiver<String>,
    transport: &dyn AcpClientTransport,
    responder: &dyn HostResponder,
    want_id: u64,
    deadline: Duration,
) -> Result<Value> {
    let expires_at = Instant::now() + deadline;
    loop {
        let raw = match timeout_at(expires_at, frames.recv()).await {
            Ok(Some(raw)) => raw,
            Ok(None) => {
                return Err(anyhow!(
                    "engine frame stream closed before response id={want_id}"
                ))
            }
            Err(_) => return Err(anyhow!("timed out waiting for response id={want_id}")),
        };
        match decode_frame(&raw) {
            RenderEvent::Response { id, result } if id.as_u64() == Some(want_id) => {
                return Ok(result)
            }
            RenderEvent::Error {
                id,
                code,
                message,
                data,
            } if id.as_u64() == Some(want_id) => {
                if let Some(refusal) = AcpAuthRequired::from_error(code, &message, data.as_ref()) {
                    return Err(refusal.into());
                }
                return Err(anyhow!("JSON-RPC error id={want_id}: [{code}] {message}"));
            }
            RenderEvent::HostRequest { id, method, params } => {
                transport.pump_host_request(responder, id, &method, &params)?;
            }
            RenderEvent::EngineExited { reason } => {
                return Err(anyhow!(
                    "engine exited before response id={want_id}: {}",
                    reason.unwrap_or_else(|| "clean stop".to_string())
                ));
            }
            _ => {}
        }
    }
}

impl Transport for ChannelTransport {
    fn send(&self, request: Value) -> Result<()> {
        if let Some(trace) = &self.acp_trace {
            trace.record_outbound(&request);
        }
        self.request_tx
            .as_ref()
            .ok_or_else(|| anyhow!("engine request channel closed"))?
            .send(request)
            .map_err(|_| anyhow!("engine request channel closed"))
    }

    fn take_frames(&mut self) -> Option<UnboundedReceiver<String>> {
        self.response_rx.take()
    }
}

impl Transport for WebSocketTransport {
    fn send(&self, request: Value) -> Result<()> {
        if let Some(trace) = &self.acp_trace {
            trace.record_outbound(&request);
        }
        self.request_tx
            .as_ref()
            .ok_or_else(|| anyhow!("ACP WebSocket request channel closed"))?
            .send(request)
            .map_err(|_| anyhow!("ACP WebSocket request channel closed"))
    }

    fn take_frames(&mut self) -> Option<UnboundedReceiver<String>> {
        self.response_rx.take()
    }
}

impl Drop for ChannelTransport {
    fn drop(&mut self) {
        if let Some(control) = self.engine_control.take() {
            control.shutdown();
        }
        // Drop our sender FIRST: the engine's request loop only returns once
        // every `UnboundedSender` is gone. If we joined while still holding the
        // sender, the join would deadlock.
        self.request_tx.take();
        if let Some(handle) = self.engine_thread.take() {
            if wait_for_thread_finish(&handle, CHANNEL_TRANSPORT_DROP_JOIN_GRACE) {
                // Best-effort: don't panic in Drop if the engine thread panicked.
                let _ = handle.join();
            } else {
                warn_detached_thread("in-process ACP engine", CHANNEL_TRANSPORT_DROP_JOIN_GRACE);
            }
        }
        if let Some(handle) = self.response_trace_thread.take() {
            if wait_for_thread_finish(&handle, CHANNEL_TRANSPORT_DROP_JOIN_GRACE) {
                let _ = handle.join();
            } else {
                warn_detached_thread("ACP trace forwarder", CHANNEL_TRANSPORT_DROP_JOIN_GRACE);
            }
        }
    }
}

impl Drop for WebSocketTransport {
    fn drop(&mut self) {
        self.request_tx.take();
        if let Some(handle) = self.worker_thread.take() {
            if wait_for_thread_finish(&handle, CHANNEL_TRANSPORT_DROP_JOIN_GRACE) {
                let _ = handle.join();
            } else {
                warn_detached_thread("ACP WebSocket worker", CHANNEL_TRANSPORT_DROP_JOIN_GRACE);
            }
        }
        if let Some(handle) = self.response_trace_thread.take() {
            if wait_for_thread_finish(&handle, CHANNEL_TRANSPORT_DROP_JOIN_GRACE) {
                let _ = handle.join();
            } else {
                warn_detached_thread("ACP trace forwarder", CHANNEL_TRANSPORT_DROP_JOIN_GRACE);
            }
        }
    }
}

pub(crate) fn wait_for_thread_finish<T>(
    handle: &std::thread::JoinHandle<T>,
    grace: Duration,
) -> bool {
    if handle.is_finished() {
        return true;
    }
    let deadline = std::time::Instant::now() + grace;
    while std::time::Instant::now() < deadline {
        std::thread::sleep(CHANNEL_TRANSPORT_JOIN_POLL_INTERVAL);
        if handle.is_finished() {
            return true;
        }
    }
    false
}

pub(crate) fn warn_detached_thread(label: &str, grace: Duration) {
    eprintln!(
        "warning: {label} did not stop within {}ms; detaching to keep ACP shutdown bounded",
        grace.as_millis()
    );
}

/// Extract a human-readable message from a thread panic payload, if it carries
/// one (panics are usually `&str` or `String`).
pub(crate) fn panic_reason(payload: Box<dyn std::any::Any + Send>) -> Option<String> {
    if let Some(s) = payload.downcast_ref::<&str>() {
        return Some((*s).to_string());
    }
    if let Some(s) = payload.downcast_ref::<String>() {
        return Some(s.clone());
    }
    None
}

/// A dedicated engine-stack thread accommodates the VM's stack requirements
/// and the ACP server's non-Send future.
pub fn run_acp_stdio_server(pipeline: Option<String>, engine_config: EngineConfig) -> Result<()> {
    let llm_mock_mode = engine_config.llm_mock.prepare()?;
    let project_root = engine_config.resolved_project_root();
    let prepared = PreparedEngineLaunch::capture(&engine_config, &project_root)?;
    let PreparedEngineLaunch {
        project_root,
        launcher,
        provider_credentials,
        ..
    } = prepared;
    // Expose profile provenance to the host; ACP initialization reports enforcement.
    let resolved_profile = engine_config.sandbox.profile;
    let resolved_source = engine_config.sandbox.profile_source;

    eprintln!(
        "[burin] ACP sandbox profile `{}` ({})",
        resolved_profile.as_str(),
        match resolved_source {
            crate::SandboxProfileSource::Default => "product default",
            crate::SandboxProfileSource::CommandLine => "--sandbox-profile",
            crate::SandboxProfileSource::UserConfig => "config.json",
            crate::SandboxProfileSource::ModeDefault => "this mode's default",
        }
    );

    let server_thread = std::thread::Builder::new()
        .name("burin-acp-stdio".to_string())
        .stack_size(HARN_ENGINE_THREAD_STACK_SIZE)
        .spawn(move || -> Result<()> {
            llm_mock_mode.install_on_engine_thread();
            let config = build_acp_server_config(
                pipeline,
                engine_config,
                &project_root,
                provider_credentials,
                crate::inference_privacy::host_boundary()?,
                None,
                // The embedding host reads stderr and sets the log level.
                HarnLogs::Stderr,
            )?
            .with_launcher_environment(launcher);
            // The server process is not self-confined: macOS cannot stack a
            // command's Seatbelt profile under it (#11554, harn#10256).
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .context("build current-thread runtime for the stdio ACP server")?;
            // Bind the pinned unit return explicitly so a future server API
            // returning an error cannot compile here without handling it.
            let () = runtime.block_on(harn_serve::run_acp_server(config));
            let persisted = llm_mock_mode.persist();
            harn_vm::llm::clear_cli_llm_mock_mode();
            persisted
        })
        .context("spawn the stdio ACP server thread")?;

    let outcome = server_thread
        .join()
        .map_err(|_| anyhow!("the stdio ACP server thread panicked"))?;
    outcome
}

#[cfg(test)]
mod tests;
