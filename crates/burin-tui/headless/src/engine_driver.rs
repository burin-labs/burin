//! In-process harn engine driver for the engine-backed subcommands (#1366/#1379).
//!
//! `agent` (and, minimally, `scan`) drive `burin-tui-engine`'s
//! [`ChannelTransport`] directly — initialize -> session/new -> session/prompt —
//! with NO `harn serve acp` subprocess. This is the headless peer of the TS
//! TUI's `harn-vm-bridge` path, collapsed to a single blocking turn that returns
//! the final assistant text + tool-call trace as a JSON value.
//!
//! Modeled on `crates/burin-tui/engine/examples/spike.rs`: the engine future is
//! `!Send`, so [`ChannelTransport::spawn`] runs it on its own thread with a
//! current-thread runtime; here we use a small multi-thread runtime just to
//! `block_on` the frame-draining loop with timeouts.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use burin_tui_engine::{
    bring_up, decode_frame, prepared_headless_coding_run, ready_prepared_run,
    sandbox_policy_report, session_prompt_params, AcpClientTransport, AuthorityRequirement,
    AuthorityUse, BringUpConfig, BudgetConfig, ChannelTransport, EngineConfig, ExecutionOutcome,
    HeadlessPreparedRunConfig, NdjsonAuthorityReceiptSink, PreparedRun, PreparedRunExecutor,
    RenderEvent, SessionCloseOutcome, StartupSessionRequest, Transport,
};
use burin_tui_host::{BurinHostResponder, EscapingLabelPolicy, HostConfig, PermissionPolicy};
use burin_tui_permissions::permission_policy::{ApprovalMode, ApprovalResolver, TrustLevel};
// The per-frame turn reduction lives in the shared, UI-free session-core crate
// (burin#3754). `ToolCallEvent`/`StanceTransitionEvent` are re-exported so this
// module's public `AgentTurn` fields and `agent_turn_to_value` keep their type
// names, and downstream `crate::engine_driver::{ToolCallEvent, ...}` paths still
// resolve.
pub use burin_tui_protocol::BudgetExhaustedInfo as BudgetExhaustedStatus;
use burin_tui_session_core::{
    assistant_messages_for_turn, assistant_text_for_turn, Reduction, TurnAccumulator,
};
pub use burin_tui_session_core::{DelegatedUsage, ProviderCallAttempt};
pub use burin_tui_session_core::{PipelineLogEvent, StanceTransitionEvent, ToolCallEvent};
use burin_tui_util::{
    skill_state::SkillStateSnapshot,
    usage_store::{UsageCheckpoint, UsageTotals},
    workspace_mode::WorkspaceMode,
};
use serde_json::{Map, Value};

use crate::control_events::ControlPlan;
use crate::interrupt::{OperatorSignals, StopWatch};
use crate::session_goal_input::link_requirement_from_overlay;
use crate::session_goal_input::{bind_prepared_verifier_authority, PreparedVerifierAuthority};
use crate::terminal_outcome::{late_terminal_annotation, turn_incomplete_reason};

mod command_consent;
pub(crate) use command_consent::{command_consent_for, escaping_label_policy_for};
mod coordinator_notifications;
mod coordinator_wake;
use coordinator_wake::stop_run;
mod envelope;
mod host_request;
mod mid_run_controls;
mod pipeline_input_overlay;
mod pipeline_once;
mod prompt_budget;
mod prompt_drain;
mod prompt_terminal;
mod runtime;
mod session_close;
pub use host_request::HostRequestRecord;
use runtime::execute_prepared_agent_turn;
pub use runtime::{AgentTurnRuntime, ControlSocketSpec};
pub(crate) use session_close::session_close_outcome;

pub use burin_tui_session_core::ProviderAttempts;
pub use envelope::agent_turn_to_value;
use mid_run_controls::{
    attach_remote_controls, bind_control_endpoint, send_delivery, ControlDispatch,
    CoordinatorCeiling, SharedDeliveries,
};
use pipeline_input_overlay::{declared_model_call_providers, pipeline_input_overlay_for_runtime};
pub use pipeline_once::run_pipeline_once;
// Re-exported for the budget and inactivity tests, which reach them through
// this module.
#[cfg(test)]
use pipeline_once::{non_agent_pipeline_drain_window, pipeline_budget};
use prompt_drain::{drain_after_inactivity_timeout, drain_prompt_turn, DrainWindow};
pub(crate) use prompt_terminal::PromptResponseError;
// Re-exported for the driver tests, which reach the drain through
// `use super::*` on this module.
#[cfg(test)]
use prompt_drain::drain_prompt_turn_uncontrolled;
use prompt_terminal::{finish_agent_turn, AgentTurnContext, DrainedPromptTurn};

static PIPELINE_INPUT_ENV_LOCK: Mutex<()> = Mutex::new(());
static RUN_AUTHORITY_SEQUENCE: AtomicU64 = AtomicU64::new(0);

/// The longest run this host will authorize, whatever `--timeout` asked for.
///
/// Harn carries a deadline in signed milliseconds, so this is a representation
/// bound rather than a product policy, and `agent --timeout` already refuses a
/// larger value with a usage error. It is stated as the run's time ceiling
/// anyway: a ceiling that copies the request in one of its dimensions is a
/// comparison of a value against itself, which is the whole shape bc#8537
/// exists to remove.
const HOST_TIME_CEILING: Duration = Duration::from_millis(i64::MAX as u64);

