//! Generic in-process Harn program runner.
//!
//! The TUI's default agent loop is pinned to one pipeline (`mode/auto.harn`)
//! chosen at process start. This module is the host capability that lets the
//! TUI run an *arbitrary chosen* `.harn` entrypoint — a skill, a persona, a
//! release program, anything — to completion **in the existing in-process
//! engine**, streaming its tool calls through the same approval seam the
//! interactive modal already uses.
//!
//! It reuses the engine's existing `pipeline: Option<String>` parameterization
//! ([`ChannelTransport::spawn_with_config`]) rather than spawning a blocking `harn run`
//! subprocess (the `/persona` / `/eval` path), so the program's
//! `session/request_permission` requests reach an approval handler instead of
//! being silently auto-answered out of band.
//!
//! Deliberately generic: [`run_program`] takes an entrypoint path and a prompt.
//! It has no knowledge of where the entrypoint came from (SKILL.md, persona
//! manifest, release flow) and no per-format branches. Skill/persona discovery
//! and normalization stay Harn-side; this is purely "run a chosen entrypoint
//! and surface its approvals".

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{anyhow, Result};
use burin_tui_engine::{
    bring_up_with_timeout, decode_frame, session_prompt_params, AcpClientTransport, BringUpConfig,
    BudgetConfig, ChannelTransport, EngineConfig, HostResponder, HostResponse, RenderEvent,
    StartupSessionRequest, Transport,
};
use burin_tui_host::BurinHostResponder;
use burin_tui_render::ApprovalRequest;
use serde_json::Value;
use tokio::sync::mpsc::UnboundedReceiver;
use tokio::time::{timeout_at, Instant};

use crate::core::approval_request_from_params;

/// How a program-runner approval request is resolved.
///
/// The interactive TUI plugs the real approval modal in here; tests and
/// non-interactive callers plug in a deterministic policy.
pub trait ApprovalHandler {
    /// Decide one `session/request_permission`, preserving the exact offered
    /// option selected by the user. The handler may block while a UI modal is
    /// active.
    fn decide(&mut self, request: &ApprovalRequest) -> ProgramApprovalDecision;
}

impl<F> ApprovalHandler for F
where
    F: FnMut(&ApprovalRequest) -> ProgramApprovalDecision,
{
    fn decide(&mut self, request: &ApprovalRequest) -> ProgramApprovalDecision {
        self(request)
    }
}

/// Exact decision returned by a `/run` approval handler.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ProgramApprovalDecision {
    Selected(String),
    Cancelled,
}

/// The result of running a chosen Harn program to completion.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RunProgramOutcome {
    /// The ACP session id the program ran under.
    pub session_id: String,
    /// The agent's terminal `stopReason` (e.g. `"end_turn"`, `"cancelled"`).
    pub stop_reason: Option<String>,
    /// Number of `session/request_permission` requests surfaced to the handler.
    pub approvals_requested: usize,
    /// Number of those approvals the handler granted.
    pub approvals_granted: usize,
}

/// Per-phase timeout for the in-process engine handshake. The prompt turn
/// itself is bounded by [`RunProgramConfig::turn_timeout`].
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(30);

/// Tuning knobs for [`run_program`]. Defaults suit the interactive surface; the
/// test path shortens the turn timeout.
#[derive(Clone, Debug)]
pub struct RunProgramConfig {
    /// Overall wall-clock budget for the program's `session/prompt` turn.
    pub turn_timeout: Duration,
}

impl Default for RunProgramConfig {
    fn default() -> Self {
        Self {
            turn_timeout: Duration::from_secs(600),
        }
    }
}

/// The spend ceiling a chosen `.harn` entrypoint runs under.
///
/// Budget resolution alone, with no engine and no sandbox: which ceiling this
/// path arms is a question a test can ask on any host, and building a whole
/// engine configuration to read one number made the answer depend on whether the
/// runner could install a confinement.
///
/// It MUST be [`BudgetConfig::resolve`]. This path handed the engine a bare
/// `BudgetConfig::default()`, which arms nothing, so a skill, persona, or
/// release program ran uncapped no matter what the user had configured.
fn program_budget() -> Result<BudgetConfig> {
    BudgetConfig::resolve()
}

