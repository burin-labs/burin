//! The engine served over a pipe, for an app that runs it as its own program.
//!
//! The pipe is also where a person's GitHub login joins their chat. The app
//! declares a chat's environment, but only this process knows whether the login
//! can be read, and Harn refuses every `gh` call whose login can't be.

use std::collections::VecDeque;
use std::io::{BufRead, Write};
use std::sync::Arc;

use anyhow::{anyhow, Context, Result};
use burin_tui_util::github_cli_login::{self, GithubCliLoginDecision};
use burin_tui_util::localization::Locale;
use serde_json::{json, Value};
use tokio::sync::mpsc::{self, UnboundedSender};

use crate::provider_credentials::{GithubCliLogin, GITHUB_LOGIN_ENV};
use crate::transport::HarnLogs;
use crate::{
    build_acp_server_config, EngineConfig, PreparedEngineLaunch, HARN_ENGINE_THREAD_STACK_SIZE,
};

const QUESTION_ID: &str = "burin-github-login";

/// Serve ACP on this process's stdin and stdout. `github_login` is the language
/// to ask a person about their GitHub login in; without it no chat gets one.
pub fn run_acp_stdio_server(
    pipeline: Option<String>,
    engine_config: EngineConfig,
    github_login: Option<Locale>,
) -> Result<()> {
    serve_acp_lines(
        pipeline,
        engine_config,
        github_login,
        std::io::BufReader::new(std::io::stdin()),
        std::io::stdout(),
    )
}

/// A dedicated engine-stack thread accommodates the VM's stack requirements
/// and the ACP server's non-Send future.
pub fn serve_acp_lines(
    pipeline: Option<String>,
    engine_config: EngineConfig,
    github_login: Option<Locale>,
    input: impl BufRead + Send + 'static,
    mut output: impl Write + Send + 'static,
) -> Result<()> {
    let llm_mock_mode = engine_config.llm_mock.prepare()?;
    let project_root = engine_config.resolved_project_root();
    let prepared = PreparedEngineLaunch::capture(&engine_config, &project_root)?;
    let PreparedEngineLaunch {
        project_root,
        launcher,
        provider_credentials,
        github_login: login,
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

    let (requests, request_rx) = mpsc::unbounded_channel::<Value>();
    let (frames, mut frame_rx) = mpsc::unbounded_channel::<String>();
    let asking = login.zip(github_login);
    if let Some((login, _)) = &asking {
        login.report_first_use_to(&frames);
    }
    let question_frames = frames.clone();
    // Ends with the input, so nothing waits for it.
    std::thread::Builder::new()
        .name("burin-acp-input".to_string())
        .spawn(move || {
            let incoming = input
                .lines()
                .map_while(std::result::Result::ok)
                .filter_map(|line| serde_json::from_str(line.trim()).ok());
            relay(incoming, asking, &requests, &question_frames);
        })
        .context("spawn the ACP input thread")?;
    let output_thread = std::thread::Builder::new()
        .name("burin-acp-output".to_string())
        .spawn(move || {
            while let Some(frame) = frame_rx.blocking_recv() {
                if writeln!(output, "{frame}")
                    .and_then(|()| output.flush())
                    .is_err()
                {
                    break;
                }
            }
        })
        .context("spawn the ACP output thread")?;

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
            let (server, _control) =
                harn_serve::run_acp_channel_server_with_handle(config, request_rx, frames);
            runtime.block_on(server);
            harn_vm::process_sandbox::remove_process_temp_dir();
            let persisted = llm_mock_mode.persist();
            harn_vm::llm::clear_cli_llm_mock_mode();
            persisted
        })
        .context("spawn the stdio ACP server thread")?;

    server_thread
        .join()
        .map_err(|_| anyhow!("the stdio ACP server thread panicked"))??;
    // The server stops when the input ends, so every frame is on its way out.
    let _ = output_thread.join();
    Ok(())
}

/// Pass the app's messages on, in order. The first message that opens a chat
/// waits for the person's answer, so the answer already counts for that chat.
fn relay(
    mut incoming: impl Iterator<Item = Value>,
    asking: Option<(Arc<GithubCliLogin>, Locale)>,
    requests: &UnboundedSender<Value>,
    frames: &UnboundedSender<String>,
) {
    let mut waiting = VecDeque::new();
    let mut asked = false;
    while let Some(mut message) = waiting.pop_front().or_else(|| incoming.next()) {
        if let Some(((login, locale), grants)) = asking.as_ref().zip(chat_grants(&mut message)) {
            if !asked && login.folder_is_trusted() && login.can_be_offered() {
                asked = true;
                let Some(answer) = ask(*locale, &mut incoming, &mut waiting, frames) else {
                    return;
                };
                save(*locale, &answer);
            }
            let has_token = grants.iter().any(|grant| {
                grant["expose_as_env"]
                    .as_str()
                    .is_some_and(|name| name.eq_ignore_ascii_case(GITHUB_LOGIN_ENV))
            });
            if !has_token {
                grants.extend(
                    login
                        .grant()
                        .and_then(|grant| serde_json::to_value(grant).ok()),
                );
            }
        }
        if requests.send(message).is_err() {
            return;
        }
    }
}

/// What a message that opens a chat grants to the chat's programs.
fn chat_grants(message: &mut Value) -> Option<&mut Vec<Value>> {
    let policy = message.get_mut("params")?.get_mut("environmentPolicy")?;
    if policy["kind"] != "granted" {
        return None;
    }
    policy.get_mut("grants")?.as_array_mut()
}

/// Ask, and keep what else arrives until the reply. `None` when the input ended.
fn ask(
    locale: Locale,
    incoming: &mut impl Iterator<Item = Value>,
    waiting: &mut VecDeque<Value>,
    frames: &UnboundedSender<String>,
) -> Option<Value> {
    let question = github_cli_login::question(locale);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": QUESTION_ID,
        "method": burin_tui_protocol::method::GITHUB_LOGIN_QUESTION,
        "params": {
            "question": format!("{}\n\n{}", question.title, question.detail),
            "type": "approval",
            "options": [question.allow, question.not_now],
            "yes_options": [question.allow],
        },
    });
    frames.send(frame.to_string()).ok()?;
    for message in incoming {
        if message["id"] == QUESTION_ID {
            return Some(message);
        }
        waiting.push_back(message);
    }
    None
}

/// Only the two offered answers are saved. Anything else is no answer.
fn save(locale: Locale, answer: &Value) {
    let question = github_cli_login::question(locale);
    let decision = match answer["result"].as_str() {
        Some(text) if text == question.allow => GithubCliLoginDecision::Allowed,
        Some(text) if text == question.not_now => GithubCliLoginDecision::Declined,
        _ => return,
    };
    if let Err(error) = github_cli_login::save(decision) {
        eprintln!("[burin] The answer about the GitHub login was not saved: {error}");
    }
}