/// The outcome of one in-process agent turn.
#[derive(Default, Debug)]
pub struct AgentTurn {
    /// Concatenated visible assistant text. Empty when the model produced no
    /// final response (the no-response case → exit 70).
    pub assistant_text: String,
    /// Visible assistant text grouped by provider iteration. This preserves
    /// intermediate narration/progress for portal and transcript forensics while
    /// `assistant_text` remains the final command-compatible answer.
    pub assistant_messages: Vec<String>,
    /// The `session/prompt` JSON-RPC result, if the turn reached a terminal
    /// response (vs timing out).
    pub prompt_result: Option<Value>,
    /// The canonical text captured from `runtime.set_result`, if the pipeline
    /// produced one.
    pub runtime_result: Option<Value>,
    /// The RESOLVED feature-flag map (flag key -> resolved variant) the executing
    /// pipeline reported via `runtime.set_resolved_flags`, if any. This is the
    /// witness of what the pipeline ACTUALLY applied — distinct from the flag
    /// overlay the eval requested — so a stale-pipeline binary that silently drops
    /// an armed flag is caught at the eval's subset assertion instead of being
    /// mis-scored. `None` when the pipeline did not report one.
    pub resolved_flags: Option<Value>,
    /// The RUN FEATURE AUDIT TRAIL source (flag-eval records + expected-active
    /// manifest) the pipeline reported via `runtime.set_feature_audit` when
    /// `agent.feature_audit_trail` was ON. Surfaced in the `--print-json` envelope as
    /// `feature_audit` so a post-run reader (`harn run features` / the
    /// harness-debugger `feature_audit` MCP tool) can audit expected vs resolved vs
    /// fired. `None` when the flag was OFF (the default).
    pub feature_audit: Option<Value>,
    /// The concurrent-agent START-GATE decision the pipeline reported via
    /// `runtime.set_peer_coordination` (`{active, verdict, worktree_path,
    /// peer_count, elapsed_ms, session_id}`). Surfaced in the `--print-json`
    /// envelope as `peer_coordination` so a reader sees the verdict directly
    /// instead of inferring it from lease files and worktree side effects.
    /// `None` when the pipeline never reached the gate.
    pub peer_coordination: Option<Value>,
    /// Harn's abandonment record for a run its terminal policy convicted of
    /// not doing the work, forwarded by the pipeline through
    /// `runtime.set_abandonment`. `None` means the rule did not convict this
    /// run, never that it was not checked. See
    /// [`burin_tui_host::HostSessionControls::abandonment`].
    pub abandonment: Option<Value>,
    /// The PRODUCT-WRITTEN COMPLETION RECEIPT for this run, forwarded by the
    /// pipeline through `runtime.set_completion_receipt`: what ended the run and
    /// what closed each acceptance row, decided by the completion gate itself.
    /// Surfaced in the `--print-json` envelope as `completion_receipt` so a
    /// reader stops rebuilding that answer from words in a run record. `None`
    /// means the gate never reached a decision, never that the run passed. See
    /// [`burin_tui_host::HostSessionControls::completion_receipt`].
    pub completion_receipt: Option<Value>,
    /// The CONTEXT-ASSEMBLY RECEIPT for the turn, forwarded by the pipeline
    /// through `runtime.set_context_assembly`: which guidance files, context
    /// layers, and tools reached the model, and at what size. Surfaced in the
    /// `--print-json` envelope as `context_assembly` so a reader auditing a run
    /// can answer "did the repository guidance reach the model" from the
    /// product's own record instead of grepping a session store that never
    /// held the assembled prompt. `None` means no turn published one. See
    /// [`burin_tui_host::HostSessionControls::context_assembly`].
    pub context_assembly: Option<Value>,
    /// WHICH PIPELINES TREE THIS RUN LOADED, from the one resolver, captured
    /// at the ensure that pinned it. Carried on the turn rather than read back
    /// from a process-global so that a process which repins between runs
    /// reports the tree each run actually used. `None` means the run never
    /// reached the pin, which is a different fact from "resolved to the
    /// default". bc#8736.
    pub pipeline_root: Option<burin_tui_util::paths::PipelineRootProvenance>,
    /// Ordered tool-call names observed during the turn.
    pub tool_calls: Vec<String>,
    /// Ordered canonical tool lifecycle events observed during the turn.
    pub tool_call_events: Vec<ToolCallEvent>,
    /// Ordered, redacted Harn pipeline diagnostics observed during the turn.
    pub pipeline_logs: Vec<PipelineLogEvent>,
    /// Diagnostics omitted after the per-turn retention bound was reached.
    pub pipeline_logs_dropped: u64,
    pub phase_progress: Vec<Value>,
    pub phase_progress_dropped: u64,
    pub first_provider_dispatch: Option<Value>,
    pub startup_timing: Option<Value>,
    pub workspace_index_preparation: Option<burin_tui_engine::WorkspaceIndexPreparation>,
    pub compiler_wrapper_applications: Option<burin_tui_engine::CompilerWrapperApplications>,
    /// Ordered read-only stance lifecycle transitions observed during the turn.
    pub stance_transitions: Vec<StanceTransitionEvent>,
    /// Ordered skill activation/load-state snapshots observed during the turn.
    pub skill_states: Vec<SkillStateSnapshot>,
    /// Goal observations emitted by the live Harn process. Contains hashes only.
    pub session_goal_observations: Vec<burin_tui_protocol::SessionGoalObservation>,
    /// Ordered host requests with Harn-owned value-free caller attribution.
    pub host_requests: Vec<HostRequestRecord>,
    /// Ordered outbound ACP control requests the driver issued before and
    /// during the turn.
    pub control_requests: Vec<String>,
    /// Receipts for the declared mid-run control events (stop / steer):
    /// `{ fired: [...], unfired: [...] }`. `None` when the run declared none.
    ///
    /// `unfired` is the load-bearing half. A control-event test asserts on this
    /// because the terminal alone cannot prove the control was reached: a run
    /// that never got far enough to be stopped, and one whose stop was
    /// delivered and honored, both end without a natural terminal.
    pub control_events: Option<Value>,
    /// The harn session id from `session/new`.
    pub session_id: String,
    pub session_close: SessionCloseOutcome,
    /// The store selected by the engine that journaled this turn.
    pub session_projection: Option<burin_tui_engine::SessionRunRecordProjection>,
    /// The live ACP mode observed for the session after any mode switch.
    pub session_mode_id: Option<String>,
    /// True when a terminal response/error or drained budget status landed;
    /// false when the inactivity timeout ended the turn.
    pub completed: bool,
    /// Why `completed` is false, including the post-timeout boundary cases.
    pub incomplete_reason: Option<String>,
    /// A non-natural terminal sealed AFTER the agent already ended the turn
    /// naturally. It is reported so a reader can go and look, and it is never
    /// what decided `incomplete_reason`.
    pub late_terminal: Option<String>,
    /// Whether the typed terminal arrived after a final response had already
    /// been produced. Carried from the accumulator because only the frame order
    /// knows it.
    pub terminal_sealed_after_response: bool,
    /// Set when a `budget_exhausted` status was the captured terminal outcome.
    pub budget_exhausted: Option<BudgetExhaustedStatus>,
    /// How many inactivity windows the drain spent waiting on a tool call the
    /// agent had issued and that had not settled. Zero on a turn where the
    /// engine never went quiet under an outstanding call, which is the ordinary
    /// case. A non-zero count says the turn ran longer than the quiet-stretch
    /// bound on purpose, and by how many windows, so a slow review is
    /// attributable to the tool it was waiting on instead of reading as a
    /// harness that lost contact.
    pub tool_call_inactivity_extensions: u32,
    /// Harn-owned typed terminal success/failure authority.
    pub terminal_outcome: Option<Value>,
    /// Harn's task assessment, independent of whether this turn delivered a reply.
    pub goal_outcome: Option<Value>,
    /// Final cumulative Harn usage totals observed during the turn.
    pub usage_totals: UsageTotals,
    pub physical_usage: Option<burin_tui_session_core::LiveUsageSnapshot>,
    pub direct_physical_usage: Option<burin_tui_session_core::LiveUsageSnapshot>,
    /// Cumulative per-iteration usage observations used by the conversation
    /// writer to preserve the turn's incremental timeline.
    pub usage_checkpoints: Vec<UsageCheckpoint>,
    /// `iteration_end` count, equivalent to completed LLM calls.
    pub llm_call_count: u64,
    /// `iteration_start` count, including calls that wedge before iteration end;
    /// paired with `llm_call_count` to expose incomplete attempts.
    pub iteration_attempts: u64,
    /// The model request the person's inference boundary refused, if any.
    pub inference_refusal: Option<burin_tui_protocol::IterationProviderError>,
    pub key_rejection: Option<burin_tui_protocol::IterationProviderError>,
    /// Harn-owned provider request/retry totals projected through typed live
    /// checkpoints. Absent when every logical call succeeded on its first
    /// request, matching Harn's sparse usage contract.
    pub provider_attempts: Option<ProviderAttempts>,
    /// Per-invocation provider caller records emitted by Harn's logging
    /// middleware, including failures before an `iteration_end` event.
    pub provider_call_attempts: Vec<ProviderCallAttempt>,
    /// Usage of delegated children (readers, verifier votes), which the
    /// parent-only `usage_totals` leave out.
    pub delegated_usage: DelegatedUsage,
    /// The driver rendered a local dry-run preview. Presentation output alone
    /// cannot witness provider I/O on this path.
    pub local_preview: bool,
    /// Wall-clock duration of the `session/prompt` turn (driver-measured, this
    /// run only). Set by [`run_agent_turn`] around the prompt round-trip.
    pub wall_clock_ms: u64,
    /// Driver-measured ms to first model text or tool call; `None` for no output.
    pub ttft_ms: Option<u64>,
    /// Harn's settled speed measurement of each model call this turn.
    pub inference_speeds: Vec<burin_tui_protocol::ACPInferenceSpeedUpdateMetaHarn>,
    /// Latest `burin.escalation_receipt.v1` for `--print-json` and the meter;
    /// `None` when no cheap-to-frontier escalation occurred.
    pub escalation_receipt: Option<Value>,
    /// Harn-owned terminal authority accounting for this run.
    pub authority_receipt: Option<Value>,
    /// Durable NDJSON stream containing startup, readiness, and terminal receipts.
    pub authority_receipt_path: Option<String>,
    /// The sandbox policy this run executed under, as `burin.sandbox_policy.v1`.
    ///
    /// This is session evidence, not a diagnostic: it reports the policy that
    /// was in force rather than a list of roots that some resolver inferred, so
    /// two runs are comparable and a surprising refusal can be read against a
    /// named registry version instead of guessed at.
    pub sandbox_policy: Option<Value>,
    /// What the build preflight measured before this run started, as
    /// `burin.build_preflight.v1`.
    ///
    /// Session evidence, like `sandbox_policy` above, and the readable half of
    /// bc#8865. The preflight resolves the compiler wrapper and the build
    /// output directory this project's Rust builds depend on, and it reports
    /// `unmeasured` rather than a verdict when it could not tell. That reason
    /// used to be dropped, so a host where the preflight can never fire — a
    /// Linux runner with seccomp and no Landlock, where the profile the
    /// product resolves cannot install — looked exactly like a host where it
    /// fired and found nothing wrong.
    pub build_preflight: Option<Value>,
    pub python_environment_startup: Option<Value>,
    /// The spend ceiling this run was measured against, as
    /// `burin.spend_ceiling.v1`.
    ///
    /// Session evidence, like `sandbox_policy` above. A budget stop that does
    /// not say which setting armed the ceiling leaves the reader guessing which
    /// of three layers to edit, and a run that did NOT stop is unreadable
    /// without knowing whether a ceiling existed at all (bc#8376).
    pub spend_ceiling: Option<Value>,
    /// The environment policy this run's children executed under, by name.
    ///
    /// Session evidence, like `sandbox_policy` above. The agent's children no
    /// longer inherit the launching shell, so a tool that cannot see a
    /// variable needs somewhere to read why: `dropped` names it. A run that
    /// cannot authenticate reads its missing credential in `declared_absent`
    /// rather than as an opaque provider error. Names only, never values
    /// (bc#8690).
    pub environment_policy: Option<Value>,
}

