use std::time::Duration;

use burin_tui_engine::{
    await_response, decode_frame, inherited_session_environment, initialize_params,
    session_new_params_with_environment, session_prompt_params, session_set_mode_params,
    AcpClientTransport, ChannelTransport, EngineConfig, HostResponder, LocalHostResponder,
    RenderEvent, Transport,
};
use burin_tui_util::completion_control::call_progress_visible_delta;
use harn_serve::adapters::acp::AcpSessionEnvironmentConfig;
use serde_json::Value;
use tokio::time::{timeout_at, Instant};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(30);

#[allow(unused_imports)]
pub use burin_tui_util::test_env::EnvGuard;

pub async fn run_engine_probe(
    project_root: &str,
    pipeline_source: &str,
    prompt: &str,
    deadline: Duration,
) -> (Value, Vec<String>) {
    run_engine_probe_with_config(
        project_root,
        pipeline_source,
        prompt,
        deadline,
        EngineConfig::default().without_provider_credentials(),
    )
    .await
}

pub async fn run_engine_probe_with_config(
    project_root: &str,
    pipeline_source: &str,
    prompt: &str,
    deadline: Duration,
    config: EngineConfig,
) -> (Value, Vec<String>) {
    run_engine_probe_with_responder(
        project_root,
        pipeline_source,
        prompt,
        deadline,
        config,
        &LocalHostResponder::new(),
        None,
    )
    .await
}

pub async fn run_engine_probe_with_responder(
    project_root: &str,
    pipeline_source: &str,
    prompt: &str,
    deadline: Duration,
    config: EngineConfig,
    responder: &dyn HostResponder,
    mode: Option<&str>,
) -> (Value, Vec<String>) {
    run_engine_probe_session(
        project_root,
        pipeline_source,
        prompt,
        deadline,
        ProbeSession {
            config,
            responder,
            mode,
            environment: inherited_session_environment(),
        },
    )
    .await
}

// Some integration binaries use only the inherited-policy entry points.
#[allow(dead_code)]
pub async fn run_engine_probe_with_environment(
    project_root: &str,
    pipeline_source: &str,
    deadline: Duration,
    environment: AcpSessionEnvironmentConfig,
) -> (Value, Vec<String>) {
    run_engine_probe_session(
        project_root,
        pipeline_source,
        "probe the declared session environment",
        deadline,
        ProbeSession {
            config: EngineConfig::default()
                .without_provider_credentials()
                .non_interactive(),
            responder: &LocalHostResponder::new(),
            mode: None,
            environment,
        },
    )
    .await
}

struct ProbeSession<'a> {
    config: EngineConfig,
    responder: &'a dyn HostResponder,
    mode: Option<&'a str>,
    environment: AcpSessionEnvironmentConfig,
}

async fn run_engine_probe_session(
    project_root: &str,
    pipeline_source: &str,
    prompt: &str,
    deadline: Duration,
    session: ProbeSession<'_>,
) -> (Value, Vec<String>) {
    let ProbeSession {
        config,
        responder,
        mode,
        environment,
    } = session;
    let dir = tempfile::TempDir::new().expect("pipeline temp dir");
    let pipeline = dir.path().join("probe.harn");
    std::fs::write(&pipeline, pipeline_source).expect("write probe pipeline");

    let mut config = config.with_project_root(project_root);
    // The confined default is requested even from `EngineConfig::default()`, and
    // where the OS mechanism is missing it refuses to spawn any child. A probe
    // that runs a command would then observe no child and an empty result, which
    // reads as the thing under test failing. Relaxed only on a
    // host that cannot confine; a developer machine still probes confined.
    burin_tui_engine::relax_sandbox_profile_for_host(&mut config.sandbox);
    let mut transport =
        ChannelTransport::spawn_with_config(Some(pipeline.to_string_lossy().into_owned()), config)
            .expect("spawn engine");
    let mut frames = transport.take_frames().expect("frames");

    let init_id = transport
        .request("initialize", initialize_params())
        .expect("initialize request");
    await_response(&mut frames, &transport, responder, init_id, STARTUP_TIMEOUT)
        .await
        .expect("initialize response");

    let new_id = transport
        .request(
            "session/new",
            session_new_params_with_environment(project_root, &environment),
        )
        .expect("session/new request");
    let new_result = await_response(&mut frames, &transport, responder, new_id, STARTUP_TIMEOUT)
        .await
        .expect("session/new response");
    let session_id = new_result
        .get("sessionId")
        .and_then(Value::as_str)
        .expect("session id");

    if let Some(mode) = mode {
        let mode_id = transport
            .request(
                "session/set_mode",
                session_set_mode_params(session_id, mode),
            )
            .expect("session/set_mode request");
        await_response(&mut frames, &transport, responder, mode_id, STARTUP_TIMEOUT)
            .await
            .expect("session/set_mode response");
    }

    let prompt_id = transport
        .request("session/prompt", session_prompt_params(session_id, prompt))
        .expect("session/prompt request");
    let expires_at = Instant::now() + deadline;
    let mut text = String::new();
    let mut host_methods = Vec::new();
    loop {
        let raw = match timeout_at(expires_at, frames.recv()).await {
            Ok(Some(raw)) => raw,
            Ok(None) => panic!(
                "engine frame stream closed before prompt response id={prompt_id}; \
                 host_methods={host_methods:?}, response_bytes={}",
                text.len(),
            ),
            Err(_) => panic!(
                "timed out waiting for prompt response id={prompt_id}; \
                 host_methods={host_methods:?}, response_bytes={}",
                text.len(),
            ),
        };
        match decode_frame(&raw) {
            RenderEvent::HostRequest { id, method, params } => {
                host_methods.push(method.clone());
                transport
                    .pump_host_request(responder, id, &method, &params)
                    .expect("host reply");
            }
            RenderEvent::AgentMessageChunk { text: chunk, .. } => text = chunk,
            RenderEvent::SessionUpdateOther { kind, update, .. } if kind == "call_progress" => {
                if let Some(delta) = call_progress_visible_delta(&update) {
                    text.push_str(delta);
                }
            }
            RenderEvent::Response { id, .. } if id.as_u64() == Some(prompt_id) => break,
            RenderEvent::Error { id, message, .. } if id.as_u64() == Some(prompt_id) => {
                panic!("prompt error: {message}");
            }
            RenderEvent::EngineExited { reason } => panic!("engine exited: {reason:?}"),
            _ => {}
        }
    }

    let envelope = serde_json::from_str(&text)
        .unwrap_or_else(|error| panic!("probe emitted non-JSON: {error}\n{text}"));
    (envelope, host_methods)
}