/// The engine configuration a chosen `.harn` entrypoint runs under.
fn program_engine_config(project_root: &str) -> Result<EngineConfig> {
    EngineConfig::from_process_with_budget(project_root, program_budget()?)
}

/// Run the `.harn` program at `entry` to completion in a fresh in-process
/// engine, routing every `session/request_permission` through `approval` and
/// answering all other host requests via `responder`.
///
/// `prompt` is handed to the program as its `session/prompt` text (the program
/// reads it as the `prompt` global). Pass an empty string for entrypoints that
/// ignore it.
///
/// This owns its own [`ChannelTransport`] (and therefore its own engine thread):
/// the chosen entrypoint becomes that engine's pipeline, leaving the TUI's main
/// `mode/auto.harn` engine untouched. Requires a current-thread (or
/// multi-thread) tokio runtime; callers on a worker thread should build one.
pub async fn run_program(
    entry: &Path,
    prompt: &str,
    project_root: &str,
    responder: &BurinHostResponder,
    approval: &mut dyn ApprovalHandler,
    on_github_login_used: &dyn Fn(),
    config: &RunProgramConfig,
) -> Result<RunProgramOutcome> {
    let entry = resolve_entry(entry, project_root)?;
    let engine_config = program_engine_config(project_root).map_err(|error| {
        anyhow!(
            "failed to load in-process engine config for {}: {error}",
            entry.display()
        )
    })?;
    let mut transport = ChannelTransport::spawn_with_config(
        Some(entry.to_string_lossy().into_owned()),
        engine_config,
    )
    .map_err(|error| {
        anyhow!(
            "failed to start in-process engine for {}: {error}",
            entry.display()
        )
    })?;
    let mut frames = transport
        .take_frames()
        .ok_or_else(|| anyhow!("engine frame receiver already taken"))?;

    // Default ACP `ask` clamps the effect ceiling to read_only, which rejects
    // `harness.runtime.with_approval_policy` (`state.mutate@const=runtime-policy`).
    // Switch to `code` so the entrypoint can install a scoped require_approval
    // policy; the policy itself still surfaces `session/request_permission`.
    let brought = bring_up_with_timeout(
        &transport,
        &mut frames,
        responder,
        project_root,
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::New,
            new_session_model: responder
                .session_controls()
                .selected_model()
                .harn_selector(),
            set_mode: Some("code".to_string()),
            environment_policy: Some(transport.session_environment_policy()),
        },
        HANDSHAKE_TIMEOUT,
    )
    .await?;
    let session_id = brought.session_id;
    responder.set_agent_session_id(Some(session_id.clone()));

    // session/prompt — drive to the terminal turn response, surfacing approvals.
    let prompt_id =
        transport.request("session/prompt", session_prompt_params(&session_id, prompt))?;
    drive_turn(
        &mut frames,
        &transport,
        responder,
        approval,
        on_github_login_used,
        prompt_id,
        session_id,
        config.turn_timeout,
    )
    .await
}

/// Resolve the entrypoint to an absolute, existing `.harn` path. Relative paths
/// are joined against `project_root` so `/run hello.harn` works from the repo.
fn resolve_entry(entry: &Path, project_root: &str) -> Result<PathBuf> {
    let candidate = if entry.is_absolute() {
        entry.to_path_buf()
    } else {
        Path::new(project_root).join(entry)
    };
    if !candidate.is_file() {
        return Err(anyhow!("entrypoint not found: {}", candidate.display()));
    }
    Ok(candidate)
}