impl AgentTurn {
    pub fn observed_provider_requests(&self) -> Option<u64> {
        burin_tui_session_core::observed_provider_requests(
            self.physical_usage.as_ref(),
            self.first_provider_dispatch.is_some(),
        )
    }

    /// Logical attempt metric, including iteration and output lower bounds.
    /// Use `observed_provider_requests` to establish physical provider contact.
    pub fn observed_llm_call_attempts(&self) -> u64 {
        let observed_provider_output =
            !self.local_preview && (self.ttft_ms.is_some() || !self.tool_call_events.is_empty());
        let lower_bound_attempts =
            if observed_provider_output || self.first_provider_dispatch.is_some() {
                1
            } else {
                0
            };
        self.provider_attempts
            .map(|attempts| attempts.total)
            .unwrap_or(self.llm_call_count)
            .max(lower_bound_attempts)
            .max(u64::try_from(self.provider_call_attempts.len()).unwrap_or(u64::MAX))
    }
}

/// Drive one agent turn end-to-end against the in-process engine.
///
/// `prompt_turn_timeout` bounds inactivity while streaming the turn;
/// `wall_clock_timeout` optionally bounds the prompt turn's total elapsed time.
/// The init/session-new round-trips use a fixed 30s bound (as in the spike).
///
/// `permission_policy` decides how a `session/request_permission` -- the user's
/// own rules saying `ask` -- is answered. Every headless agent session enters
/// ACP `code` mode so Harn may persist its own session/runtime state. Headless
/// has no human to prompt, so every mode fails closed through
/// [`PermissionPolicy::DenyAll`], unless a control socket gives the run a
/// controller to forward the ask to ([`PermissionPolicy::Forward`]); ACP mode
/// is not a second approval policy.
///
/// A Harn command-policy consent request is a DIFFERENT question and is settled
/// by [`command_consent_for`] against run authority instead. See
/// [`burin_tui_host::CommandConsentPolicy`] and [`crate::subcommands`].
///
/// The responder is the thin [`BurinHostResponder`] (not the null
/// `LocalHostResponder`): it serves project/session/runtime facts while
/// deterministic filesystem, git, search, scanner, and process operations run
/// inside harn-hostlib installed by `burin-tui-engine`.
/// The engine configuration an agent turn runs under, and so the one a
/// preflight must ask about that turn's confinement. A preflight that built its
/// own would answer for a different run.
pub(crate) fn agent_turn_engine_config(
    budget: BudgetConfig,
    sandbox_profile: Option<&str>,
    agent_mode: &str,
    canonical_project_root: &Path,
    read_roots: &[String],
) -> Result<EngineConfig> {
    let mut config = EngineConfig::from_process_with_budget_sandbox_profile_and_mode(
        canonical_project_root,
        budget,
        sandbox_profile,
        agent_mode,
    )?
    .non_interactive();
    for root in read_roots {
        if !config.sandbox.external_read_roots.contains(root) {
            config.sandbox.external_read_roots.push(root.clone());
        }
    }
    Ok(config)
}

