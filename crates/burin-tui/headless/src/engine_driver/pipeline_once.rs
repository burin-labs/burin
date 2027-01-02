//! The delegated-pipeline runner: one non-agent Harn pipeline, in process.
//!
//! Moved out of `engine_driver.rs` verbatim to keep that file under the Rust
//! file-length cap. It is the driver's second entry point beside
//! [`super::run_agent_turn`]: same engine, host bridge, and prompt drain, but no
//! agent loop, so no operator controls and no prepared-run authority.

use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use burin_tui_engine::{
    bring_up, session_prompt_params, AcpClientTransport, BringUpConfig, BudgetConfig,
    ChannelTransport, EngineConfig, StartupSessionRequest, Transport,
};
use burin_tui_host::{BurinHostResponder, HostConfig, PermissionPolicy};
use burin_tui_util::paths::ensure_harn_state_dir;
use serde_json::Value;

use crate::control_events::ControlPlan;
use crate::interrupt::StopWatch;

use super::host_request::host_request_labels;
use super::pipeline_input_overlay::EnvVarGuard;
use super::prompt_drain::{drain_after_inactivity_timeout, drain_prompt_turn, DrainWindow};
use super::{ControlDispatch, PIPELINE_INPUT_ENV_LOCK, POST_TIMEOUT_DRAIN_GRACE};

/// The spend ceiling the delegated-pipeline runner starts under.
///
/// Budget resolution alone, with no engine and no sandbox: which ceiling this
/// path arms is a question a test can ask on any host, and building a whole
/// engine configuration to read one number made the answer depend on whether the
/// runner could install a confinement.
///
/// It MUST be [`BudgetConfig::resolve`]. This path previously read the process
/// environment alone, so a user who capped spend in `~/.burin/config.json` ran
/// the delegated pipelines (the pr-monitor among them) with no ceiling at all.
pub(super) fn pipeline_budget() -> Result<BudgetConfig> {
    BudgetConfig::resolve()
}

/// The engine configuration the delegated-pipeline runner starts under.
fn pipeline_engine_config(project_root: &str) -> Result<EngineConfig> {
    Ok(EngineConfig::from_process_with_budget(project_root, pipeline_budget()?)?.non_interactive())
}

pub(super) fn non_agent_pipeline_drain_window(
    prompt_turn_timeout: Duration,
    wall_clock_timeout: Duration,
    turn_start: tokio::time::Instant,
) -> DrainWindow {
    DrainWindow {
        prompt_turn_timeout,
        wall_clock_deadline: Some(turn_start + wall_clock_timeout),
        turn_start: Some(turn_start),
        spend_cap_usd: None,
        continuous: false,
    }
}

