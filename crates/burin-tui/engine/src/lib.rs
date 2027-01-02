// `run_acp_channel_server`'s async fn body nests deeply enough to blow the
// default type-layout recursion limit; harn-serve's own crate raises it the
// same way (`#![recursion_limit = "256"]` in crates/harn-serve/src/lib.rs).
#![recursion_limit = "256"]

//! `burin-tui-engine` — drives the harn agent engine **in-process** over ACP.
//!
//! De-risk spike for the Rust/ratatui TUI. The TS TUI today spawns
//! `harn serve acp <pipeline>` as a child
//! process and talks newline-delimited JSON-RPC over stdio
//! (`tui/src/bridge/harn-vm-bridge.ts`). This crate proves we can skip the
//! subprocess entirely: `harn_serve::run_acp_channel_server` runs the same ACP
//! agent server on a dedicated thread inside our own process, wired over a pair
//! of in-memory mpsc channels.
//!
//! - request side: JSON-RPC request objects
//!   `{ "jsonrpc":"2.0", "id":N, "method":"...", "params":{...} }`
//! - response side: JSON-RPC response/notification *strings* (one frame each).
//!
//! The transport is intentionally a thin, UI-agnostic seam: the ratatui app
//! layer drives it with `send()` and consumes a normalized [`RenderEvent`]
//! stream decoded from the raw ACP frames.
//!
//! The **pure ACP wire types** — `RenderEvent` + `decode_frame`, the
//! `HostResponder`/`HostResponse`/`LocalHostResponder` trio, and the
//! `initialize`/`session_new`/`session_prompt` param builders — live in the
//! harn-free [`burin_tui_protocol`] crate so `render`/`app`/`state` can consume
//! them without pulling harn (#1367). They are re-exported below so this
//! crate's public API (and `examples/spike.rs`) compile unchanged; only the
//! harn-linked channel transport is defined here.

#[cfg(test)]
harn_hostlib::process_guardian_test_fixture!();

use burin_tui_util::paths::canonical_project_root;
use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicU64;
use std::sync::{mpsc as std_mpsc, Arc};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use async_trait::async_trait;
use futures_util::{SinkExt, StreamExt};
use harn_serve::{
    run_acp_channel_server_with_handle, AcpRuntimeConfigurator, AcpSandboxConfig, AcpServerConfig,
    BudgetSpec,
};
use harn_vm::orchestration::{ProcessSandboxPolicy, ProcessSandboxPreset};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use tokio::sync::mpsc::{self, UnboundedReceiver, UnboundedSender};
use tokio::time::{timeout_at, Instant};
use tokio_tungstenite::connect_async;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tokio_tungstenite::tungstenite::protocol::Message;

mod api_server;
mod auth_required;
pub use api_server::{run_local_agent_server, LocalAgentServerOptions, LocalAgentTransport};
pub use harn_vm::security::EnvironmentPolicyKind as SessionEnvironmentPolicy;
mod budget;
#[cfg(test)]
mod build_output_directory_authority_tests;
#[cfg(all(test, unix))]
mod build_preflight_deadline_tests;
mod build_preflight_receipt;
mod build_preflight_test_support;
mod build_probe_runtime;
mod capability;
mod command_risk;
mod compiler_wrapper;
mod compiler_wrapper_observation;
pub use compiler_wrapper_observation::{
    CompilerWrapperApplicationCount, CompilerWrapperApplications, CompilerWrapperObservationState,
};
mod compiler_wrapper_authority_tests;
mod harn_child;
mod inference_privacy;
pub use inference_privacy::{data_controls_preview, DataControlsPreview};
mod link_probe;
mod model_child_capability;
mod provider_configuration;
mod provider_credentials;
pub use provider_configuration::ProviderConfigurationError;
pub use provider_credentials::harn_carries_login_grant;
mod child_network;
mod project_sandbox_policy;
mod python_environment_startup;
mod redaction;
mod run_authority;
pub mod run_tape;
mod sandbox;
mod sandbox_probe;
mod sandbox_refusal;
mod session_close;
mod session_projection;
mod sign_in_check;
mod startup_observation;
pub use burin_monitor as signal_dispatch;
mod acp_stdio;
mod transport;

// The public surface stays flat: callers keep addressing
// `burin_tui_engine::X` regardless of which module now owns X.
use capability::{warm_code_index, warm_session_code_index};
use sandbox::{
    acp_sandbox_config, load_sandbox_config_from_process, withhold_unsupported_loopback,
};

pub use acp_stdio::{run_acp_stdio_server, serve_acp_lines};
pub use auth_required::AcpAuthRequired;
pub use budget::{parse_positive_f64 as parse_positive_usd, spend_ceiling_report, BudgetConfig};
pub use capability::{
    CapabilityTier, BURIN_CODE_INDEX_SESSION_WARM_ENV, BURIN_EVAL_CAPABILITY_TIER_ENV,
};
pub use command_risk::{scan_argv_command, scan_shell_command, CommandRiskDecision};
pub use harn_vm::agent_events::{AgentTerminalKind, AgentTerminalOutcome};
pub use harn_vm::prepared_run::ToolchainProbeRequirement;
pub use harn_vm::stdlib::host::trace::HostRequestTrace;
pub use model_child_capability::ModelChildCapability;
pub use project_sandbox_policy::{
    approve_project_sandbox_policy, approve_project_sandbox_review, review_project_sandbox_policy,
    revoke_project_sandbox_policy, ProjectPolicyChanged, ProjectPolicyReview, ProjectPolicySource,
    ProjectPolicyState, APPROVE_PROJECT_SANDBOX_COMMAND, PROJECT_SANDBOX_POLICY_PATH,
};
pub use python_environment_startup::PythonEnvironmentStartup;
pub use redaction::BURIN_TUI_ACP_TRACE_ENV;
pub use run_authority::{
    declared_session_environment, environment_policy_report, in_process_environment,
    inherited_session_environment, prepared_headless_coding_run, ready_prepared_run,
    session_load_params_with_environment, session_new_params_with_environment, AuthorityLease,
    AuthorityRequirement, AuthorityUse, DeclaredSessionEnvironment, ExecutionOutcome,
    HeadlessPreparedRunConfig, LinkNotRequiredReason, LinkRequirement, NdjsonAuthorityReceiptSink,
    PreparationOutcome, PreparedHeadlessCodingRun, PreparedRun, PreparedRunError,
    PreparedRunExecutor, RunAuthorityReceipt, ToolPermissionDecider, ToolchainDiscoveryOutcome,
};
pub use run_authority::{refuse_unwritable_run_path, validate_provider_endpoint};
pub use sandbox::{
    declare_sandbox_profile_for_host, default_sandbox_config_path, external_path_authority,
    load_sandbox_config, loopback_status_line, preflight_sandbox, relax_sandbox_profile_for_host,
    resolve_sandbox_profile, resolve_sandbox_profile_for_mode, resolve_sandbox_profile_setting,
    resolve_sandbox_profile_setting_for_mode, sandbox_policy_report,
    test_session_config_with_opt_in, unsatisfiable_confinement_error, ReadRootAnchor,
    SandboxConfig, SandboxPreflight, SandboxProfileChoice, SandboxProfileSource, ToolchainReadRoot,
    BURIN_SANDBOX_CONFIG_ENV, HANDLER_SANDBOX_ENV, TOOLCHAIN_READ_ROOTS,
    TOOLCHAIN_READ_ROOT_REGISTRY_VERSION,
};
pub use sandbox_probe::{
    add_read_root_command, probe_agent_sandbox, unmeasured_agent_sandbox_probe, SandboxProbeCheck,
    SandboxProbeRequest, SANDBOX_PROBE_SCHEMA,
};
pub use sandbox_refusal::SandboxRefusalCause;
pub use session_close::SessionCloseOutcome;
pub use session_projection::{install_process_session_store_backend, SessionRunRecordProjection};
pub use sign_in_check::{check_sign_in, provider_runs_here, SignInCheck};
pub use startup_observation::WorkspaceIndexPreparation;
pub use transport::{
    await_response, CapturedRuntimeRoots, ChannelTransport, EngineNotifier,
    EngineRuntimeProjection, PreparedEngineLaunch, SessionEnvironmentDeclaration,
    WebSocketTransport, WebSocketTransportConfig,
};