pub fn run_agent_turn(
    project_root: &str,
    task: &str,
    prompt_turn_timeout: Duration,
    wall_clock_timeout: Option<Duration>,
    permission_policy: PermissionPolicy,
    runtime_config: AgentTurnRuntime<'_>,
) -> Result<AgentTurn> {
    // One driver runtime and one signal subscription cover preparation and
    // the prompt. A stop must reach the owner of a stalled probe child.
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .context("build driver runtime")?;
    // An answer given for this run alone does not follow the ledger.
    let trust = runtime_config
        .explicit_workspace_trust
        .is_none()
        .then(|| burin_tui_util::workspace_trust::TrustWatch::new(project_root));
    let mut signals =
        OperatorSignals::install(&runtime, runtime_config.controller_lifeline(), trust)?;
    let canonical_project_root =
        std::fs::canonicalize(project_root).unwrap_or_else(|_| PathBuf::from(project_root));
    let canonical_project_root_text = canonical_project_root.to_string_lossy().into_owned();
    let approval_available = runtime_config.approval_available;
    let escaping_labels = escaping_label_policy_for(runtime_config.command_policy.as_deref())?;
    let provider_io = !runtime_config.dry_run && runtime_config.llm_mock.provider_io();
    let mut engine_config = agent_turn_engine_config(
        runtime_config.budget,
        runtime_config.sandbox_profile.as_deref(),
        runtime_config.agent_mode,
        &canonical_project_root,
        &runtime_config.read_roots,
    )?;
    if let Some(notice) = engine_config.loopback_notice() {
        eprintln!("{notice}");
    }
    if let Some(notice) = engine_config.project_policy_notice() {
        eprintln!("{notice}");
    }
    if let Some(notice) = burin_tui_util::burin_dir::linked_records_notice(&canonical_project_root)
    {
        eprintln!("{notice}");
    }
    if let Some(notice) =
        burin_tui_util::lifecycle_hooks::not_run_here_notice(&canonical_project_root)
    {
        eprintln!("{notice}");
    }
    let python_environment_startup = engine_config.python_environment_startup();
    if let Some(notice) = python_environment_startup
        .as_ref()
        .and_then(|check| check.notice())
    {
        eprintln!("{notice}");
    }
    let python_environment_startup = python_environment_startup.map(|check| check.report());
    if !provider_io {
        engine_config = engine_config.without_provider_credentials();
    }
    engine_config.llm_mock = runtime_config.llm_mock.clone();
    // The public timeout bounds the prompt phase. The lease also covers the
    // fixed initialize/session-new startup window used by bring-up.
    let time_budget = wall_clock_timeout
        .unwrap_or(prompt_turn_timeout)
        .saturating_add(Duration::from_secs(30));
    let intent_id = format!(
        "headless-{}-{}-{}",
        std::process::id(),
        unix_time_ms(),
        RUN_AUTHORITY_SEQUENCE.fetch_add(1, Ordering::Relaxed)
    );
    let receipt_path = canonical_project_root
        .join(".burin")
        .join("run-authority")
        .join(format!("{intent_id}.ndjson"));
    let contract = prepared_headless_coding_run(HeadlessPreparedRunConfig {
        intent_id,
        project_root: &canonical_project_root,
        provider: runtime_config.provider,
        additional_providers: declared_model_call_providers(
            &runtime_config.pipeline_input_overlay,
            &canonical_project_root_text,
        )?,
        receipt_path: receipt_path.clone(),
        engine: &engine_config,
        time_budget,
        // The request comes from `engine_config.budget`, which includes this
        // process's overrides. The ceiling deliberately does not: a per-run
        // environment variable may ask to spend LESS than the machine allows and
        // may not raise the allowance (bc#8537).
        spend_ceiling: burin_tui_engine::BudgetConfig::persisted_ceiling(),
        time_ceiling: HOST_TIME_CEILING,
        provider_io,
        approval_available,
        cancellation: Some(signals.cancellation()),
        // Decoded by the module that owns those keys: one owner of the encoding.
        link_requirement: link_requirement_from_overlay(&runtime_config.pipeline_input_overlay),
    })?;
    let build_preflight = contract.build_preflight;
    let inputs = Arc::new(burin_tui_host::session_inputs::SessionInputManager::default());
    let launch = match runtime_config.session_inputs.as_deref() {
        Some(path) => runtime.block_on(contract.launch.with_session_inputs(
            &inputs,
            path,
            unix_time_ms(),
        ))?,
        None => contract.launch,
    };
    if let Some(terminal) = signals.preparation_stop() {
        return Ok(AgentTurn {
            incomplete_reason: Some(terminal.reason.clone()),
            terminal_outcome: Some(terminal.to_json()),
            build_preflight: Some(build_preflight),
            python_environment_startup,
            ..AgentTurn::default()
        });
    }
    let operations = PreparedOperations {
        filesystem_read: contract.filesystem_read,
        filesystem_write: contract.filesystem_write,
        process: contract.process,
        environment: contract.environment,
        admitted_environment: contract.intent.admitted_environment.clone(),
        in_process_environment: contract.in_process_environment,
        network: contract.network,
        secrets: contract.secrets,
    };
    let verifier_authority = Arc::new(Mutex::new(None));
    // Published by the turn once the session environment is resolved, so both
    // outcome branches below can put it on the envelope. The policy is built
    // inside the turn, after the state-dir and harness-identity setup a grant
    // resolves against, so it cannot simply be computed here.
    let environment_policy: Arc<Mutex<Option<Value>>> = Arc::new(Mutex::new(None));
    let sandbox_policy_source = engine_config.sandbox.clone();
    let spend_ceiling_source = engine_config.budget;
    let executor = AgentTurnExecutor {
        runtime: &runtime,
        signals: Mutex::new(Some(signals)),
        escaping_labels,
        project_root: canonical_project_root_text.clone(),
        task,
        prompt_turn_timeout,
        wall_clock_timeout,
        permission_policy,
        runtime_config,
        engine_config,
        launch,
        inputs,
        operations,
        verifier_authority: verifier_authority.clone(),
        environment_policy: environment_policy.clone(),
    };
    let sandbox_policy = sandbox_policy_report(&sandbox_policy_source);
    let spend_ceiling = burin_tui_engine::spend_ceiling_report(&spend_ceiling_source);
    let receipts = Arc::new(NdjsonAuthorityReceiptSink::new(&receipt_path));
    let prepared = PreparedRun::new(executor, receipts);
    let lease = ready_prepared_run(&prepared, contract.intent, contract.host_facts)?;
    {
        let mut binding = verifier_authority
            .lock()
            .map_err(|_| anyhow!("prepared verifier authority state is poisoned"))?;
        *binding = Some(PreparedVerifierAuthority {
            intent_id: lease.plan().intent_id.clone(),
            lease_fingerprint: lease.fingerprint().to_string(),
            plan_fingerprint: lease.plan_fingerprint().to_string(),
            workspace_root: canonical_project_root_text.clone(),
            sandbox_profile: sandbox_policy_source
                .profile
                .effective_profile_name()
                .to_string(),
        });
    }

    // `PreparedRunExecutor::execute` is async (harn declares the trait with
    // `#[async_trait]`). This driver is synchronous and the executor future
    // completes without yielding, so drive it to completion here rather than
    // colouring every caller.
    let outcome = futures::executor::block_on(prepared.execute(lease));
    // Read after execution, never before: the turn publishes it on the way
    // through. A run that failed before the session launched has none, and an
    // absent field says exactly that rather than claiming an empty scrub.
    let environment_policy = environment_policy
        .lock()
        .ok()
        .and_then(|published| published.clone());
    match outcome {
        ExecutionOutcome::Completed {
            mut output,
            receipt,
        } => {
            output.authority_receipt = Some(serde_json::to_value(receipt)?);
            output.authority_receipt_path = Some(receipt_path.to_string_lossy().into_owned());
            output.sandbox_policy = Some(sandbox_policy);
            output.build_preflight = Some(build_preflight);
            output.python_environment_startup = python_environment_startup;
            output.spend_ceiling = Some(spend_ceiling);
            output.environment_policy = environment_policy;
            Ok(output)
        }
        ExecutionOutcome::ExecutorFailed { error, receipt } => {
            match error.downcast::<PromptResponseError>() {
                Ok(mut prompt_error) => {
                    if let Some(turn) = prompt_error.partial_turn.as_deref_mut() {
                        turn.authority_receipt = serde_json::to_value(&receipt).ok();
                        turn.authority_receipt_path =
                            Some(receipt_path.to_string_lossy().into_owned());
                        turn.sandbox_policy = Some(sandbox_policy);
                        turn.build_preflight = Some(build_preflight);
                        turn.python_environment_startup = python_environment_startup;
                        turn.spend_ceiling = Some(spend_ceiling);
                        turn.environment_policy = environment_policy;
                    }
                    Err(anyhow::Error::new(prompt_error))
                }
                Err(error) => Err(error.context(format!(
                    "prepared executor failed; authority_receipt={}",
                    serde_json::to_string(&receipt)
                        .unwrap_or_else(|_| "<unavailable>".to_string())
                ))),
            }
        }
        ExecutionOutcome::AuthorityFailed { error, receipt } => Err(anyhow!(
                "prepared run authority failed before execution completed: {error}; authority_receipt={}",
                serde_json::to_string(&receipt).unwrap_or_else(|_| "<unavailable>".to_string())
            )),
    }
}

#[derive(Clone)]
struct PreparedOperations {
    filesystem_read: Vec<AuthorityRequirement>,
    filesystem_write: AuthorityRequirement,
    process: Vec<AuthorityRequirement>,
    environment: Vec<AuthorityRequirement>,
    /// The same names as `environment`, in the run intent's own shape. The
    /// authority requirements are what this turn asks permission for; this is
    /// what the session environment grants.
    admitted_environment: Vec<String>,
    /// The provider credentials among `admitted_environment`: granted to the
    /// run's own model calls and to no child process (bc#9611).
    in_process_environment: Vec<String>,
    network: Vec<AuthorityRequirement>,
    secrets: Vec<AuthorityRequirement>,
}

struct AgentTurnExecutor<'a> {
    inputs: Arc<burin_tui_host::session_inputs::SessionInputManager>,
    runtime: &'a tokio::runtime::Runtime,
    signals: Mutex<Option<OperatorSignals>>,
    project_root: String,
    task: &'a str,
    prompt_turn_timeout: Duration,
    wall_clock_timeout: Option<Duration>,
    permission_policy: PermissionPolicy,
    runtime_config: AgentTurnRuntime<'a>,
    engine_config: EngineConfig,
    launch: burin_tui_engine::PreparedEngineLaunch,
    operations: PreparedOperations,
    verifier_authority: Arc<Mutex<Option<PreparedVerifierAuthority>>>,
    /// Where the turn publishes its resolved environment decision, by name,
    /// for the envelope the caller builds after execution.
    environment_policy: Arc<Mutex<Option<Value>>>,
    /// Resolved once from `--command-policy`, so both Burin gates and the
    /// Harn-side steering list read the same choice.
    escaping_labels: EscapingLabelPolicy,
}

fn unix_time_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u128::from(u64::MAX)) as u64
}

