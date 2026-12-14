//! Live tool-using-turn validation against the Rust TUI host boundary (#1420).
//!
//! Unlike `turn_integration.rs` (which uses `LocalHostResponder`'s null
//! answers), this drives the in-process engine with [`BurinHostResponder`] so
//! the model gets project/session facts while deterministic tools are served by
//! harn-hostlib inside the engine. It is
//! `#[ignore]`d by default — run it explicitly when local Ollama is up:
//!
//! ```sh
//! cargo test -p burin-tui-app --test tool_turn_host -- --ignored --nocapture
//! ```
//!
//! It asserts the turn completes and prints the assistant text + host requests
//! so a human can confirm the host boundary stayed thin.

use std::time::Duration;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_engine::{
    await_response, decode_frame, inherited_session_environment, initialize_params,
    session_new_params_with_environment, session_prompt_params, session_set_mode_params,
    AcpClientTransport, ChannelTransport, EngineConfig, RenderEvent, Transport,
};
use burin_tui_host::{BurinHostResponder, HostConfig, PermissionPolicy};
use serde_json::Value;
use tokio::time::timeout;

const HOST_FACTS_PIPELINE: &str = r#"
pipeline default(harness: Harness) {
  let answer = harness.interaction.ask({question: "Which output format should I use?"})
  let files = harness.project.file_index({})
  let result = {answer: answer, files: files}
  // The typed output capability streams this host-facts result through ACP.
  harness.stdio.println(json_stringify(result))
  return result
}
"#;

fn pick_ollama_model() -> Option<String> {
    let body = probe("http://127.0.0.1:11434/api/tags")?;
    let value: Value = serde_json::from_str(&body).ok()?;
    let installed: Vec<String> = value
        .get("models")?
        .as_array()?
        .iter()
        .filter_map(|m| m.get("name").and_then(Value::as_str).map(str::to_string))
        .collect();
    // Prefer a coding-tuned local model.
    for pref in ["devstral-small-2:24b", "gemma4:26b"] {
        if installed.iter().any(|n| n == pref) {
            return Some(pref.to_string());
        }
    }
    installed.first().cloned()
}