/// Drive the `session/prompt` turn to its terminal response, routing
/// `session/request_permission` to `approval` and all other host requests to
/// `responder`.
#[allow(clippy::too_many_arguments)]
async fn drive_turn(
    frames: &mut UnboundedReceiver<String>,
    transport: &dyn AcpClientTransport,
    responder: &dyn HostResponder,
    approval: &mut dyn ApprovalHandler,
    on_github_login_used: &dyn Fn(),
    want_id: u64,
    session_id: String,
    turn_timeout: Duration,
) -> Result<RunProgramOutcome> {
    let expires_at = Instant::now() + turn_timeout;
    let mut outcome = RunProgramOutcome {
        session_id,
        ..RunProgramOutcome::default()
    };
    loop {
        let raw = recv_frame(frames, expires_at, want_id).await?;
        match decode_frame(&raw) {
            RenderEvent::Response { id, result } if id.as_u64() == Some(want_id) => {
                outcome.stop_reason = result
                    .get("stopReason")
                    .and_then(Value::as_str)
                    .map(str::to_string);
                return Ok(outcome);
            }
            RenderEvent::Error {
                id, code, message, ..
            } if id.as_u64() == Some(want_id) => {
                return Err(anyhow!("JSON-RPC error id={want_id}: [{code}] {message}"));
            }
            RenderEvent::HostRequest { id, method, params } => {
                if method == burin_tui_protocol::method::SESSION_REQUEST_PERMISSION {
                    outcome.approvals_requested += 1;
                    let request = match approval_request_from_params(&params) {
                        Ok(request) => request,
                        Err(_) => {
                            transport.respond_to_host(
                                id,
                                HostResponse::Ok(
                                    burin_tui_protocol::permission_cancelled_outcome(),
                                ),
                            )?;
                            continue;
                        }
                    };
                    let reply = match approval.decide(&request) {
                        ProgramApprovalDecision::Selected(option_id) => {
                            let selected =
                                request.options.iter().find(|option| option.id == option_id);
                            if selected.map(|option| option.grants).unwrap_or(false) {
                                outcome.approvals_granted += 1;
                            }
                            burin_tui_render::permission_response(&request, &option_id)
                                .unwrap_or_else(burin_tui_protocol::permission_cancelled_outcome)
                        }
                        ProgramApprovalDecision::Cancelled => {
                            burin_tui_protocol::permission_cancelled_outcome()
                        }
                    };
                    transport.respond_to_host(id, HostResponse::Ok(reply))?;
                } else {
                    transport.pump_host_request(responder, id, &method, &params)?;
                }
            }
            RenderEvent::Notification { method, .. }
                if method == burin_tui_protocol::method::GITHUB_LOGIN_USED =>
            {
                on_github_login_used();
            }
            RenderEvent::EngineExited { reason } => {
                return Err(anyhow!(
                    "engine exited before turn completed: {}",
                    reason.unwrap_or_else(|| "clean stop".to_string())
                ));
            }
            _ => {}
        }
    }
}