#[async_trait::async_trait]
impl PreparedRunExecutor for AgentTurnExecutor<'_> {
    type Output = AgentTurn;
    type Error = anyhow::Error;

    async fn execute(&self, authority: &AuthorityUse) -> Result<AgentTurn> {
        let signals = self
            .signals
            .lock()
            .map_err(|_| anyhow!("operator signal state is poisoned"))?
            .take()
            .ok_or_else(|| anyhow!("operator signals already consumed"))?;
        execute_prepared_agent_turn(authority, signals, |signals| {
            run_agent_turn_under_authority(self, authority, signals)
        })
    }
}

fn run_agent_turn_under_authority(
    executor: &AgentTurnExecutor<'_>,
    authority: &AuthorityUse,
    signals: OperatorSignals,
) -> Result<AgentTurn> {
    let project_root = executor.project_root.as_str();
    let task = executor.task;
    let prompt_turn_timeout = executor.prompt_turn_timeout;
    let wall_clock_timeout = executor.wall_clock_timeout;
    let permission_policy = executor.permission_policy.clone();
    let mut engine_config = executor.engine_config.clone();
    let spend_cap_usd = engine_config.budget.max_cost_usd;
    let operations = &executor.operations;
    let escaping_labels = executor.escaping_labels;
    let verifier_authority = executor
        .verifier_authority
        .lock()
        .map_err(|_| anyhow!("prepared verifier authority state is poisoned"))?
        .clone();
    let AgentTurnRuntime {
        session_inputs: _,
        command_policy: _,
        budget: _,
        provider,
        model,
        tool_format,
        model_context_window,
        dry_run,
        llm_mock,
        workspace_mode,
        project_tools_enabled,
        pipeline_input_overlay,
        approval_mode,
        approval_resolver,
        explicit_workspace_trust,
        control_events,
        approval_available,
        control_socket,
        // Resolved earlier, where the engine config is built.
        sandbox_profile: _,
        read_roots,
        agent_mode: _,
    } = executor.runtime_config.clone();
    let mut control_events = control_events;
    // Only a control socket can reach a headless run once it starts, so an
    // assistant coordinator without one ends when it has nothing to wait for.
    let mut pipeline_input_overlay = pipeline_input_overlay;
    let attached = serde_json::Value::Bool(control_socket.is_some());
    pipeline_input_overlay.insert("controller_attached".to_string(), attached);
    for filesystem_read in &operations.filesystem_read {
        authority
            .authorize(filesystem_read)
            .map_err(anyhow::Error::msg)?;
    }
    for environment in &operations.environment {
        authority
            .authorize(environment)
            .map_err(anyhow::Error::msg)?;
    }
    // Normalize the bundled root before spawning either the in-process engine
    // or project-local MCP servers. Those children must inherit the same
    // resource tree selected for this turn (framework catalogs included).
    // Records the resolved root and the precedence step that supplied it, so
    // the envelope can REPORT which pipelines tree ran instead of leaving a
    // reader to re-derive the search from outside the process. bc#8736.
    // The SAME project root the pipeline selector is given below. Resolving
    // provenance without it searches a shorter precedence list, so the report
    // could name a tree the executed pipeline did not come from (bc#8736
    // review finding `cec762ff70bae670`).
    let pipeline_root = burin_tui_util::paths::ensure_burin_pipeline_dir_provenance(Some(
        std::path::Path::new(project_root),
    ));
    authority
        .authorize(&operations.filesystem_write)
        .map_err(anyhow::Error::msg)?;
    let roots = executor.launch.runtime_roots()?;
    let state_dir =
        burin_tui_util::paths::prepare_harn_state_dir_with_override(project_root, roots.state_dir);
    let run_dir = if pipeline_root.as_ref().is_some_and(|found| {
        burin_tui_util::runtime_package::RuntimePackage::is_package_root(&found.root)
    }) {
        Some(burin_tui_util::paths::harn_run_dir_with_override(
            &state_dir,
            roots.run_dir,
        ))
    } else {
        None
    };
    let launch = executor.launch.clone().with_runtime_projection(
        burin_tui_engine::EngineRuntimeProjection {
            state_dir,
            run_dir,
            harness: roots
                .harness
                .unwrap_or_else(|| "burin-headless".to_string()),
            command_steering_mode: escaping_labels.steering_mode().to_string(),
        },
    );
    let pipeline =
        burin_tui_util::paths::resolve_pipeline_for_workspace(project_root, workspace_mode);

    // Bundled pipelines may live outside the workspace; the engine registers
    // that read-only root once so headless and interactive share sandbox policy.
    // Multi-thread runtime hosts the frame loop; the engine uses its own
    // current-thread runtime inside `ChannelTransport::spawn`.
    let runtime = executor.runtime;

    engine_config.llm_mock = llm_mock;
    // Read BEFORE the config is moved into the transport. The approval policy
    // and the OS mechanism are two separate answers to the operator's one
    // choice, and only this profile can supply the first.
    let external_path_authority =
        burin_tui_engine::external_path_authority(engine_config.sandbox.profile);
    for process in &operations.process {
        authority.authorize(process).map_err(anyhow::Error::msg)?;
    }
    for secret in &operations.secrets {
        authority.authorize(secret).map_err(anyhow::Error::msg)?;
    }
    // bc#8690. Both halves are needed and they answer different questions.
    // The `session/new` policy below is what Harn records and reports for the
    // session; this is what the spawn seam actually reads, because Harn holds
    // the live policy in a thread-local and the VM runs on the engine thread.
    let mut transport = ChannelTransport::spawn_with_prepared_launch(
        Some(pipeline),
        engine_config,
        burin_tui_engine::SessionEnvironmentDeclaration::Granted {
            admitted: operations.admitted_environment.clone(),
            in_process: operations.in_process_environment.clone(),
        },
        launch.clone(),
    )?;
    let session_projection = transport
        .session_run_record_projection()
        .context("capture the engine session store")?;
    let mut frames = match transport.take_frames() {
        Some(frames) => frames,
        None => {
            let _ = transport.shutdown();
            return Err(anyhow!("frame receiver already taken"));
        }
    };

    // The thin host responder. The pipeline reads its task/project root via
    // `runtime.pipeline_input` carries the task text for the pipeline.
    let host_config = HostConfig {
        session_inputs: executor.inputs.clone(),
        permission_policy,
        // THE EVAL PERMISSION ENVELOPE. `approval_available` is the operator
        // saying yes to this run up front (`burin agent --approve auto`, which
        // is the eval lane's own argv). Harn's command policy routes risk-labelled
        // commands to consent, and answering those with the no-human permission
        // policy refused work the run was authorized to do -- which an eval then
        // scored as the model failing. The refusal for a label that DOES escape
        // the workspace is unchanged, and the run aborts on it.
        command_consent: command_consent_for(approval_available, escaping_labels),
        explicit_workspace_trust,
        external_path_authority,
        external_read_roots: read_roots,
        dry_run,
        // Headless is the eval lane. Its served prompt must be a function of the
        // checkout alone, or two machines running the same scenario at the same
        // revision produce different system prompts and every cross-machine eval
        // comparison silently measures the operator's own skill catalog.
        hermetic_context: true,
        pipeline_input_overlay: pipeline_input_overlay_for_runtime(
            pipeline_input_overlay,
            verifier_authority.as_ref(),
            escaping_labels,
        )?,
        // The run's own ceiling bounds every worker it starts, so the one
        // spend number the person set covers the whole pool.
        workers: burin_tui_host::WorkersConfig {
            pool_ceiling_usd: spend_cap_usd,
            ..Default::default()
        },
        // The assistant's project access is the folders the person consented
        // to, the same list the terminal app's first-run card writes.
        consented_folders: workspace_mode
            == burin_tui_util::workspace_mode::WorkspaceMode::Assistant,
        ..Default::default()
    }
    .with_local_external_actions()
    .with_connected_services(project_root);
    let responder = BurinHostResponder::with_config(project_root.to_string(), host_config);
    responder
        .session_controls()
        .set_project_skills_enabled(project_tools_enabled);
    responder
        .session_controls()
        .set_approval_mode(approval_mode);
    responder
        .session_controls()
        .set_approval_resolver(approval_resolver);
    responder
        .session_controls()
        .set_user_language(burin_tui_util::session_config::load().language());
    responder.set_task(task);
    // No project-config watcher (bc#5379): headless is single-run, so instruction files can't change mid-run and `project_config_seq` stays 0 (correct). See app/src/config_watch.rs.
    // Seed the provider/model the agent loop reads from
    // `runtime.pipeline_input`. Without these, the loop has no LLM target
    // and returns before making a model call. The context window drives
    // Harn's auto-compaction thresholds.
    responder.set_model(provider, model, model_context_window, tool_format);
    let control_endpoint = bind_control_endpoint(runtime, control_socket.as_ref())?;
    if let Some(spec) = control_socket.as_ref() {
        // A parked ask holds the drain that would react to the signal.
        spec.asks.observe_operator_stop(signals.cancellation());
    }

    let mut owned_session = None;
    let mut notifications = None;
    let mut owned_ceiling = None;
    let mut turn_result: Result<AgentTurn> = runtime.block_on(async {
        // 1) + 2) + set_mode/list — the shared bring-up choreography. Harn's
        // agent loop always needs internal session state; tool authority stays
        // in the typed host permission policy above.
        // Declare from exactly the inputs handed to the engine thread. Late
        // runtime roots and wrapper decisions were projected onto the same
        // captured launcher, so no ambient reread can change these grants.
        let brought = {
            let declared_environment = launch.declared_session_environment(
                &executor.operations.admitted_environment,
                &executor.operations.in_process_environment,
            )?;
            if let Ok(mut published) = executor.environment_policy.lock() {
                *published = Some(burin_tui_engine::environment_policy_report(
                    &declared_environment,
                ));
            }
            bring_up(
                &transport,
                &mut frames,
                &responder,
                project_root,
                headless_agent_bring_up_config(
                    declared_environment.policy,
                    responder
                        .session_controls()
                        .selected_model()
                        .harn_selector(),
                ),
            )
            .await?
        };
        let session_id = brought.session_id;
        owned_session = Some(session_id.clone());
        // The run now has its ONE stable identity. Publish it before the prompt so
        // every pipeline call site (start-gate claim, turn-boundary heartbeat,
        // peer mailbox) keys on the same value instead of deriving one per context.
        responder.set_agent_session_id(Some(session_id.clone()));
        let coordinating = workspace_mode == WorkspaceMode::Assistant && project_tools_enabled;
        let continuous =
            coordinator_wake::install(&responder, &transport, &session_id, coordinating);
        if continuous && !dry_run {
            notifications = Some(
                coordinator_notifications::CoordinatorNotifications::install(
                    &responder,
                    control_socket.as_ref(),
                    project_root,
                ),
            );
        }
        if let Some(endpoint) = control_endpoint.as_ref() {
            endpoint.publish_session(&session_id);
        }
        let session_mode_id = brought.session_mode_id;
        let mut control_requests = brought.control_requests;
        if executor.inputs.revision(unix_time_ms()) > 0 {
            for frame in executor
                .inputs
                .private_control_frames(&session_id, unix_time_ms())?
            {
                let frame = zeroize::Zeroizing::new(frame);
                let params = serde_json::from_str(&frame)
                    .map_err(|_| anyhow!("Could not prepare the private input transfer."))?;
                let id = transport.send_private_inputs(params)?;
                let response = burin_tui_engine::await_response(
                    &mut frames,
                    &transport,
                    &responder,
                    id,
                    Duration::from_secs(30),
                )
                .await?;
                anyhow::ensure!(
                    response.get("applied").and_then(Value::as_bool).is_some(),
                    "The harness did not acknowledge the input transfer."
                );
            }
            control_requests.push("session/inputs".into());
        }

        // 3) session/prompt — stream until a terminal response or inactivity.
        control_requests.push("session/prompt".to_string());
        for network in &operations.network {
            authority.authorize(network).map_err(anyhow::Error::msg)?;
        }
        let prompt_id =
            transport.request("session/prompt", session_prompt_params(&session_id, task))?;

        // Driver-measured wall clock for THIS run's prompt turn — independent of
        // the shared `.harn/events.sqlite`, so the rollup is clean per-run.
        let turn_start = tokio::time::Instant::now();
        let wall_clock_deadline = wall_clock_timeout.map(|duration| turn_start + duration);
        // Mid-run stop/steer, sent exactly as the TUI sends them.
        // `session/cancel` is a NOTIFICATION Harn inspects ahead of routing,
        // so it preempts the in-flight turn. A steer is a `session/prompt`
        // delivery REQUEST that stays open until Harn inserts the message;
        // the drain settles it through `deliveries`, which every sender
        // shares, and stays open while Harn still owes one an answer.
        let deliveries = SharedDeliveries::default();
        owned_ceiling = Some(CoordinatorCeiling::new(session_id.clone(), spend_cap_usd));
        let ceiling = owned_ceiling
            .as_ref()
            .expect("coordinator ceiling initialized");
        let mut control_plan = std::mem::take(&mut control_events);
        let control_session_id = session_id.clone();
        // Scoped so the dispatcher's borrow of `control_plan` ends before the
        // receipt is read below.
        // bc#7455. Operator signals are the other stop control on this surface,
        // orthogonal to the scripted plan above: SIGINT/SIGTERM answer with the
        // same `session/cancel` the TUI sends on Esc, raced at the
        // frame-receive point so the turn keeps the frames it already folded.
        let stop_session_id = session_id.clone();
        let steer_session_id = session_id.clone();
        let stop = StopWatch::from_signals(signals, || {
            stop_run(&deliveries, &transport, &stop_session_id, &responder)
        });
        // A control that arrived from another process joins the same race and
        // sends the same two frames. Only who asked for it differs.
        let mut stop = attach_remote_controls(
            stop,
            control_endpoint.as_ref(),
            &transport,
            &deliveries,
            steer_session_id,
            || coordinator_wake::on_message(continuous, &transport, &control_session_id),
        );
        let drain_result: Result<DrainedPromptTurn> = {
            let mut controls = ControlDispatch::new(&mut control_plan, &deliveries, |event| {
                match event.kind.delivery() {
                    None => stop_run(&deliveries, &transport, &control_session_id, &responder)
                        .map(|()| None),
                    Some(delivery) => {
                        coordinator_wake::on_message(continuous, &transport, &control_session_id);
                        send_delivery(
                            &deliveries,
                            &transport,
                            &control_session_id,
                            delivery,
                            ControlPlan::message_blocks(event),
                            None,
                            event.goal.as_ref().map(|goal| goal.objective.as_str()),
                        )
                        .map(|pending| Some(pending.message_id))
                    }
                }
            })
            .with_turn_task(responder.session_controls());
            async {
                let mut drained = drain_prompt_turn(
                    &mut frames,
                    prompt_id,
                    DrainWindow {
                        prompt_turn_timeout,
                        wall_clock_deadline,
                        turn_start: Some(turn_start),
                        spend_cap_usd,
                        continuous,
                    },
                    &mut controls,
                    &mut stop,
                    |id, method, params| {
                        ceiling.pump(&transport, &responder, id, method, params)?;
                        Ok(responder.peek_result())
                    },
                )
                .await?;
                // The inactivity timer can fire mid-LLM-call on slow-but-valid (or
                // budget-exhausted) turns that emit no intermediate frames. The engine
                // is in-process and `frames` is still live, so do a short bounded drain
                // to catch a terminal status the engine flushed right at the boundary
                // before tearing the engine down (#headless-timeout).
                if drained.incomplete_reason.as_deref() == Some("inactivity_timeout") {
                    drain_after_inactivity_timeout(
                        &mut frames,
                        prompt_id,
                        POST_TIMEOUT_DRAIN_GRACE,
                        Some(turn_start),
                        &mut drained,
                        &mut controls,
                        &mut stop,
                        |id, method, params| {
                            ceiling.pump(&transport, &responder, id, method, params)?;
                            Ok(responder.peek_result())
                        },
                    )
                    .await?;
                }
                Ok(drained)
            }
            .await
        };
        // Always attach the receipt when a plan was declared, on both the
        // success and the prompt-error path. A control test whose run errored
        // still has to show whether the stop was sent.
        // Fold in whatever a remote controller sent BEFORE reading the receipt:
        // a run that declared no plan but was stopped over the socket still has
        // to report the stop, or the control is invisible in the envelope and a
        // reader cannot tell it from a run nobody touched.
        control_plan.absorb_remote(stop.take_remote_receipts());
        control_plan.record_unanswered(
            deliveries
                .lock()
                .unwrap_or_else(|error| error.into_inner())
                .iter(),
        );
        let mut control_receipt = control_plan
            .has_any_receipt()
            .then(|| control_plan.into_receipt());
        let drained = match drain_result {
            Ok(drained) => drained,
            Err(error) => {
                return Err(match error.downcast::<PromptResponseError>() {
                    Ok(mut prompt_error) => {
                        let wall_clock_ms = tokio::time::Instant::now()
                            .saturating_duration_since(turn_start)
                            .as_millis() as u64;
                        if let Some(drained) = prompt_error.pending_drained.take() {
                            let mut partial_turn = finish_agent_turn(
                                *drained,
                                AgentTurnContext {
                                    local_preview: dry_run,
                                    runtime_result: responder.take_result(),
                                    resolved_flags: responder.resolved_flags(),
                                    feature_audit: responder.feature_audit(),
                                    peer_coordination: responder.peer_coordination(),
                                    abandonment: responder.session_controls().abandonment(),
                                    completion_receipt: responder
                                        .session_controls()
                                        .completion_receipt(),
                                    context_assembly: responder
                                        .session_controls()
                                        .context_assembly(),
                                    pipeline_root: pipeline_root.clone(),
                                    control_requests,
                                    control_events: control_receipt.clone(),
                                    permission_verdicts: responder.take_permission_verdicts(),
                                    session_id: session_id.clone(),
                                    session_projection: Some(session_projection.clone()),
                                    session_mode_id,
                                    wall_clock_ms,
                                    prompt_started_at: Some(turn_start.into_std()),
                                },
                            );
                            partial_turn.completed = false;
                            partial_turn.incomplete_reason = Some("prompt_error".to_string());
                            prompt_error.partial_turn = Some(Box::new(partial_turn));
                        }
                        prompt_error.session_id = Some(session_id);
                        prompt_error.into()
                    }
                    Err(error) => error,
                });
            }
        };
        // Name the operator stop in the run's own result (bc#7455).
        //
        // An accepted cancel IS answered - Harn replies to the prompt with
        // `stopReason: "cancelled"` - so the drain settles and the turn would
        // otherwise be reported as `completed: true` with a null terminal and
        // `outcome_kind: "no_response"`. A run somebody stopped would then be
        // indistinguishable from a turn that merely produced no reply, which is
        // the failure this control work exists to remove. A cancelled turn is
        // not a completed turn, so the signal is authoritative over the
        // settled/unsettled distinction rather than subordinate to it.
        //
        // Harn also supplies the typed cancellation terminal. These transport
        // controls retain their delivery receipt independently of that outcome.
        let mut drained = drained;
        if let Some(receipt) = control_receipt.as_mut() {
            crate::control_events::mark_accepted_stop(receipt, drained.stopped_turn_result());
        }
        if let Some(reason) = stop.incomplete_reason() {
            drained.completed = false;
            drained.incomplete_reason = Some(reason);
        }
        let wall_clock_ms = tokio::time::Instant::now()
            .saturating_duration_since(turn_start)
            .as_millis() as u64;
        Ok(finish_agent_turn(
            drained,
            AgentTurnContext {
                local_preview: dry_run,
                runtime_result: responder.take_result(),
                resolved_flags: responder.resolved_flags(),
                feature_audit: responder.feature_audit(),
                peer_coordination: responder.peer_coordination(),
                abandonment: responder.session_controls().abandonment(),
                completion_receipt: responder.session_controls().completion_receipt(),
                context_assembly: responder.session_controls().context_assembly(),
                pipeline_root: pipeline_root.clone(),
                control_requests,
                control_events: control_receipt,
                permission_verdicts: responder.take_permission_verdicts(),
                session_id,
                session_projection: Some(session_projection),
                session_mode_id,
                wall_clock_ms,
                prompt_started_at: Some(turn_start.into_std()),
            },
        ))
    });

    // Workers exit with this process, so a run that ends while they work (its
    // budget spent, its turn failed) stops them here and records each one as
    // stopped, rather than leaving workers with no result at all.
    responder.stop_workers();
    // A headless invocation owns the session, including commands that outlive
    // one tool dispatch. Close it on both successful and failed turns.
    let closed = runtime.block_on(session_close::close_owned_session(
        owned_session.as_deref(),
        &transport,
        &mut frames,
        &responder,
    ));
    session_close::record_close_outcome(&mut turn_result, closed);
    let index_observation = transport.startup_index_observation();
    match &mut turn_result {
        Ok(turn) => {
            turn.workspace_index_preparation = index_observation;
            if owned_session.is_some() {
                turn.control_requests.push("session/close".to_string());
            }
        }
        Err(error) => {
            if let Some(error) = error.downcast_mut::<PromptResponseError>() {
                if let Some(turn) = error.partial_turn.as_deref_mut() {
                    turn.workspace_index_preparation = index_observation;
                    if owned_session.is_some() {
                        turn.control_requests.push("session/close".to_string());
                    }
                }
            }
        }
    }
    if let Some(endpoint) = control_endpoint.as_ref() {
        endpoint.publish_finished();
    }
    let shutdown_result = transport
        .shutdown()
        .context("shutdown in-process ACP engine");
    let wrapper_applications = transport.compiler_wrapper_applications();
    match &mut turn_result {
        Ok(turn) => turn.compiler_wrapper_applications = wrapper_applications,
        Err(error) => {
            if let Some(error) = error.downcast_mut::<PromptResponseError>() {
                if let Some(turn) = error.partial_turn.as_deref_mut() {
                    turn.compiler_wrapper_applications = wrapper_applications;
                }
            }
        }
    }
    let result = runtime::combine_shutdown_result(turn_result, shutdown_result);
    if let Some(notifications) = notifications {
        notifications.finish(
            &responder,
            control_socket.as_ref(),
            &result,
            owned_ceiling
                .as_ref()
                .and_then(CoordinatorCeiling::armed_spend_ceiling_usd),
        );
    }
    result
}