/// Fixtures shared by more than one module's tests.
#[cfg(test)]
pub(crate) mod test_support {
    use burin_tui_util::test_env::{lock, EnvLock};
    use std::sync::PoisonError;

    /// The process-environment lock, which is `EnvGuard`'s lock: a test that
    /// mutates HOME / HARN_PROJECT_ROOT / the sandbox policy selection under
    /// either excludes every test using the other. Never poisoned.
    pub(crate) struct SandboxEnvLock;

    impl SandboxEnvLock {
        pub(crate) fn lock(&self) -> Result<EnvLock, PoisonError<EnvLock>> {
            Ok(lock())
        }
    }

    pub(crate) static SANDBOX_ENV_LOCK: SandboxEnvLock = SandboxEnvLock;
}

// The engine's distinct concerns live in the modules above; what remains
// here is the transport traits, the runtime configurator, and engine config.
mod bring_up;
mod permission_policy;

pub use bring_up::{
    bring_up, bring_up_with_timeout, BringUpConfig, BroughtUpSession, StartupSessionRequest,
};
/// Harn's typed `session/new` environment-policy block, re-exported so surfaces
/// declare a session's environment without linking `harn-serve` themselves.
/// Harn owns the schema; Burin only fills it in.
pub use harn_serve::adapters::acp::AcpSessionEnvironmentConfig;
pub use permission_policy::{evaluate_permission_policy, protected_paths};

#[cfg(test)]
mod external_read_roots_tests;

const HARN_ENGINE_THREAD_STACK_SIZE: usize = 16 * 1024 * 1024;
const BURIN_TUI_DEBUG_ENV: &str = "BURIN_TUI_DEBUG";

// Re-export the pure ACP wire types from `burin-tui-protocol` for source
// compatibility: this crate's existing public API and `examples/spike.rs`
// continue to import them from `burin_tui_engine`. `ChannelTransport` methods
// reference these protocol types via these re-exports.
// `session_new_params` is not among them: a new session states its
// environment policy through `session_new_params_with_environment`.
pub use burin_tui_protocol::{
    decode_frame, decode_harn_extension, initialize_params, session_prompt_params,
    session_set_mode_params, typed_payload_kind, HarnExtensionPayload, HostResponder, HostResponse,
    LocalHostResponder, RenderEvent,
};

/// Canonical Harn collaborative-plan vocabulary. The TUI owns only transient
/// editing/focus state; document identity, revisions, comments, and receipts
/// remain Harn types end to end.
pub use harn_vm::llm::plan::{
    PlanComment, PlanCommentAnchor, PlanCommentResolutionReceipt, PlanCommentState, PlanDocument,
    PlanTextRange,
};
/// Harn's canonical catalog of well-known MCP server presets, re-exported so the
/// TUI consumes the exact same source of truth Harn (and the macOS GUI) render
/// from — `harn-vm`'s bundled `mcp_presets.toml` plus any runtime overlay. This
/// keeps one-click MCP setup DRY: there is no parallel client-side server list
/// to drift. See `harn_vm::mcp_presets` for the shape and overlay rules.
pub use harn_vm::mcp_presets;
pub use harn_vm::orchestration::{load_run_record, RunRecord};

pub use harn_child::ContainedChildRunner;
/// Harn's process-guardian entry point, re-exported from `harn-serve` rather
/// than reached for directly in `harn-hostlib`. `harn-serve` is the crate whose
/// `hostlib` feature we enable, and it owns the documented contract that an
/// executable must call this first thing in `main`; naming its wrapper keeps
/// that contract in one place instead of re-deriving the alias over hostlib's
/// internal module path.
pub use harn_serve::run_process_guardian_if_requested;

/// Register Harn's process entry point once at an embedding libtest crate's root.
/// Ordinary executables call [`run_process_guardian_if_requested`] from `main`.
pub use harn_hostlib::process_guardian_test_fixture;

/// The shared on-disk cache Harn compiles pipeline modules into.
pub mod bytecode_cache {
    use std::path::PathBuf;

    /// Where compiled bytecode lives for this process, and the identity of the
    /// compiler linked into this binary. Two binaries with different
    /// identities cannot reuse each other's entries.
    pub struct SharedCache {
        pub dir: PathBuf,
        pub compiler_identity: String,
    }

    /// `None` when the cache is switched off or no cache directory resolves,
    /// in which case every run compiles and nothing can be warmed ahead.
    pub fn shared() -> Option<SharedCache> {
        use harn_vm::bytecode_cache as cache;
        if !cache::cache_enabled() {
            return None;
        }
        Some(SharedCache {
            dir: cache::cache_dir()?,
            compiler_identity: format!(
                "{}+schema{}+{}",
                cache::HARN_VERSION,
                cache::SCHEMA_VERSION,
                cache::CODEGEN_FINGERPRINT
            ),
        })
    }
}

pub mod llm_mock {
    use std::fs;
    use std::path::{Path, PathBuf};

    use anyhow::{anyhow, Context, Result};
    use harn_vm::llm::{LlmMock, LlmMockFixture};

    pub const REPLAY_PATH_ENV: &str = burin_tui_util::harn_driver::LLM_MOCK_REPLAY_PATH_ENV;

    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub enum Mode {
        #[default]
        Off,
        /// The fixture answers every model call; the run never reaches a
        /// provider.
        Replay(PathBuf),
        /// The fixture answers its recorded prefix, then the configured
        /// provider answers every later call (burin-labs/harn#8931).
        ReplayThenLive(PathBuf),
        /// The same replay modes when the operator supplied the environment
        /// variable rather than a command-line flag.
        EnvironmentReplay(PathBuf),
        EnvironmentReplayThenLive(PathBuf),
        Record(PathBuf),
    }

    impl Mode {
        /// Replay the fixture at `path`, going live after its prefix when the
        /// fixture declares one.
        ///
        /// Harn's parser owns the fixture document; this reads the one fact
        /// the host needs from it. A fixture that does not load stays
        /// `Replay`, so `prepare` reports the loader's own error before any VM
        /// or provider starts.
        pub fn replay(path: PathBuf) -> Self {
            match harn_vm::llm::load_llm_mocks_jsonl(&path) {
                Ok(fixture) if has_live_tail(&fixture) => Self::ReplayThenLive(path),
                _ => Self::Replay(path),
            }
        }