fn probe(url: &str) -> Option<String> {
    use std::io::{Read, Write};
    use std::net::TcpStream;
    let host_port = url.strip_prefix("http://")?;
    let (authority, path) = match host_port.find('/') {
        Some(i) => (&host_port[..i], &host_port[i..]),
        None => (host_port, "/"),
    };
    let mut stream = TcpStream::connect(authority).ok()?;
    stream.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
    let req = format!("GET {path} HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut raw = String::new();
    stream.read_to_string(&mut raw).ok()?;
    let body = raw.split("\r\n\r\n").nth(1)?.to_string();
    let start = body.find('{')?;
    let end = body.rfind('}')?;
    Some(body[start..=end].to_string())
}

#[tokio::test(flavor = "multi_thread")]
async fn project_facts_round_trip_through_burin_host_responder() {
    let project = tempfile::TempDir::new().expect("temp project");
    let project_root = project.path().to_string_lossy().into_owned();
    std::fs::create_dir_all(project.path().join("src")).expect("create src");
    std::fs::create_dir_all(project.path().join("ignored")).expect("create ignored");
    std::fs::write(
        project.path().join("src/root.zig"),
        "pub const value = 1;\n",
    )
    .expect("write indexed source");
    std::fs::write(
        project.path().join("ignored/generated.zig"),
        "unreachable\n",
    )
    .expect("write ignored source");
    std::fs::write(project.path().join(".gitignore"), "ignored/\n").expect("write gitignore");
    std::env::set_var("HARN_PROJECT_ROOT", &project_root);
    std::env::set_var("HARN_STATE_DIR", format!("{project_root}/.harn"));

    let pipeline = project.path().join("ask_host_probe.harn");
    std::fs::write(&pipeline, HOST_FACTS_PIPELINE).expect("write host facts probe");

    let config = EngineConfig::default()
        .with_project_root(&project_root)
        .without_provider_credentials();
    let mut transport =
        ChannelTransport::spawn_with_config(Some(pipeline.to_string_lossy().into_owned()), config)
            .expect("spawn deterministic host probe engine");
    let mut frames = transport.take_frames().expect("frames");
    let responder = BurinHostResponder::new(project_root.clone());

    let init_id = transport
        .request("initialize", initialize_params())
        .expect("initialize request");
    await_response(
        &mut frames,
        &transport,
        &responder,
        init_id,
        Duration::from_secs(30),
    )
    .await
    .expect("initialize response");

    let new_id = transport
        .request(
            "session/new",
            session_new_params_with_environment(&project_root, &inherited_session_environment()),
        )
        .expect("session/new request");
    let new_result = await_response(
        &mut frames,
        &transport,
        &responder,
        new_id,
        Duration::from_secs(30),
    )
    .await
    .expect("session/new response");
    let session_id = new_result
        .get("sessionId")
        .and_then(Value::as_str)
        .expect("sessionId")
        .to_string();
    // Default ACP `ask` clamps the effect ceiling to read_only; emit_response
    // and host-mutating interaction.ask need `code`.
    let mode_id = transport
        .request(
            "session/set_mode",
            session_set_mode_params(&session_id, "code"),
        )
        .expect("session/set_mode request");
    await_response(
        &mut frames,
        &transport,
        &responder,
        mode_id,
        Duration::from_secs(30),
    )
    .await
    .expect("session/set_mode response");

    let prompt_id = transport
        .request(
            "session/prompt",
            session_prompt_params(&session_id, "probe ask_user host fallback"),
        )
        .expect("session/prompt request");

    let mut assistant = String::new();
    let mut host_requests: Vec<String> = Vec::new();
    loop {
        let raw = timeout(Duration::from_secs(60), frames.recv())
            .await
            .expect("prompt timeout")
            .expect("engine frame");
        match decode_frame(&raw) {
            RenderEvent::HostRequest { id, method, params } => {
                let label = if method == "host/call" {
                    format!(
                        "host/call:{}",
                        params.get("name").and_then(Value::as_str).unwrap_or("?")
                    )
                } else {
                    method.clone()
                };
                host_requests.push(label);
                transport
                    .pump_host_request(&responder, id, &method, &params)
                    .expect("host reply");
            }
            RenderEvent::AgentMessageChunk { text, .. } => assistant = text,
            RenderEvent::SessionUpdateOther { kind, update, .. } if kind == "call_progress" => {
                if let Some(delta) = update
                    .get("content")
                    .and_then(|c| c.get("visible_delta"))
                    .and_then(Value::as_str)
                {
                    assistant.push_str(delta);
                }
            }
            RenderEvent::Response { id, .. } if id.as_u64() == Some(prompt_id) => break,
            RenderEvent::Error { id, message, .. } if id.as_u64() == Some(prompt_id) => {
                panic!("prompt error: {message}");
            }
            RenderEvent::EngineExited { reason } => {
                panic!("engine exited: {reason:?}");
            }
            _ => {}
        }
    }

    assert!(
        host_requests
            .iter()
            .any(|request| request == "host/call:interaction.ask"),
        "probe must exercise the ACP host/call path, got {host_requests:?}",
    );
    assert!(
        host_requests
            .iter()
            .any(|request| request == "host/call:project.file_index"),
        "probe must exercise the project file-index ACP path, got {host_requests:?}",
    );
    assert!(
        !host_requests
            .iter()
            .any(|request| request == "builtin_call"),
        "ask_user fallback must not fall through to builtin_call: {host_requests:?}",
    );
    assert!(
        assistant.contains("No human is present"),
        "headless host-call probe should emit the best-effort sentinel, got {assistant:?}",
    );
    assert!(
        assistant.contains("src/root.zig") && !assistant.contains("ignored/generated.zig"),
        "file index must expose relative non-ignored paths, got {assistant:?}",
    );
    assert!(
        !assistant.contains(&project_root),
        "file index must not leak absolute project paths, got {assistant:?}",
    );
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires local Ollama + the bundled auto.harn pipeline"]
async fn tool_using_turn_with_hostlib_and_thin_host_completes() {
    let manifest_dir = env!("CARGO_MANIFEST_DIR");
    let project_root = std::path::Path::new(manifest_dir)
        .ancestors()
        .nth(3)
        .expect("repo root")
        .to_string_lossy()
        .into_owned();

    let Some(model) = pick_ollama_model() else {
        eprintln!("[tool-turn] Ollama not reachable — skipping live validation.");
        return;
    };
    eprintln!("[tool-turn] LIVE — model = {model}, root = {project_root}");
    std::env::set_var("HARN_PROJECT_ROOT", &project_root);
    std::env::set_var("HARN_STATE_DIR", format!("{project_root}/.harn"));
    std::env::set_var("HARN_LLM_PROVIDER", "ollama");
    std::env::set_var("HARN_LLM_MODEL", &model);

    let pipeline = format!("{project_root}/Sources/BurinCore/Resources/pipelines/mode/auto.harn");
    let mut transport = ChannelTransport::spawn(Some(pipeline));
    let mut frames = transport.take_frames().expect("frames");

    // The thin host responder, headless-style auto-approve so a permission
    // request can resolve without a UI. `set_task` seeds runtime.pipeline_input.
    let config = HostConfig {
        permission_policy: PermissionPolicy::AutoApprove,
        ..Default::default()
    };
    let responder = BurinHostResponder::with_config(project_root.clone(), config);
    responder.set_task("Read crates/burin-tui/app/Cargo.toml and report its [package] name.");

    // initialize + session/new.
    let init_id = transport
        .request("initialize", initialize_params())
        .unwrap();
    await_response(
        &mut frames,
        &transport,
        &responder,
        init_id,
        Duration::from_secs(30),
    )
    .await
    .expect("initialize response");
    let new_id = transport
        .request(
            "session/new",
            session_new_params_with_environment(&project_root, &inherited_session_environment()),
        )
        .unwrap();
    let new_result = await_response(
        &mut frames,
        &transport,
        &responder,
        new_id,
        Duration::from_secs(30),
    )
    .await
    .expect("session/new response");
    let session_id = new_result
        .get("sessionId")
        .and_then(Value::as_str)
        .expect("sessionId")
        .to_string();

    // Drive the prompt turn, draining + answering host requests via the thin
    // responder, until the prompt response lands or we time out.
    let prompt =
        "Read the file crates/burin-tui/app/Cargo.toml and tell me the [package] name field.";
    let prompt_id = transport
        .request("session/prompt", session_prompt_params(&session_id, prompt))
        .unwrap();

    let mut assistant = String::new();
    let mut tool_calls: Vec<String> = Vec::new();
    let mut host_requests: Vec<String> = Vec::new();
    let mut completed = false;
    loop {
        let Ok(Some(raw)) = timeout(Duration::from_secs(240), frames.recv()).await else {
            break;
        };
        match decode_frame(&raw) {
            RenderEvent::HostRequest { id, method, params } => {
                let label = if method == "host/call" {
                    format!(
                        "host/call:{}",
                        params.get("name").and_then(Value::as_str).unwrap_or("?")
                    )
                } else {
                    method.clone()
                };
                host_requests.push(label);
                transport
                    .pump_host_request(&responder, id, &method, &params)
                    .unwrap();
            }
            RenderEvent::AgentMessageChunk { text, .. } => assistant = text,
            RenderEvent::SessionUpdateOther { kind, update, .. } if kind == "call_progress" => {
                if let Some(delta) = update
                    .get("content")
                    .and_then(|c| c.get("visible_delta"))
                    .and_then(Value::as_str)
                {
                    assistant.push_str(delta);
                }
            }
            RenderEvent::ToolCall { tool_name, .. } => tool_calls.push(tool_name),
            RenderEvent::Response { id, .. } if id.as_u64() == Some(prompt_id) => {
                completed = true;
                break;
            }
            RenderEvent::Error { id, message, .. } if id.as_u64() == Some(prompt_id) => {
                panic!("prompt error: {message}");
            }
            RenderEvent::EngineExited { reason } => {
                panic!("engine exited: {reason:?}");
            }
            _ => {}
        }
    }

    eprintln!("[tool-turn] completed={completed}");
    eprintln!("[tool-turn] tool_calls={tool_calls:?}");
    eprintln!("[tool-turn] host_requests={host_requests:?}");
    eprintln!("[tool-turn] assistant:\n{assistant}");

    assert!(
        completed,
        "the tool-using turn should reach a terminal response"
    );
    // The host should only serve session/runtime facts; deterministic file
    // reads run inside harn-hostlib and should not come back over ACP as fs/*.
    assert!(
        host_requests.iter().any(|r| r == "host/capabilities"
            || r.contains("runtime")
            || r.contains("workspace.project_root")),
        "expected thin host requests served by BurinHostResponder; got {host_requests:?}"
    );
    assert!(
        !host_requests.iter().any(|r| r.starts_with("fs/")),
        "fs requests should be served by harn-hostlib, not BurinHostResponder: {host_requests:?}"
    );
}