/// Stream `session/update` frames for an in-flight `session/prompt` until the
/// terminal response/error lands or `prompt_turn_timeout` elapses **with no new
/// frame**.
///
/// This is the Rust surface's long-turn *liveness* check (burin#1287): the
/// timeout wraps a single `frames.recv()` and is re-armed on every iteration, so
/// any inbound frame — an `agent_message_chunk`, a `tool_call`, a
/// `call_progress` heartbeat, or even an unmodeled `session/update` — resets the
/// clock. With no `wall_clock_deadline`, a 30-minute turn that keeps emitting
/// progress events therefore never trips the timer; only a genuine *gap* with
/// no activity for the full window breaks the loop. The duration is an
/// inactivity bound, NOT a session-duration cap — Harn's
/// `AgentLoopBudget.wall_clock_ms` (harn#2471) owns the production upper bound
/// on the turn itself. Headless callers may also pass `wall_clock_deadline` when
/// they need a bounded CLI result even while activity keeps streaming.
///
/// `pump_host_request` answers the engine's server->client requests on the
/// request channel through the active ACP client transport. Tests inject a
/// no-op so the loop can be driven over virtual time with a synthetic frame
/// stream.
/// The longest the driver keeps reading `frames` after the inactivity timer
/// fires, hunting for a terminal status the engine emitted around the same time.
///
/// The eval runner wraps each headless invocation in a child-process timeout of
/// `agent_timeout + 5s` (`scripts/run-eval.harn`), so this grace window MUST
/// stay comfortably under that 5s margin or the child wrapper fires first and
/// re-classifies the run as a hard process timeout. A few seconds is enough to
/// catch a terminal `session/prompt` response or `budget_exhausted` event that
/// the engine flushed just as the timer expired, while a truly hung run still
/// terminates promptly.
const POST_TIMEOUT_DRAIN_GRACE: Duration = Duration::from_secs(3);