        /// Capture the operator's replay setting once so model selection,
        /// credentials and sandbox authority all use the same mode.
        pub fn from_environment() -> Self {
            let Some(path) = std::env::var_os(REPLAY_PATH_ENV)
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
            else {
                return Self::Off;
            };
            match Self::replay(path) {
                Self::Replay(path) => Self::EnvironmentReplay(path),
                Self::ReplayThenLive(path) => Self::EnvironmentReplayThenLive(path),
                _ => unreachable!("replay only constructs replay modes"),
            }
        }

        /// Whether this run talks to the configured provider.
        ///
        /// The one owner of that answer. Credential staging, the missing-key
        /// preflight, and the run's provider network and secret grants all
        /// read it, so a replay that goes live gets exactly what a live run
        /// gets and a pure replay needs no key at all.
        pub fn provider_io(&self) -> bool {
            !matches!(self, Self::Replay(_) | Self::EnvironmentReplay(_))
        }

        pub fn prepare(&self) -> Result<PreparedMode> {
            match self {
                Self::Off => Ok(PreparedMode::Off),
                Self::Replay(path) | Self::ReplayThenLive(path) => {
                    if std::env::var_os(REPLAY_PATH_ENV).is_some_and(|value| !value.is_empty()) {
                        return Err(anyhow!(
                            "LLM mock replay was configured twice: --llm-mock and {REPLAY_PATH_ENV} cannot be used together"
                        ));
                    }
                    validate_replay(path)?;
                    Ok(PreparedMode::Replay(path.clone()))
                }
                Self::EnvironmentReplay(path) | Self::EnvironmentReplayThenLive(path) => {
                    validate_replay(path)?;
                    Ok(PreparedMode::Replay(path.clone()))
                }
                Self::Record(path) => Ok(PreparedMode::Record(path.clone())),
            }
        }

        /// Exact non-workspace files the product invocation asks Harn to read.
        ///
        /// Keep this projection beside replay validation and installation so
        /// prepared authority and the live ACP sandbox cannot disagree about
        /// which fixture path is required. Canonicalization makes a valid
        /// symlinked fixture name the same exact file on both surfaces; a
        /// missing path is retained so `prepare` can report the owning loader's
        /// useful validation error before any VM or provider starts.
        pub(crate) fn read_only_roots(&self) -> Vec<PathBuf> {
            match self {
                Self::Replay(path)
                | Self::ReplayThenLive(path)
                | Self::EnvironmentReplay(path)
                | Self::EnvironmentReplayThenLive(path) => {
                    vec![fs::canonicalize(path).unwrap_or_else(|_| path.clone())]
                }
                Self::Off | Self::Record(_) => Vec::new(),
            }
        }
    }

    #[derive(Debug)]
    pub enum PreparedMode {
        Off,
        Replay(PathBuf),
        Record(PathBuf),
    }

    impl PreparedMode {
        pub(crate) fn install_on_engine_thread(&self) {
            harn_vm::llm::clear_cli_llm_mock_mode();
            if matches!(self, Self::Record(_)) {
                harn_vm::llm::enable_cli_llm_mock_recording();
            }
        }

        pub fn persist(&self) -> Result<()> {
            match self {
                Self::Record(path) => persist_recording(path),
                Self::Off | Self::Replay(_) => Ok(()),
            }
        }
    }

    fn validate_replay(path: &Path) -> Result<()> {
        let _: LlmMockFixture = harn_vm::llm::load_llm_mocks_jsonl(path).map_err(|error| {
            anyhow!(
                "failed to load LLM mock fixture {}: {error}",
                path.display()
            )
        })?;
        Ok(())
    }

    /// Whether the fixture hands later calls to the live provider.
    ///
    /// The `liveAfterCalls` header (burin-labs/harn#8931) is the only one that
    /// does. The destructure is exhaustive on purpose: a later header that
    /// changes who answers a call stops compiling here until this reads it.
    fn has_live_tail(fixture: &LlmMockFixture) -> bool {
        let LlmMockFixture {
            schema_version: _,
            strict_scopes: _,
            live_after_calls,
            mocks: _,
            warnings: _,
        } = fixture;
        live_after_calls.is_some()
    }

    pub fn persist_recording(path: &Path) -> Result<()> {
        write_recording(path, harn_vm::llm::take_cli_llm_recordings())
    }

    pub(crate) fn write_recording(path: &Path, recordings: Vec<LlmMock>) -> Result<()> {
        if recordings.is_empty() {
            return Err(anyhow!(
                "LLM mock recording captured no provider responses; no fixture was written"
            ));
        }
        if let Some(parent) = path
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
        {
            fs::create_dir_all(parent).with_context(|| {
                format!("failed to create fixture directory {}", parent.display())
            })?;
        }
        // Harn owns the fixture document: its versioned header, entry
        // identity, scope, and consumption mode.
        let body = harn_vm::llm::serialize_llm_mock_fixture(recordings)
            .map_err(|error| anyhow!("failed to serialize LLM mock recording: {error}"))?;
        fs::write(path, body)
            .with_context(|| format!("failed to write LLM mock fixture {}", path.display()))?;
        Ok(())
    }
}

/// Abstracts the JSON-RPC byte pipe to the agent engine so the app layer does
/// not care whether the engine runs in-process (this spike) or out-of-process
/// (the legacy stdio bridge). Implementors own the outbound `send` and hand
/// back an inbound frame receiver via [`Transport::take_frames`].
pub trait Transport {
    /// Enqueue a JSON-RPC request frame toward the engine. Non-blocking: the
    /// frame is dropped onto the channel and processed by the engine task.
    fn send(&self, request: Value) -> Result<()>;

    /// Take ownership of the inbound frame receiver. Each item is one raw
    /// JSON-RPC response/notification string emitted by the engine. Returns
    /// `None` if the receiver was already taken.
    fn take_frames(&mut self) -> Option<UnboundedReceiver<String>>;
}

/// JSON-RPC client helpers common to every ACP transport.
pub trait AcpClientTransport: Transport {
    /// Image capability for an owned runtime's explicitly selected model.
    /// Remote ACP agents retain authority over their own advertised capabilities.
    fn selected_model_image_support(&self, _selector: &str) -> Option<bool> {
        None
    }

    /// The environment policy every `session/new` and `session/load` on this
    /// runtime declares. An owned engine states the policy on its own thread;
    /// a remote runtime launches from its own environment, so the client
    /// states the operator's inherited one.
    fn session_environment_policy(&self) -> AcpSessionEnvironmentConfig {
        inherited_session_environment()
    }

    /// Whether to ask the person about their GitHub CLI login. Only an owned
    /// engine holds it.
    fn github_login_can_be_offered(&self) -> bool {
        false
    }

    /// Private inputs need an owned local pipe or an authenticated TLS connection.
    fn accepts_private_inputs(&self) -> bool {
        false
    }

    fn send_private_inputs(&self, params: Value) -> Result<u64> {
        if !self.accepts_private_inputs() {
            return Err(anyhow!(
                "Private inputs need a local runtime or an authenticated secure connection."
            ));
        }
        self.request(burin_tui_protocol::method::SESSION_INPUTS, params)
    }
    /// The owned engine's captured store address. Remote runtimes do not
    /// imply a local store or grant authority to inspect one.
    fn session_run_record_projection(&self) -> Option<SessionRunRecordProjection> {
        None
    }
    /// Confirm that this owned runtime has stopped before replacing its
    /// immutable authority. Unsupported transports must refuse, never infer
    /// quiescence from a disconnected client.
    fn stop_for_reconfiguration(&mut self) -> Result<()> {
        Err(anyhow!("this transport cannot confirm runtime shutdown"))
    }

