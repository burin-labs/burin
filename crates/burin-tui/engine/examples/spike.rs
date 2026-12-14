//! In-process harn agent engine spike (de-risk for #1366).
//!
//! Proves a Rust binary drives the harn agent engine over ACP with NO
//! subprocess: `harn_serve::run_acp_channel_server` runs on a tokio task inside
//! this process, wired over in-memory mpsc channels.
//!
//! Flow:
//!   1. spawn the in-process ACP channel server pointed at `mode/auto.harn`
//!   2. send `initialize`            -> print the JSON-RPC response
//!   3. send `session/new`           -> print the response, capture sessionId
//!   4. (stretch, opt-in) `session/prompt` -> stream `session/update` frames
//!
//! Run (minimum — initialize + session/new round-trip):
//!   cargo run -p burin-tui-engine --example spike
//!
//! Run (stretch — one prompt turn against a local Ollama model; free, local):
//!   HARN_LLM_PROVIDER=ollama HARN_LLM_MODEL=gemma4:26b \
//!     cargo run -p burin-tui-engine --example spike -- --prompt "say hi in 3 words"
//!
//! Env honored:
//!   HARN_PROJECT_ROOT  project root (defaults to CWD); becomes session cwd
//!   BURIN_PIPELINE      override the .harn pipeline path
//!   HARN_LLM_PROVIDER / HARN_LLM_MODEL  pick the model for the prompt turn

use std::time::Duration;

use anyhow::{anyhow, Result};
use burin_tui_engine::{
    await_response, decode_frame, inherited_session_environment, initialize_params,
    session_new_params_with_environment, session_prompt_params, AcpClientTransport,
    ChannelTransport, LocalHostResponder, RenderEvent, Transport,
};
use serde_json::Value;
use tokio::time::timeout;

fn main() -> Result<()> {
    if burin_tui_engine::run_process_guardian_if_requested() {
        unreachable!("process guardian execution does not return");
    }
    run()
}