/// What one decoded frame means for the drain loop. Text/tool-lifecycle frames
/// are folded into [`DrainedPromptTurn`] in place and yield [`FrameStep::Continue`];
/// only terminal signals are surfaced to the caller, which decides how each maps
/// to an outcome.
enum FrameStep {
    /// A non-terminal frame; keep reading.
    Continue,
    /// The terminal `session/prompt` response for our `prompt_id` landed. The
    /// result has already been stored on the turn.
    Completed,
    /// A `budget_exhausted` agent event landed.
    BudgetExhausted(BudgetExhaustedStatus),
    /// A response to another request of ours, such as a delivery prompt.
    Response { id: Value, result: Value },
    /// An error response to another request of ours.
    ErrorResponse {
        id: Value,
        code: i64,
        message: String,
        data: Option<Value>,
    },
    /// A turn no request of ours spans started or ended.
    TurnState(burin_tui_protocol::HarnTurnState),
}

impl DrainedPromptTurn {
    /// Fold one decoded frame. The terminal/host-routing frames — the prompt
    /// response, an error for our id, engine exit, and host requests — need the
    /// prompt id / host pump, so they are matched here; every other decoded
    /// event is delegated to the shared [`TurnAccumulator`], whose sole
    /// caller-facing signal is a top-level `budget_exhausted` (surfaced as
    /// [`FrameStep::BudgetExhausted`] for the two-phase drain to classify).
    ///
    /// `pump_host_request` answers server->client requests; `turn_start`, when
    /// present, supplies the driver-measured elapsed the accumulator records as
    /// the one-shot time-to-first-token.
    fn handle_frame(
        &mut self,
        raw: &str,
        prompt_id: u64,
        turn_start: Option<tokio::time::Instant>,
        pump_host_request: &mut impl FnMut(Value, &str, &Value) -> Result<Option<Value>>,
    ) -> Result<FrameStep> {
        match decode_frame(raw) {
            RenderEvent::HostRequest { id, method, params } => {
                self.host_requests
                    .push(HostRequestRecord::from_frame(&method, &params)?);
                let reply = pump_host_request(id, &method, &params)?;
                self.acc.observe_runtime_reply(reply.as_ref());
            }
            RenderEvent::Response { id, result } if id.as_u64() == Some(prompt_id) => {
                self.adopt_turn_result(result);
                return Ok(FrameStep::Completed);
            }
            RenderEvent::Response { id, result } => {
                return Ok(FrameStep::Response { id, result });
            }
            RenderEvent::Error {
                id,
                code,
                message,
                data,
            } if id.as_u64() == Some(prompt_id) => {
                return Err(self.prompt_error(code, message, data));
            }
            RenderEvent::Error {
                id,
                code,
                message,
                data,
            } => {
                return Ok(FrameStep::ErrorResponse {
                    id,
                    code,
                    message,
                    data,
                });
            }
            RenderEvent::TurnState { state, .. } => return Ok(FrameStep::TurnState(state)),
            RenderEvent::EngineExited { reason } => {
                return Err(anyhow!(
                    "engine exited: {}",
                    reason.unwrap_or_else(|| "clean stop".to_string())
                ));
            }
            event => {
                // The `now()` read happens at frame-handling time exactly as the
                // old in-place `record_ttft` did — deterministic under paused
                // virtual time, with no await between decode and fold — so the
                // accumulator's one-shot TTFT is byte-identical to before.
                let elapsed_ms = turn_start.map(|start| {
                    tokio::time::Instant::now()
                        .saturating_duration_since(start)
                        .as_millis() as u64
                });
                match self.acc.apply(event, elapsed_ms) {
                    Reduction::BudgetExhausted(status) => {
                        return Ok(FrameStep::BudgetExhausted(*status));
                    }
                    Reduction::ToolPermissionActivity { activity } => {
                        burin_tui_external_actions::Ledger::open_default()
                            .and_then(|ledger| ledger.record_permission(&activity))
                            .map_err(|error| anyhow!("activity persistence failed: {error}"))?;
                    }
                    Reduction::Absorbed => {}
                }
            }
        }
        Ok(FrameStep::Continue)
    }