    /// Allocate the next monotonic JSON-RPC request id.
    fn next_id(&self) -> u64;

    /// Build + send a JSON-RPC request, returning the id used so callers can
    /// correlate the response frame.
    fn request(&self, method: &str, params: Value) -> Result<u64> {
        let id = self.next_id();
        self.send(json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        }))?;
        Ok(id)
    }

    /// Send a JSON-RPC notification. Harn inspects inbound notifications before
    /// routing request responses, so controls like `session/cancel` can preempt
    /// an in-flight turn.
    fn notify(&self, method: &str, params: Value) -> Result<()> {
        self.send(json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        }))
    }

    /// Send a JSON-RPC reply to one of the engine's server->client host
    /// requests, on the same logical request side used by the transport.
    fn respond_to_host(&self, id: Value, response: HostResponse) -> Result<()> {
        self.send(response.into_frame(id))
    }

    /// Convenience pump for one inbound host request.
    fn pump_host_request(
        &self,
        responder: &dyn HostResponder,
        id: Value,
        method: &str,
        params: &Value,
    ) -> Result<()> {
        let response = responder.respond(method, params);
        self.respond_to_host(id, response)
    }
}

struct BurinAcpRuntimeConfigurator {
    project_root: PathBuf,
    secret_provider: Option<Arc<dyn harn_vm::secrets::SecretProvider>>,
    startup_observation: Option<startup_observation::StartupObservation>,
    harn_logs: transport::HarnLogs,
}

#[async_trait(?Send)]
impl AcpRuntimeConfigurator for BurinAcpRuntimeConfigurator {
    async fn configure(
        &self,
        vm: &mut harn_vm::Vm,
        source_path: Option<&Path>,
    ) -> Result<(), String> {
        transport::configure_harn_event_sinks(self.harn_logs);

        // Burin declares `[check].trusted_host_dispatch = true` because the host
        // owns `host_call` wiring in `pipelines/lib/host/*.harn`. `harn run` /
        // `harn check` / `harn test` honor that manifest key; the in-process ACP
        // path does not read it, so enable the same authority here before any
        // module load (required by `Vm::enable_trusted_host_dispatch`).
        vm.enable_trusted_host_dispatch()
            .map_err(|error| error.to_string())?;

        let (_registry, handles) = harn_hostlib::install_default_with_handles(vm);
        // The `rules` capability lives in its own crate (it depends on
        // `harn-rules`, which depends on `harn-hostlib`, so it can't ship inside
        // `install_default`). Wire it in alongside the defaults — mirrors
        // `harn-cli`'s `install_default_hostlib`. Without it the
        // `hostlib_rules_search`/`hostlib_rules_report` builtins are
        // unregistered, VM dispatch falls through to a `builtin_call` JSON-RPC
        // host request with no responder arm, and `scan_workspace`/rules
        // codemods fail with `-32601` in both the headless eval host and the
        // interactive `burin` TUI (broken since the #1381 in-process flip).
        harn_rules_hostlib::install(vm);

        // Product default: restore a snapshot or kick a non-blocking background
        // rebuild into the shared hostlib index. Opt out with
        // BURIN_CODE_INDEX_SESSION_WARM=0 for eval cold-start lanes. T1+ still
        // runs the deterministic sync warm below when requested.
        if let Some(observation) = &self.startup_observation {
            observation.begin_index(handles.code_index.clone());
        }
        let warm_outcome = warm_session_code_index(&handles.code_index, &self.project_root);

        // T1+ capability tier: deterministically pre-warm the code index at the
        // configurator seam (a pure in-process VM call — NO agent loop, NO
        // model). The warm populates the same shared `code_index` instance the
        // agent's first `lookup`/`scan` queries, so it hits a built index
        // instead of paying a mid-turn rebuild stall. The warm is a pure
        // function of the frozen fixture tree (no timestamps leak into
        // agent-visible output), so two T1 runs over the same tree are
        // byte-identical. See `CapabilityTier` and `warm_code_index`.
        warm_code_index(vm, CapabilityTier::from_env(), &self.project_root).await;
        if let Some(observation) = &self.startup_observation {
            observation.finish_index(warm_outcome);
        }

        // Install the lazy Layer-2 neural injection-classifier loader. The
        // runtime fires it the first time a `local-ml` policy scores untrusted
        // content (never at startup), resolving the model from the `harn guard`
        // store under the project base dir. Without the `guard-neural` feature
        // `harn_guard::load_classifier` is a no-op returning `None`, so the
        // dependency-free heuristic classifier stays active and no model runtime
        // is linked. First registration wins, so calling it per session is safe.
        let base_dir = source_path
            .and_then(Path::parent)
            .unwrap_or_else(|| Path::new("."))
            .to_path_buf();
        harn_vm::security::set_injection_classifier_loader(Box::new(move |selector| {
            harn_guard::load_classifier(&base_dir, selector)
        }));

        Ok(())
    }

    fn configure_harness(&self, harness: harn_vm::Harness) -> harn_vm::Harness {
        match &self.secret_provider {
            Some(provider) => harness.with_secret_provider(provider.clone()),
            None => harness,
        }
    }
}

/// Complete engine startup policy resolved before the ACP server starts.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ProviderCredentialMode {
    /// Project configured provider credentials into a process-local Harn provider.
    #[default]
    Brokered,
    /// Remove provider credentials entirely for deterministic pipelines that
    /// make no provider calls (for example, engine capability probes).
    Disabled,
}

/// Whether engine startup may consult providers that can display native UI.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum EngineInteractivity {
    #[default]
    Interactive,
    NonInteractive,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct EngineConfig {
    pub budget: BudgetConfig,
    pub sandbox: SandboxConfig,
    pub llm_mock: llm_mock::Mode,
    pub provider_credentials: ProviderCredentialMode,
    pub interactivity: EngineInteractivity,
    pub project_root: Option<PathBuf>,
    /// One more directory the host's `gh` may run from, for tests of the login
    /// path. Set only from Rust: no argument or variable reaches it.
    pub extra_trusted_github_cli_directory: Option<PathBuf>,
}

#[derive(Clone, Debug)]
pub struct SandboxStartup {
    pub loopback_notice: Option<String>,
    pub project_policy: ProjectPolicyState,
}

/// The authority answer for a process-resolved run, for a caller that builds
/// its host config before the engine exists.
///
/// The interactive TUI constructs `HostConfig` in `main` and only later spawns
/// the transport that builds `EngineConfig`, so it cannot read the profile off
/// the engine. It resolves through the SAME precedence the engine will apply —
/// `resolve_sandbox_profile_setting_for_mode` over this run's CLI value and the
/// persisted session setting — so the two cannot answer differently for one
/// run. A second resolution here with different inputs would be the drift this
/// exists to prevent.
pub fn external_path_authority_from_process(
    cli_sandbox_profile: Option<&str>,
    mode: &str,
) -> Result<bool> {
    let session = burin_tui_util::session_config::load();
    let (profile, _source) = resolve_sandbox_profile_setting_for_mode(
        cli_sandbox_profile,
        session.sandbox_profile.as_ref(),
        mode,
    )?;
    Ok(external_path_authority(profile))
}