/// Run a non-agent Harn pipeline through the same in-process ACP host bridge.
///
/// Delegated headless commands historically used `harn run <pipeline>` and set
/// `BURIN_PIPELINE_INPUT_JSON`. That path has no Burin host responder, so
/// pipeline `host_call(...)` operations cannot reach Rust host capabilities.
/// This runner keeps the same `pipeline_input()` envelope while routing host
/// requests through [`BurinHostResponder`].
///
/// The engine this path starts is built by [`pipeline_engine_config`], so the
/// delegated-pipeline surface (the pr-monitor path among them) arms the same
/// resolved ceiling every other surface arms.
///
/// `prompt_turn_timeout` bounds a quiet stretch; `wall_clock_timeout` is the
/// mandatory total backstop that lets an outstanding host call spend the quiet
/// window without letting a wedged call hold this synchronous API forever.
///
/// `session_mode` is the Harn session mode. Without one the pipeline runs in
/// Harn's default mode, which may not save anything.
pub fn run_pipeline_once(
    project_root: &str,
    pipeline: String,
    task: &str,
    pipeline_input: Value,
    session_mode: Option<&str>,
    prompt_turn_timeout: Duration,
    wall_clock_timeout: Duration,
) -> Result<Value> {
    let pipeline_input_overlay = pipeline_input
        .as_object()
        .cloned()
        .ok_or_else(|| anyhow!("pipeline input must be a JSON object"))?;
    ensure_harn_state_dir(project_root);

    let _env_lock = PIPELINE_INPUT_ENV_LOCK
        .lock()
        .expect("pipeline input env mutex poisoned");
    let _pipeline_input_env =
        EnvVarGuard::set("BURIN_PIPELINE_INPUT_JSON", pipeline_input.to_string());

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .context("build driver runtime")?;

    let engine_config = pipeline_engine_config(project_root)?;
    let mut transport = ChannelTransport::spawn_with_config(Some(pipeline), engine_config)?;
    let mut frames = match transport.take_frames() {
        Some(frames) => frames,
        None => {
            let _ = transport.shutdown();
            return Err(anyhow!("frame receiver already taken"));
        }
    };

    let host_config = HostConfig {
        permission_policy: PermissionPolicy::AutoApprove,
        // Same reproducibility contract as the agent-turn driver above.
        hermetic_context: true,
        pipeline_input_overlay,
        ..Default::default()
    }
    .with_local_external_actions()
    .with_connected_services(project_root);
    let responder = BurinHostResponder::with_config(project_root.to_string(), host_config);
    responder.set_task(task);

    let turn_result: Result<Value> = runtime.block_on(async {
        let brought = bring_up(
            &transport,
            &mut frames,
            &responder,
            project_root,
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: None,
                set_mode: session_mode.map(str::to_string),
                // The delegated-pipeline runner executes a named Harn
                // pipeline, not a model's tool calls, and declares no
                // prepared-run environment to grant from. It inherits until
                // it has a declaration of its own, and states that rather
                // than leaving the block off.
                environment_policy: Some(burin_tui_engine::inherited_session_environment()),
            },
        )
        .await?;
        let session_id = brought.session_id;
        responder.set_agent_session_id(Some(session_id.clone()));

        let prompt_id =
            transport.request("session/prompt", session_prompt_params(&session_id, task))?;
        let turn_start = tokio::time::Instant::now();
        // Non-agent pipeline runs take no operator control events: there is no
        // agent loop to stop or steer, so the dispatcher is permanently empty
        // and every `poll` is a no-op.
        let mut empty_controls = ControlPlan::default();
        let no_deliveries = super::SharedDeliveries::default();
        let mut controls = ControlDispatch::new(&mut empty_controls, &no_deliveries, |_| {
            unreachable!("an empty control plan never yields a due event")
        });
        let mut drained = drain_prompt_turn(
            &mut frames,
            prompt_id,
            non_agent_pipeline_drain_window(prompt_turn_timeout, wall_clock_timeout, turn_start),
            &mut controls,
            &mut StopWatch::disabled(),
            |id, method, params| {
                transport.pump_host_request(&responder, id, method, params)?;
                Ok(responder.peek_result())
            },
        )
        .await?;
        if drained.incomplete_reason.as_deref() == Some("inactivity_timeout") {
            drain_after_inactivity_timeout(
                &mut frames,
                prompt_id,
                POST_TIMEOUT_DRAIN_GRACE,
                Some(turn_start),
                &mut drained,
                &mut controls,
                &mut StopWatch::disabled(),
                |id, method, params| {
                    transport.pump_host_request(&responder, id, method, params)?;
                    Ok(responder.peek_result())
                },
            )
            .await?;
        }
        if !drained.completed {
            return Err(anyhow!(
                "pipeline turn did not complete (reason: {}). host-request trace: {}",
                drained
                    .incomplete_reason
                    .unwrap_or_else(|| "unknown".to_string()),
                host_request_labels(&drained.host_requests)
            ));
        }

        let runtime_result = responder.take_result().ok_or_else(|| {
            anyhow!(
                "pipeline did not set runtime result. host-request trace: {}",
                host_request_labels(&drained.host_requests)
            )
        })?;
        pipeline_result_value(runtime_result)
    });

    let shutdown_result = transport
        .shutdown()
        .context("shutdown in-process ACP engine");
    match (turn_result, shutdown_result) {
        (Ok(value), Ok(())) => Ok(value),
        (Ok(_), Err(error)) => Err(error),
        (Err(error), Ok(())) => Err(error),
        (Err(error), Err(shutdown_error)) => Err(error.context(format!(
            "also failed to shutdown in-process ACP engine: {shutdown_error}"
        ))),
    }
}

fn pipeline_result_value(value: Value) -> Result<Value> {
    match value {
        Value::String(text) => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                Ok(Value::String(text))
            } else {
                match serde_json::from_str::<Value>(trimmed) {
                    Ok(value) => Ok(value),
                    Err(_) => Ok(Value::String(text)),
                }
            }
        }
        other => Ok(other),
    }
}