/// Receive one frame, mapping a closed channel or deadline into an error.
async fn recv_frame(
    frames: &mut UnboundedReceiver<String>,
    expires_at: Instant,
    want_id: u64,
) -> Result<String> {
    match timeout_at(expires_at, frames.recv()).await {
        Ok(Some(raw)) => Ok(raw),
        Ok(None) => Err(anyhow!(
            "engine frame stream closed before response id={want_id}"
        )),
        Err(_) => Err(anyhow!("timed out waiting for response id={want_id}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_host::BurinHostResponder;

    /// bc#8376 falsifier for the run-program surface.
    ///
    /// A user's persisted ceiling must reach the engine this path starts. Revert
    /// [`program_budget`] to the `BudgetConfig::default()` this path used to hand
    /// the engine and this goes red, because that default arms nothing.
    ///
    /// It asks the budget seam directly rather than building an engine
    /// configuration. The wider construction runs a sandbox preflight, so a
    /// runner that cannot install a confinement failed this before it reached the
    /// assertion, on a question that has nothing to do with spend.
    #[test]
    fn a_chosen_program_runs_under_the_users_resolved_ceiling() {
        let guard = crate::core::tests::EnvGuard::new(&[
            "BURIN_HOME",
            "BURIN_SPEND_LIMIT_USD",
            "BURIN_SPEND_LIMIT_TOKENS",
        ]);
        let home = tempfile::TempDir::new().expect("temp burin home");
        std::fs::write(
            home.path().join("config.json"),
            r#"{"agent":{"spendingLimits":{"maxCostUsd":3.25}}}"#,
        )
        .expect("write config");
        guard.set("BURIN_HOME", home.path());

        assert_eq!(
            program_budget().expect("resolve budget").max_cost_usd,
            Some(3.25),
            "the run-program path must arm the resolved ceiling, not an empty budget"
        );
    }

    /// The program adapter must decode the real tool name and return the
    /// selected refusal before entering an executor.
    #[tokio::test(flavor = "multi_thread")]
    async fn run_program_surfaces_the_real_tool_approval_and_refusal() {
        // Serialize process-global env mutation against the rest of the crate's
        // tests via the shared ENV_LOCK-backed guard; restores prior values on
        // drop so a parallel test never observes this test's HARN_* overrides.
        let env = crate::core::tests::EnvGuard::new(&[
            "HARN_PROJECT_ROOT",
            "HARN_STATE_DIR",
            "BURIN_SKIP_KEYCHAIN",
            "BURIN_HOME",
            "HARN_LLM_PROVIDER",
            "HARN_LLM_MODEL",
            "BURIN_EVAL_ENV_FILE",
        ]);
        let project = tempfile::TempDir::new().expect("temp project");
        let project_root = project.path().to_string_lossy().into_owned();
        env.set("HARN_PROJECT_ROOT", &project_root);
        env.set("HARN_STATE_DIR", format!("{project_root}/.harn"));
        env.set("BURIN_SKIP_KEYCHAIN", "1");
        env.set("HARN_LLM_PROVIDER", "local");
        env.set("HARN_LLM_MODEL", "hello-without-inference");
        let empty_env = project.path().join("empty.env");
        std::fs::write(&empty_env, "").expect("empty provider environment");
        env.set("BURIN_EVAL_ENV_FILE", empty_env);
        // This test builds a real engine, so it inherits the product's
        // confinement decision. `BURIN_HOME` joins the guard so the runner's own
        // `~/.burin` cannot decide it, and the engine is asked whether this host
        // can confine at all: on one that cannot, the documented opt-in is
        // written here rather than letting the run refuse for a reason this test
        // is not about.
        env.set("BURIN_HOME", project.path());
        burin_tui_engine::declare_sandbox_profile_for_host(project.path());

        let canonical_entry =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../harn/personas/hello.harn");
        let responder = BurinHostResponder::new(project_root.clone());
        let mut surfaced: Vec<ApprovalRequest> = Vec::new();
        let mut approver = |request: &ApprovalRequest| {
            surfaced.push(request.clone());
            ProgramApprovalDecision::Selected(
                burin_tui_render::permission_reject_option_id(request)
                    .expect("offered one-shot refusal")
                    .into(),
            )
        };
        let outcome = run_program(
            &canonical_entry,
            "run the hello program",
            &project_root,
            &responder,
            &mut approver,
            &|| {},
            &RunProgramConfig {
                turn_timeout: Duration::from_secs(60),
            },
        )
        .await
        .unwrap_or_else(|error| {
            panic!(
                "the actual hello entry failed after {} surfaced approvals: {error:#}",
                surfaced.len()
            )
        });
        assert_eq!(outcome.approvals_requested, 1);
        assert_eq!(outcome.approvals_granted, 0);
        assert_eq!(surfaced.len(), 1);
        assert_eq!(surfaced[0].tool_name, "run");
        assert!(!outcome.session_id.is_empty());
        let receipt = responder
            .take_result()
            .expect("hello published its actual result");
        let receipt: Value = serde_json::from_str(receipt.as_str().expect("result text")).unwrap();
        assert_eq!(receipt["ok"], false, "{receipt}");
        assert_eq!(receipt["denial"]["gate"], "host_rejected", "{receipt}");
        assert!(receipt["executor"].is_null(), "{receipt}");
        assert!(receipt["data"].is_null(), "{receipt}");
    }

    #[tokio::test(flavor = "multi_thread")]
    async fn run_program_rejects_missing_entrypoint() {
        let project = tempfile::TempDir::new().expect("temp project");
        let project_root = project.path().to_string_lossy().into_owned();
        let responder = BurinHostResponder::new(project_root.clone());
        let mut approver = |_: &ApprovalRequest| ProgramApprovalDecision::Cancelled;
        let error = run_program(
            Path::new("does-not-exist.harn"),
            "",
            &project_root,
            &responder,
            &mut approver,
            &|| {},
            &RunProgramConfig::default(),
        )
        .await
        .expect_err("missing entrypoint is an error");
        assert!(
            error.to_string().contains("entrypoint not found"),
            "error should name the missing entrypoint; got {error}"
        );
    }
}