impl EngineConfig {
    pub fn from_process_with_budget(
        project_root: impl Into<PathBuf>,
        budget: BudgetConfig,
    ) -> Result<Self> {
        Self::from_process_with_budget_and_sandbox_profile(project_root, budget, None)
    }

    /// [`Self::from_process_with_budget_and_sandbox_profile`] carrying the
    /// run's agent mode, so a mode that owns a default profile in
    /// `spec/sandbox-profile-mapping.toml` reaches it with no operator flag.
    pub fn from_process_with_budget_sandbox_profile_and_mode(
        project_root: impl Into<PathBuf>,
        budget: BudgetConfig,
        cli_sandbox_profile: Option<&str>,
        mode: &str,
    ) -> Result<Self> {
        Self::build_from_process(project_root.into(), budget, cli_sandbox_profile, mode)
    }

    /// Build process-derived engine configuration while preserving the one
    /// profile precedence rule: this run's CLI choice, persisted user choice,
    /// then the confined product default.
    pub fn from_process_with_budget_and_sandbox_profile(
        project_root: impl Into<PathBuf>,
        budget: BudgetConfig,
        cli_sandbox_profile: Option<&str>,
    ) -> Result<Self> {
        Self::build_from_process(project_root.into(), budget, cli_sandbox_profile, "")
    }

    fn build_from_process(
        project_root: PathBuf,
        budget: BudgetConfig,
        cli_sandbox_profile: Option<&str>,
        mode: &str,
    ) -> Result<Self> {
        let project_root = canonical_project_root(project_root);
        let mut sandbox = load_sandbox_config_from_process(Some(&project_root))?;
        let session = burin_tui_util::session_config::load();
        let (profile, profile_source) = resolve_sandbox_profile_setting_for_mode(
            cli_sandbox_profile,
            session.sandbox_profile.as_ref(),
            mode,
        )?;
        sandbox.profile = profile;
        sandbox.profile_source = profile_source;
        // The person's declared external read roots, from the same effective
        // policy merge the session's approval policy evaluates, so the file
        // builtins and the child sandbox open exactly what the workspace
        // boundary admits (bc#9380).
        sandbox.external_read_roots =
            burin_tui_permissions::permission_policy::declared_external_read_roots(
                &burin_tui_permissions::permission_policy::PolicyFilePaths::from_host(),
            );
        // Ask Harn once, here, whether this host can install the confinement
        // the resolved policy asks for. Harn otherwise answers that question
        // per spawn, so an unsatisfiable request reaches the model as a broken
        // `run` tool rather than a host that cannot host the run (bc#7496).
        withhold_unsupported_loopback(&mut sandbox);
        match sandbox::preflight_sandbox_for_project(&sandbox, &project_root) {
            SandboxPreflight::Prepared => {}
            SandboxPreflight::Refused { reason, cause } => {
                return Err(unsatisfiable_confinement_error(&sandbox, &reason, cause));
            }
            SandboxPreflight::Unmeasured { reason } => {
                return Err(anyhow!("sandbox availability check did not run: {reason}"));
            }
        }
        Ok(Self {
            budget,
            sandbox,
            llm_mock: llm_mock::Mode::from_environment(),
            // `BURIN_SKIP_KEYCHAIN` closes only the durable stores: with it set,
            // the projection selects the in-memory backend and never Harn's
            // keyring, so an environment key still reaches the run's own
            // model calls. Replay disables staging on its own.
            provider_credentials: ProviderCredentialMode::Brokered,
            interactivity: EngineInteractivity::Interactive,
            project_root: Some(project_root),
            extra_trusted_github_cli_directory: None,
        })
    }

    pub fn with_project_root(mut self, project_root: impl Into<PathBuf>) -> Self {
        self.project_root = Some(canonical_project_root(project_root.into()));
        self
    }

    pub fn without_provider_credentials(mut self) -> Self {
        self.provider_credentials = ProviderCredentialMode::Disabled;
        self
    }

    pub fn non_interactive(mut self) -> Self {
        self.interactivity = EngineInteractivity::NonInteractive;
        self
    }

    fn resolved_provider_credential_mode(&self) -> ProviderCredentialMode {
        if !self.llm_mock.provider_io() {
            // A pure replay fixture fully replaces provider I/O. Native
            // credential staging is therefore both unnecessary and harmful
            // here: it can prompt or block on a durable store before the
            // deterministic VM gets a chance to consume its first fixture
            // response. A replay that goes live after its prefix stages
            // credentials exactly like a live run, because its later calls
            // reach the provider.
            ProviderCredentialMode::Disabled
        } else {
            self.provider_credentials
        }
    }

    /// Plain-words notice that the loopback grant was dropped on this host.
    pub fn loopback_notice(&self) -> Option<&str> {
        self.sandbox.loopback_withheld.as_deref()
    }

    /// Plain-words notice that the workspace's declared grants await approval.
    pub fn project_policy_notice(&self) -> Option<String> {
        self.sandbox.project_policy.notice()
    }

    /// Check the project's Python environment under this run's resolved permissions.
    pub fn python_environment_startup(&self) -> Option<PythonEnvironmentStartup> {
        python_environment_startup::inspect(self)
    }

    /// Startup permissions for a surface that builds its engine later.
    pub fn sandbox_setup_for_project(project_root: &Path) -> Result<SandboxStartup> {
        let config = Self::from_process_with_budget(project_root, BudgetConfig::default())?;
        Ok(SandboxStartup {
            loopback_notice: config.sandbox.loopback_withheld.clone(),
            project_policy: config.sandbox.project_policy.clone(),
        })
    }

    /// The project root used by this engine, including its process fallback.
    pub fn resolved_project_root(&self) -> PathBuf {
        resolve_project_root(self.project_root.as_deref())
    }

    /// The workspace selected by an embedding process when its invocation
    /// carries no explicit project argument.
    pub fn process_project_root() -> PathBuf {
        resolve_project_root(None)
    }
}

fn build_acp_server_config(
    pipeline: Option<String>,
    engine_config: EngineConfig,
    project_root: &Path,
    secret_provider: Option<Arc<dyn harn_vm::secrets::SecretProvider>>,
    // Host authority precedes every session policy, including isolated clients.
    boundary: harn_vm::llm::api::InferenceBoundary,
    startup_observation: Option<startup_observation::StartupObservation>,
    harn_logs: transport::HarnLogs,
) -> Result<AcpServerConfig> {
    harn_stdlib::install().context("install the Harn standard library for the Burin engine")?;
    let budget = engine_config.budget.into_budget_spec();
    let invocation_read_only_roots = engine_config.llm_mock.read_only_roots();
    let sandbox = engine_config.sandbox;
    let mut config = AcpServerConfig::new(pipeline)
        .with_auth_policy(harn_serve::AuthPolicy::allow_all())
        .with_runtime_configurator(Arc::new(BurinAcpRuntimeConfigurator {
            project_root: project_root.to_path_buf(),
            secret_provider,
            startup_observation,
            harn_logs,
        }))
        .with_sandbox(acp_sandbox_config(
            sandbox,
            &invocation_read_only_roots,
            project_root,
        ))
        .with_llm_overrides(None, burin_capability_overlay());
    if let Some(budget) = budget {
        config = config.with_budget(budget);
    }
    config.host_inference_boundary = Some(boundary);
    Ok(config)
}