#[tokio::main(flavor = "multi_thread")]
async fn run() -> Result<()> {
    // --- args -------------------------------------------------------------
    let mut prompt: Option<String> = None;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        if arg == "--prompt" {
            prompt = args.next();
        }
    }

    // --- resolve project root + pipeline ---------------------------------
    let project_root = std::env::var("HARN_PROJECT_ROOT")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            std::env::current_dir()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|_| ".".to_string())
        });

    let pipeline = std::env::var("BURIN_PIPELINE").ok().unwrap_or_else(|| {
        // Same pipeline the TS TUI uses for `harn serve acp` (see
        // tui/src/runtime/runtime-context.ts: <pipelineDir>/mode/auto.harn).
        format!("{project_root}/Sources/BurinCore/Resources/pipelines/mode/auto.harn")
    });

    // harn's hostlib fs staging wants a state dir; mirror what the TS bridge
    // wires (HARN_STATE_DIR=<project>/.harn) if the caller didn't set one.
    if std::env::var("HARN_STATE_DIR").is_err() {
        // SAFETY: single-threaded setup before any engine task touches env.
        std::env::set_var("HARN_STATE_DIR", format!("{project_root}/.harn"));
    }

    eprintln!("[spike] project_root = {project_root}");
    eprintln!("[spike] pipeline     = {pipeline}");
    eprintln!(
        "[spike] pipeline exists = {}",
        std::path::Path::new(&pipeline).exists()
    );

    // --- spawn the in-process engine -------------------------------------
    let mut transport = ChannelTransport::spawn(Some(pipeline));
    let mut frames = transport
        .take_frames()
        .ok_or_else(|| anyhow!("frame receiver already taken"))?;

    // Host-callback responder: answers the engine's server->client requests
    // (host/capabilities, host/call, session/request_permission, fs/...) so a
    // prompt turn doesn't block. The headless `LocalHostResponder` implements
    // just enough for a no-tool turn; a real app supplies its own.
    let responder = LocalHostResponder::new();

    // --- 1) initialize ----------------------------------------------------
    let init_id = transport.request("initialize", initialize_params())?;
    let init = await_response(
        &mut frames,
        &transport,
        &responder,
        init_id,
        Duration::from_secs(30),
    )
    .await?;
    println!("\n=== initialize response (id={init_id}) ===");
    println!("{}", serde_json::to_string_pretty(&init)?);

    // --- 2) session/new ---------------------------------------------------
    let new_id = transport.request(
        "session/new",
        session_new_params_with_environment(&project_root, &inherited_session_environment()),
    )?;
    let new_result = await_response(
        &mut frames,
        &transport,
        &responder,
        new_id,
        Duration::from_secs(30),
    )
    .await?;
    println!("\n=== session/new response (id={new_id}) ===");
    println!("{}", serde_json::to_string_pretty(&new_result)?);

    let session_id = new_result
        .get("sessionId")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("session/new response had no sessionId"))?
        .to_string();
    println!("\n[spike] MINIMUM SUCCESS: in-process initialize + session/new round-trip OK.");
    println!("[spike] session_id = {session_id}");

    // --- 3) stretch: one prompt turn -------------------------------------
    let Some(prompt_text) = prompt else {
        println!(
            "\n[spike] no --prompt given; stopping at session/new (minimum de-risk).\n\
             [spike] to exercise a prompt turn against a free local model, run e.g.:\n\
             [spike]   HARN_LLM_PROVIDER=ollama HARN_LLM_MODEL=gemma4:26b \\\n\
             [spike]     cargo run -p burin-tui-engine --example spike -- --prompt \"say hi\""
        );
        return Ok(());
    };

    println!("\n=== session/prompt: {prompt_text:?} ===");
    let prompt_id = transport.request(
        "session/prompt",
        session_prompt_params(&session_id, &prompt_text),
    )?;

    // Stream session/update frames until the prompt response (or error) for
    // `prompt_id` lands, or we hit an inactivity timeout (no model wired up).
    let mut assistant_text = String::new();
    let mut got_terminal = false;
    // The ordered host-request sequence harn triggers, for the report.
    let mut host_request_log: Vec<String> = Vec::new();
    let inactivity = Duration::from_secs(180);
    loop {
        let Ok(Some(raw)) = timeout(inactivity, frames.recv()).await else {
            println!("\n[spike] timed out waiting for prompt activity ({inactivity:?}).");
            println!(
                "[spike] host-request sequence observed: {}",
                if host_request_log.is_empty() {
                    "(none)".to_string()
                } else {
                    host_request_log.join(" -> ")
                }
            );
            break;
        };
        match decode_frame(&raw) {
            RenderEvent::HostRequest { id, method, params } => {
                // Pump it: answer on the request channel so the engine's
                // blocked host_bridge.call(...) wakes and the turn proceeds.
                let label = if method == "host/call" {
                    let name = params.get("name").and_then(|v| v.as_str()).unwrap_or("?");
                    format!("host/call:{name}")
                } else {
                    method.clone()
                };
                eprintln!("[spike] host request -> {label} (answering)");
                host_request_log.push(label);
                transport.pump_host_request(&responder, id, &method, &params)?;
            }
            RenderEvent::AgentMessageChunk { text, .. } => {
                print!("{text}");
                use std::io::Write;
                let _ = std::io::stdout().flush();
                assistant_text.push_str(&text);
            }
            RenderEvent::AgentThoughtChunk { text, .. } => {
                eprint!("\x1b[2m{text}\x1b[0m");
            }
            RenderEvent::ToolCall {
                tool_name,
                tool_call_id,
                ..
            } => {
                println!("\n[spike] tool_call: {tool_name} ({tool_call_id})");
            }
            RenderEvent::ToolCallUpdate {
                tool_call_id,
                status,
                ..
            } => {
                println!("[spike] tool_call_update: {tool_call_id} -> {status}");
            }
            RenderEvent::Plan { .. } => println!("[spike] plan update"),
            RenderEvent::SessionUpdateOther { kind, update, .. } => {
                // harn streams an LLM call's visible deltas as `call_progress`
                // updates (vendor extension, not canonical agent_message_chunk)
                // when the pipeline drives `llm_call` + `emit_response`. Surface
                // them so a streaming turn is observable; capture the delta as
                // assistant text for the stretch-success check.
                if kind == "call_progress" {
                    if let Some(delta) = update
                        .get("content")
                        .and_then(|c| c.get("visible_delta"))
                        .and_then(|d| d.as_str())
                    {
                        print!("{delta}");
                        use std::io::Write;
                        let _ = std::io::stdout().flush();
                        assistant_text.push_str(delta);
                    }
                } else {
                    eprintln!("[spike] session/update: {kind}");
                }
            }
            RenderEvent::Response { id, result } if id.as_u64() == Some(prompt_id) => {
                println!("\n[spike] session/prompt response (id={prompt_id}):");
                println!("{}", serde_json::to_string_pretty(&result)?);
                got_terminal = true;
                break;
            }
            RenderEvent::Error {
                id, code, message, ..
            } if id.as_u64() == Some(prompt_id) => {
                println!("\n[spike] session/prompt ERROR (id={prompt_id}): [{code}] {message}");
                got_terminal = true;
                break;
            }
            other => eprintln!("[spike] (other frame) {other:?}"),
        }
    }

    if got_terminal {
        println!(
            "\n[spike] host-request sequence observed: {}",
            if host_request_log.is_empty() {
                "(none)".to_string()
            } else {
                host_request_log.join(" -> ")
            }
        );
    }
    if got_terminal && !assistant_text.is_empty() {
        println!("\n[spike] STRETCH SUCCESS: host callbacks answered; prompt turn streamed assistant text in-process.");
        println!("[spike] assistant_text = {assistant_text:?}");
    } else if got_terminal {
        println!("\n[spike] prompt turn completed (no assistant text — likely no model wired).");
    }

    Ok(())
}