    /// The run's turn failed: our prompt's error, or the failure of a turn
    /// Harn opened, which carries the same error object.
    fn prompt_error(&mut self, code: i64, message: String, data: Option<Value>) -> anyhow::Error {
        anyhow!(PromptResponseError::from_drain(
            code,
            message,
            data,
            std::mem::take(self),
        ))
    }

    /// Settle the run's turn from its result: our prompt's response, or the
    /// idle `state_update` of the last turn Harn opened, which has the same
    /// shape. The last turn's result is the run's.
    fn adopt_turn_result(&mut self, result: Value) {
        self.acc.adopt_prompt_result(&result);
        if self.cancelled_result.is_none()
            && result.get("stopReason").and_then(Value::as_str) == Some("cancelled")
        {
            self.cancelled_result = Some(result.clone());
        }
        self.prompt_result = Some(result);
        // An incidental fault sealed after the agent already delivered
        // its final response annotates the turn rather than deciding
        // it. A terminal the completion policy chose decides whenever
        // it was sealed. See `terminal_outcome` for why order, and not
        // the ACP stop reason, is the discriminator for the first.
        let terminal = self.acc.terminal_outcome.as_ref();
        let sealed_after_response = self.acc.terminal_sealed_after_response;
        let has_final_response = self.acc.has_final_response();
        // The terminal's kind and its ordering decide, for a budget
        // stop as for any other: a policy terminal ends the turn
        // whenever it was sealed, and a provider or runtime fault
        // observed after a real final response only annotates it.
        self.incomplete_reason =
            turn_incomplete_reason(terminal, sealed_after_response, has_final_response);
        self.late_terminal =
            late_terminal_annotation(terminal, sealed_after_response, has_final_response);
        if self.incomplete_reason.is_none()
            && self.budget_exhausted.is_some()
            && !has_final_response
        {
            // A budget event that arrived with no terminal to name it
            // and no final response still ends the turn at a ceiling.
            self.seal_budget_without_response();
        } else {
            self.completed = self.incomplete_reason.is_none();
        }
    }
}

#[cfg(test)]
#[path = "engine_driver_terminal_test.rs"]
mod terminal_test;

#[cfg(test)]
#[path = "engine_driver_captured_reply_tests.rs"]
mod captured_reply_tests;

fn headless_agent_bring_up_config(
    environment_policy: burin_tui_engine::AcpSessionEnvironmentConfig,
    new_session_model: Option<String>,
) -> BringUpConfig {
    BringUpConfig {
        workspace_checkpoint: false,
        request: StartupSessionRequest::New,
        new_session_model,
        set_mode: Some("code".to_string()),
        environment_policy: Some(environment_policy),
    }
}

// Tests live beside the driver rather than inside it: shared frame builders,
// the behavior suite, and the byte-identical goldens.
#[cfg(test)]
#[path = "engine_driver_budget_tests.rs"]
mod budget_tests;
#[cfg(test)]
#[path = "engine_driver_context_assembly_tests.rs"]
mod context_assembly_tests;
#[cfg(test)]
#[path = "engine_driver_control_tests.rs"]
mod control_tests;
#[cfg(test)]
#[path = "engine_driver_golden_tests.rs"]
mod golden_tests;
#[cfg(test)]
#[path = "engine_driver_prepared_stop_tests.rs"]
mod prepared_stop_tests;
#[cfg(test)]
#[path = "engine_driver_test_frames.rs"]
mod test_frames;
#[cfg(test)]
#[path = "engine_driver_tests.rs"]
mod tests;