/// Burin's capability overlay: the `[capabilities]` section of the repository
/// `harn.toml`, compiled in.
///
/// `scripts/generate-model-catalog.ts` exports the provider catalog with this
/// same section, so the catalog the model picker and evals read and the
/// capabilities every embedded server resolves come from one source. Without
/// it the runtime falls back to Harn's built-in rows, and a route the catalog
/// marks as fenced JSON is steered back to heredoc text (bc#9374).
pub fn burin_capability_overlay() -> Option<harn_vm::llm::capabilities::CapabilitiesFile> {
    static OVERLAY: std::sync::OnceLock<Option<harn_vm::llm::capabilities::CapabilitiesFile>> =
        std::sync::OnceLock::new();
    OVERLAY
        .get_or_init(|| {
            #[derive(Deserialize)]
            struct Manifest {
                capabilities: Option<harn_vm::llm::capabilities::CapabilitiesFile>,
            }
            toml::from_str::<Manifest>(include_str!("../../../../harn.toml"))
                .expect("harn.toml [capabilities] parses; the parity test pins it")
                .capabilities
        })
        .clone()
}

/// Resolve the active project root for in-process Harn startup. An explicit
/// caller root wins; otherwise this preserves the historical fallback contract:
/// `HARN_PROJECT_ROOT`, else the process cwd, canonicalized when possible.
fn resolve_project_root(explicit: Option<&Path>) -> PathBuf {
    if let Some(root) = explicit {
        return canonical_project_root(root.to_path_buf());
    }
    let root = std::env::var("HARN_PROJECT_ROOT")
        .ok()
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."));
    canonical_project_root(root)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::SANDBOX_ENV_LOCK;
    use harn_vm::orchestration::ProcessSandboxPreset;
    use std::io::Write;

    #[test]
    fn acp_config_carries_budget_and_process_sandbox_policy() {
        let _serialized = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME"]);
        let home = tempfile::tempdir().expect("private inference profile");
        guard.set("BURIN_HOME", home.path());
        std::fs::write(
            home.path().join("config.json"),
            r#"{"privacy":{"inferenceReach":"hostedOpenWeight","allowTrainingDiscounts":false}}"#,
        )
        .expect("write explicit fixture inference authority");
        // The static registry appends whichever of its rows exist on THIS host,
        // so `read_roots` is asserted by containment rather than verbatim. Every
        // other axis is exact: the point of this test is that the user's policy
        // is threaded through unchanged, not that the registry is empty.
        // `..Default::default()` for the same reason as the production literal
        // in `sandbox.rs`: a Harn release that ADDS a process-sandbox grant
        // fails an exhaustive literal with E0063, and a test literal breaks the
        // consumer gate exactly as a production one does.
        #[allow(clippy::needless_update)]
        let process = ProcessSandboxPolicy {
            presets: Some(vec![ProcessSandboxPreset::DeveloperToolchains]),
            read_roots: vec!["/opt/vendor-sdk".to_string()],
            write_roots: vec!["/opt/vendor-cache".to_string()],
            read_deny_roots: Vec::new(),
            allow_tcp_loopback: true,
            ..Default::default()
        };
        let config = build_acp_server_config(
            None,
            EngineConfig {
                budget: BudgetConfig {
                    max_cost_usd: Some(1.25),
                    max_tokens: Some(4096),
                    source: burin_tui_util::agent_config::SpendCeilingSource::UserConfig(
                        burin_tui_util::agent_config::SpendDimensions::Both,
                    ),
                },
                sandbox: SandboxConfig {
                    process: process.clone(),
                    network_allow: vec!["packages.example.org:443".into()],
                    ..SandboxConfig::default()
                },
                llm_mock: llm_mock::Mode::Off,
                provider_credentials: ProviderCredentialMode::Disabled,
                interactivity: EngineInteractivity::Interactive,
                project_root: None,
                extra_trusted_github_cli_directory: None,
            },
            Path::new("."),
            None,
            inference_privacy::host_boundary().expect("the saved privacy profile is valid"),
            None,
            transport::HarnLogs::Silenced,
        )
        .expect("the ACP config builds");
        assert_eq!(
            serde_json::to_value(
                config
                    .host_inference_boundary
                    .as_ref()
                    .expect("typed host floor")
            )
            .expect("serialize inference authority"),
            serde_json::json!({"reach": "hosted_open_weight", "allow_training_discounts": false}),
        );
        let budget = config.budget.expect("budget");
        assert_eq!(budget.llm_cost_usd, Some(1.25));
        assert_eq!(budget.llm_tokens, Some(4096));
        assert_eq!(config.sandbox.process.presets, process.presets);
        if cfg!(target_os = "macos") {
            let hosts = config
                .sandbox
                .child_network_allow
                .as_ref()
                .expect("Mac child proxy");
            assert!(hosts.contains(&"registry.npmjs.org:443".into()));
            assert!(hosts.contains(&"packages.example.org:443".into()));
        } else {
            assert!(config.sandbox.child_network_allow.is_none());
        }
        assert_eq!(config.sandbox.process.write_roots, process.write_roots);
        assert_eq!(
            config.sandbox.process.allow_tcp_loopback,
            process.allow_tcp_loopback
        );
        assert_eq!(
            config
                .sandbox
                .process
                .read_roots
                .first()
                .map(String::as_str),
            Some("/opt/vendor-sdk"),
            "the user's configured read roots come first and are not rewritten"
        );
        // The overlay the catalog was exported with reaches the server.
        harn_vm::llm::capabilities::set_user_overrides(config.llm_capability_overrides.clone());
        let caps = harn_vm::llm::capabilities::lookup("openrouter", "anthropic/claude-sonnet-4.6");
        harn_vm::llm::capabilities::clear_user_overrides();
        assert_eq!(caps.thinking_modes, vec!["adaptive".to_string()]);
    }

    #[test]
    fn process_engine_config_applies_persisted_profile_and_cli_precedence() {
        let _serialized = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().expect("config dir");
        // The session config file is resolved from `BURIN_HOME`, not
        // `BURIN_TUI_CONFIG_DIR` (that one owns the MCP config). Setting the
        // wrong one writes a config the loader never reads, and the assertions
        // below then pass or fail against the built-in default instead of the
        // persisted value.
        let guard =
            burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME", "BURIN_SANDBOX_CONFIG"]);
        guard.set("BURIN_HOME", dir.path());
        std::fs::write(
            dir.path().join("config.json"),
            r#"{"tui":{"session":{"sandboxProfile":"unrestricted"}}}"#,
        )
        .expect("write config");

        let persisted = EngineConfig::from_process_with_budget(
            EngineConfig::process_project_root(),
            BudgetConfig::default(),
        )
        .expect("interactive startup resolves the persisted profile");
        assert_eq!(
            persisted.sandbox.profile,
            SandboxProfileChoice::Unrestricted
        );
        assert_eq!(
            persisted.sandbox.profile_source,
            SandboxProfileSource::UserConfig
        );
        assert_eq!(
            persisted.sandbox.profile.effective_profile_name(),
            "unrestricted"
        );

        // The CLI arm asks for the CONFINED profile, so on a host with no OS
        // backend it is refused at startup rather than resolved.
        // That refusal still answers the precedence question
        // this test exists for: it names who chose the profile. Asserting one
        // shape or the other keeps the claim on both host classes instead of
        // skipping the arm where confinement is unavailable, which is the only
        // place the refusal itself can be observed.
        let overridden = EngineConfig::from_process_with_budget_and_sandbox_profile(
            EngineConfig::process_project_root(),
            BudgetConfig::default(),
            Some("worktree"),
        );
        match overridden {
            Ok(overridden) => {
                assert_eq!(overridden.sandbox.profile, SandboxProfileChoice::Worktree);
                assert_eq!(
                    overridden.sandbox.profile_source,
                    SandboxProfileSource::CommandLine
                );
                // The product name the operator typed and the Harn profile it
                // resolves to are deliberately different. `worktree` is Burin's
                // word for "scope the workspace and confine the children";
                // `os_hardened` is the Harn profile that keeps the second half
                // true when an ambient `HARN_HANDLER_SANDBOX` says otherwise.
                assert_eq!(
                    overridden.sandbox.profile.effective_profile_name(),
                    "os_hardened"
                );
            }
            Err(error) => {
                let text = error.to_string();
                assert!(
                    text.contains("`--sandbox-profile` asked for it"),
                    "the refusal must attribute the profile to the command line, \
                     which is the precedence this test asserts: {text}"
                );
                // The profile that got refused must be the one the CLI asked
                // for, not the persisted `unrestricted`, or the CLI value never
                // took precedence. This reads the `Details:` field rather than
                // searching the whole message: the remedy sentence above it
                // contains the word `unrestricted` in every refusal, so a bare
                // substring search would have asserted nothing.
                assert!(
                    text.contains("Sandbox profile `worktree`"),
                    "the refused profile must be the one the CLI asked for: {text}"
                );
            }
        }
    }

    #[test]
    fn process_engine_config_rejects_invalid_persisted_profile_shapes() {
        let _serialized = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().expect("config dir");
        let guard =
            burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME", "BURIN_SANDBOX_CONFIG"]);
        guard.set("BURIN_HOME", dir.path());

        for invalid in ["null", "true", "7", "[]", "{}", "\"  \""] {
            std::fs::write(
                dir.path().join("config.json"),
                format!(
                    "{{\"tui\":{{\"session\":{{\"sandboxProfile\":{invalid},\"gitCheckpoint\":true}}}}}}"
                ),
            )
            .expect("write invalid config");
            let error = EngineConfig::from_process_with_budget(
                EngineConfig::process_project_root(),
                BudgetConfig::default(),
            )
            .expect_err("invalid persisted profile must fail engine startup");
            assert!(
                error.to_string().contains("sandboxProfile"),
                "invalid value {invalid} produced unrelated error: {error}"
            );
        }
    }

    #[test]
    fn non_interactive_and_prepared_discovery_are_orthogonal() {
        let non_interactive = EngineConfig::default().non_interactive();
        assert_eq!(
            non_interactive.interactivity,
            EngineInteractivity::NonInteractive
        );
        assert_eq!(
            non_interactive
                .without_provider_credentials()
                .provider_credentials,
            ProviderCredentialMode::Disabled
        );
    }

    #[test]
    fn deterministic_replay_never_stages_provider_credentials() {
        for llm_mock in [
            llm_mock::Mode::Replay(PathBuf::from("fixture.jsonl")),
            llm_mock::Mode::EnvironmentReplay(PathBuf::from("fixture.jsonl")),
        ] {
            let config = EngineConfig {
                llm_mock,
                provider_credentials: ProviderCredentialMode::Brokered,
                ..EngineConfig::default()
            };
            assert_eq!(
                config.resolved_provider_credential_mode(),
                ProviderCredentialMode::Disabled
            );
        }
    }

    /// bc#8381's falsifier, on the assembly the IDE will use.
    ///
    /// The IDE reaches the ACP server through `run_acp_stdio_server`, which
    /// builds its config from `EngineConfig` exactly as the channel transport
    /// does. Assert the RESOLVED profile that travels to Harn, not that a
    /// setting exists: a check that reads `config.json` back passes vacuously,
    /// because the whole defect was a surface that never asked the resolver.
    ///
    /// Both arms run so the assertion cannot pass by the persisted value
    /// happening to equal the default. The confined arm is the negative
    /// control: with no persisted profile the same path must still resolve to
    /// the confined default rather than to nothing.
    ///
    /// On a host with no OS confinement backend that confined arm is refused at
    /// startup instead of resolving, so it asserts one shape
    /// or the other. A refusal that names the confined profile answers the same
    /// question a resolution does: the default arm chose confinement, and the
    /// host, not the resolver, is what stopped it.
    #[test]
    fn the_stdio_server_config_carries_the_resolved_sandbox_profile() {
        use harn_vm::orchestration::SandboxProfile;

        let _lock = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let burin_home = tempfile::tempdir().expect("create a BURIN_HOME");
        let guard =
            burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME", "BURIN_SANDBOX_CONFIG"]);
        guard.set("BURIN_HOME", burin_home.path());

        let resolve = |persisted: Option<&str>| -> Result<Option<SandboxProfile>, String> {
            let path = burin_home.path().join("config.json");
            match persisted {
                Some(profile) => std::fs::write(
                    &path,
                    format!(r#"{{"tui":{{"session":{{"sandboxProfile":"{profile}"}}}}}}"#),
                )
                .expect("write config.json"),
                None => {
                    let _ = std::fs::remove_file(&path);
                }
            }
            let engine_config = EngineConfig::from_process_with_budget_and_sandbox_profile(
                EngineConfig::process_project_root(),
                BudgetConfig::default(),
                None,
            )
            .map_err(|error| error.to_string())?;
            let project_root = engine_config.resolved_project_root();
            Ok(build_acp_server_config(
                None,
                engine_config,
                &project_root,
                None,
                inference_privacy::host_boundary().map_err(|error| error.to_string())?,
                None,
                transport::HarnLogs::Silenced,
            )
            .map_err(|error| error.to_string())?
            .sandbox
            .requested_profile)
        };

        let unrestricted = resolve(Some("unrestricted"))
            .expect("an unrestricted profile needs no OS backend, so it must resolve on any host");
        assert_eq!(
            unrestricted,
            Some(SandboxProfile::Unrestricted),
            "a persisted sandboxProfile must reach Harn as the requested profile"
        );

        match resolve(None) {
            Ok(default_profile) => {
                assert_eq!(
                    default_profile,
                    Some(SandboxProfile::OsHardened),
                    "with nothing persisted the same path must still request the confined default"
                );
                assert_ne!(
                    unrestricted, default_profile,
                    "the two arms must differ, or this test cannot see the setting at all"
                );
            }
            Err(text) => {
                // Read the `Details:` field, not the whole message: the remedy
                // sentence in every refusal contains the word `unrestricted`,
                // so a bare substring search would assert nothing here.
                assert!(
                    text.contains("Sandbox profile `worktree`"),
                    "with nothing persisted the refused profile must be the confined product \
                     default, or the resolver did not choose confinement: {text}"
                );
            }
        }
    }

    #[test]
    fn replay_projects_the_fixture_into_the_pipeline_owned_environment() {
        let _environment = burin_tui_util::test_env::EnvGuard::new(&[llm_mock::REPLAY_PATH_ENV]);
        // The old engine-local mutex did not exclude the snapshot tests that
        // write this same key through the shared owner. Assert that this
        // actual replay path takes their lock, without a scheduler-dependent
        // race or sleeping to hope another writer runs at the right time.
        let conflict = std::panic::catch_unwind(burin_tui_util::test_env::lock);
        assert!(conflict.is_err(), "replay must hold the shared writer lock");
        let mut fixture = tempfile::NamedTempFile::new().expect("create fixture");
        writeln!(fixture, r#"{{"text":"pipeline-owned"}}"#).expect("write fixture");

        let mut config = EngineConfig::default().without_provider_credentials();
        config.llm_mock = llm_mock::Mode::Replay(fixture.path().to_path_buf());
        config.llm_mock.prepare().expect("prepare replay");
        let project = tempfile::tempdir().unwrap();
        let launcher = crate::transport::launcher_environment(&config, project.path()).unwrap();
        let session = launcher
            .launch(
                harn_vm::security::EnvironmentPolicyKind::Inherited,
                Vec::new(),
            )
            .unwrap();
        let environment =
            harn_vm::security::resolve_env(&session, &|_| None, &|_, _| None).unwrap();
        assert_eq!(
            environment.get(llm_mock::REPLAY_PATH_ENV),
            Some(
                &fixture
                    .path()
                    .canonicalize()
                    .unwrap()
                    .to_string_lossy()
                    .into_owned()
            )
        );
        assert!(
            std::env::var_os(llm_mock::REPLAY_PATH_ENV).is_none(),
            "the replay environment must not leak after the engine exits"
        );
    }

    #[test]
    fn replay_rejects_two_fixture_delivery_channels() {
        let environment = burin_tui_util::test_env::EnvGuard::new(&[llm_mock::REPLAY_PATH_ENV]);
        environment.set(llm_mock::REPLAY_PATH_ENV, "ambient.jsonl");

        let error = llm_mock::Mode::Replay(PathBuf::from("flag.jsonl"))
            .prepare()
            .expect_err("two replay channels must fail closed");

        assert!(
            error.to_string().contains("configured twice"),
            "duplicate fixture error should identify the conflicting channels: {error}"
        );
    }

    #[test]
    fn live_and_record_modes_preserve_configured_provider_credentials() {
        for llm_mock in [
            llm_mock::Mode::Off,
            llm_mock::Mode::Record(PathBuf::from("recording.jsonl")),
            llm_mock::Mode::ReplayThenLive(PathBuf::from("prefix.jsonl")),
            llm_mock::Mode::EnvironmentReplayThenLive(PathBuf::from("prefix.jsonl")),
        ] {
            let config = EngineConfig {
                llm_mock,
                provider_credentials: ProviderCredentialMode::Brokered,
                ..EngineConfig::default()
            };

            assert_eq!(
                config.resolved_provider_credential_mode(),
                ProviderCredentialMode::Brokered
            );
        }
    }

    #[test]
    fn empty_llm_recording_fails_without_creating_a_fixture() {
        let root = tempfile::tempdir().expect("root");
        let path = root.path().join("recording.jsonl");

        let error = llm_mock::persist_recording(&path)
            .expect_err("an empty recording must not look successful");

        assert!(error.to_string().contains("no provider responses"));
        assert!(!path.exists());
    }

    /// A recording is a canonical versioned fixture: the header a
    /// `liveAfterCalls` handoff extends, and the scope every agent call
    /// carries. The legacy per-line writer could express neither, and refused
    /// the first `agent.main` response outright.
    #[test]
    fn recording_writes_a_versioned_fixture_that_replay_loads() {
        let _lock = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        // The replay tests write this variable under the shared owner, not the
        // sandbox lock, so only this guard keeps their value out of `prepare`.
        let _replay_path = burin_tui_util::test_env::EnvGuard::new(&[llm_mock::REPLAY_PATH_ENV]);
        let root = tempfile::tempdir().expect("root");
        let path = root.path().join("recorded/run.jsonl");
        let mut main =
            harn_vm::llm::parse_llm_mock_value(&json!({"text": "Done."})).expect("agent response");
        main.scope = "agent.main".to_string();
        let auxiliary =
            harn_vm::llm::parse_llm_mock_value(&json!({"text": "{}"})).expect("aux response");

        llm_mock::write_recording(&path, vec![main, auxiliary]).expect("persist recording");

        let body = std::fs::read_to_string(&path).expect("read fixture");
        let header: Value =
            serde_json::from_str(body.lines().next().expect("header line")).expect("header");
        assert_eq!(header, json!({"schemaVersion": 1, "strictScopes": false}));
        let fixture = harn_vm::llm::load_llm_mocks_jsonl(&path).expect("Harn parses it");
        assert_eq!(fixture.schema_version, 1);
        let entries: Vec<_> = fixture
            .mocks
            .iter()
            .map(|mock| (mock.scope.as_str(), mock.text.as_str(), mock.sticky))
            .collect();
        assert_eq!(
            entries,
            [("agent.main", "Done.", false), ("default", "{}", false)]
        );

        let replay = llm_mock::Mode::replay(path.clone());
        assert_eq!(replay, llm_mock::Mode::Replay(path));
        assert!(!replay.provider_io(), "a recording has no live tail");
        replay.prepare().expect("--llm-mock accepts the recording");
    }

    /// A fixture that goes live after its prefix gets the run's provider I/O,
    /// so its live calls have the credential and network grants a live run has.
    #[test]
    fn a_live_tail_fixture_gets_provider_io() {
        let root = tempfile::tempdir().expect("root");
        let path = root.path().join("live-tail.jsonl");
        std::fs::write(
            &path,
            "{\"schemaVersion\":1,\"strictScopes\":false,\"liveAfterCalls\":1}\n\
             {\"id\":\"first\",\"scope\":\"agent.main\",\"consume\":\"once\",\"match\":\"*\",\"text\":\"Done.\"}\n",
        )
        .expect("write fixture");

        let mode = llm_mock::Mode::replay(path.clone());

        assert_eq!(mode, llm_mock::Mode::ReplayThenLive(path));
        assert!(mode.provider_io());
    }

    /// An unreadable fixture stays a pure replay, so `prepare` reports the
    /// loader's error instead of the run staging credentials for it.
    #[test]
    fn an_unloadable_replay_fixture_stays_a_pure_replay() {
        let mode = llm_mock::Mode::replay(PathBuf::from("/nonexistent/fixture.jsonl"));

        assert_eq!(
            mode,
            llm_mock::Mode::Replay(PathBuf::from("/nonexistent/fixture.jsonl"))
        );
        assert!(!mode.provider_io());
    }

    #[test]
    fn an_unloadable_environment_replay_refuses_before_provider_io() {
        let environment = burin_tui_util::test_env::EnvGuard::new(&[llm_mock::REPLAY_PATH_ENV]);
        environment.set(llm_mock::REPLAY_PATH_ENV, "/nonexistent/fixture.jsonl");
        let mode = llm_mock::Mode::from_environment();
        assert!(!mode.provider_io());
        assert!(mode.prepare().is_err());
    }
}
