//! Process-fixture helpers for `output_contract`. Kept out of that file so it
//! stays under the Rust new-file line cap. Lives under `tests/support/` so
//! Cargo does not treat it as its own integration crate.

use std::io::Write;
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::Duration;

use serde_json::json;

use super::common;

pub(crate) fn prepare_scanned_pytest_project(project: &Path) {
    std::fs::write(project.join("main.py"), "VALUE = 1\n").unwrap();
    std::fs::write(project.join("AGENTS.md"), "Test: `python3 -m pytest -q`\n").unwrap();
    std::fs::write(
        project.join("pyproject.toml"),
        "[tool.pytest.ini_options]\ntestpaths = [\"tests\"]\n",
    )
    .unwrap();
    std::fs::create_dir(project.join("tests")).unwrap();
    std::fs::write(
        project.join("tests/test_main.py"),
        "from main import VALUE\n\n\ndef test_changed_value():\n    assert VALUE == 2\n",
    )
    .unwrap();

    let resources = common::bundled_pipelines_dir()
        .parent()
        .unwrap()
        .to_path_buf();
    let ipc = project.join(".burin/ipc/scanner-fixture");
    std::fs::create_dir_all(&ipc).unwrap();
    let pipeline = ipc.join("scanner.harn");
    std::fs::copy(
        resources.join("host-pipelines/scanner-hostlib-ipc.harn"),
        &pipeline,
    )
    .unwrap();
    let input = ipc.join("input.json");
    std::fs::write(
        &input,
        json!({
            "root": project,
            "include_hidden": false,
            "max_files": 0,
            "include_git_history": false,
            "repo_map_token_budget": 1200
        })
        .to_string(),
    )
    .unwrap();
    // Stage under the project just as the IDE does, preserving scanner confinement.
    let scan = std::process::Command::new(resources.join("bin/harn"))
        .args(["run"])
        .arg(&pipeline)
        .arg("--")
        .arg(&input)
        .current_dir(project)
        .output()
        .expect("run the bundled scanner producer");
    assert!(
        scan.status.success(),
        "scanner failed: {}",
        String::from_utf8_lossy(&scan.stderr)
    );
    let stdout = String::from_utf8(scan.stdout).unwrap();
    let native_json = stdout
        .lines()
        .find_map(|line| line.strip_prefix("BURIN_HOSTLIB_SCANNER_RESULT:"))
        .expect("native scanner result");
    let result: serde_json::Value = serde_json::from_str(native_json).unwrap();
    assert_eq!(result["truncated"], json!(false));
    assert!(result["project"]["test_commands"]
        .as_object()
        .is_some_and(|commands| commands.contains_key("python -m pytest")));
    let files = result["files"].as_array().expect("scanner file census");
    for expected in ["main.py", "tests/test_main.py"] {
        assert!(files.iter().any(|file| file["relative_path"] == expected));
    }
    let index = project.join(".burin/index");
    std::fs::create_dir_all(&index).unwrap();
    std::fs::write(index.join("scan-result.json"), native_json).unwrap();
}

pub(crate) fn inspection_reply_shape(inspected: &serde_json::Value) -> serde_json::Value {
    use serde_json::Value;

    let value_kind = |value: Option<&Value>| match value {
        None => "missing",
        Some(Value::Null) => "null",
        Some(Value::String(_)) => "string",
        Some(Value::Object(_)) => "object",
        Some(Value::Array(_)) => "array",
        Some(Value::Bool(_)) => "boolean",
        Some(Value::Number(_)) => "number",
    };
    let view = inspected.get("harn_view");
    let visible = view.and_then(|view| view.get("visible_text"));
    json!({
        "harn_view_kind": value_kind(view),
        "harn_view_error_kind": value_kind(inspected.get("harn_view_error")),
        "visible_text_kind": value_kind(visible),
        "visible_text_bytes": visible.and_then(Value::as_str).map(str::len),
    })
}

fn llm_mock_auxiliary_absorber() -> serde_json::Value {
    json!({
        "id": "auxiliary",
        "scope": "default",
        "consume": "sticky",
        "match": "*",
        "text": "generic"
    })
}

fn llm_mock_agent_main_done(id: &str, text: &str) -> serde_json::Value {
    json!({
        "id": id,
        "scope": "agent.main",
        "consume": "sticky",
        "match": "*",
        "text": text
    })
}

fn write_llm_mock_jsonl(dir: &Path, file_name: &str, rows: &[serde_json::Value]) -> PathBuf {
    let path = dir.join(file_name);
    let mut body = common::mock_header().to_string();
    for row in rows {
        body.push('\n');
        body.push_str(&row.to_string());
    }
    body.push('\n');
    std::fs::write(&path, body).expect("write llm mock");
    path
}

#[derive(Debug)]
pub(crate) struct ProviderRequestObservation {
    pub(crate) request_path: String,
    pub(crate) reached_chat_endpoint: bool,
    pub(crate) authorized: bool,
}

pub(crate) struct LocalOpenAiProvider {
    address: SocketAddr,
    stopped: Arc<AtomicBool>,
    thread: Option<thread::JoinHandle<()>>,
}

impl Drop for LocalOpenAiProvider {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::Release);
        let _ = TcpStream::connect_timeout(&self.address, Duration::from_millis(500));
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

pub(crate) fn write_credential_smoke_provider_catalog(dir: &Path) -> PathBuf {
    write_credential_smoke_provider_catalog_for(dir, "cerebras", "CEREBRAS_BASE_URL")
}

// This support module is compiled by several separate integration binaries.
#[allow(dead_code)]
pub(crate) fn write_unknown_training_provider_catalog(dir: &Path) -> PathBuf {
    write_credential_smoke_provider_catalog_for(
        dir,
        "fixture_undeclared",
        "FIXTURE_UNDECLARED_BASE_URL",
    )
}

fn write_credential_smoke_provider_catalog_for(
    dir: &Path,
    provider: &str,
    endpoint_env: &str,
) -> PathBuf {
    let path = dir.join("provider-catalog-credential-smoke.json");
    burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
        &path,
        &json!({
            "providers": [{
                "id": provider,
                "classification": "hosted",
                "endpoint": {
                    "base_url": "https://api.cerebras.ai/v1",
                    "base_url_env": endpoint_env,
                    "chat_endpoint": "/chat/completions"
                },
                "auth": { "style": "bearer", "env": ["CEREBRAS_API_KEY"], "required": true },
                "protocols": ["openai_chat_completions"]
            }],
            "models": [{
                "id": "credential-smoke-model",
                "name": "Credential smoke model",
                "provider": provider,
                "tool_support": { "native": false, "text": true, "preferred_format": "text" }
            }],
            "aliases": [{
                "name": "credential-smoke",
                "model_id": "credential-smoke-model",
                "provider": provider
            }],
            "variants": [],
            "qc_defaults": {}
        })
        .to_string(),
    );
    path
}

/// Supply the owned mock endpoint's facts to the Harn runtime in child processes.
pub(crate) fn write_credential_smoke_host_config(
    dir: &Path,
    base_url: &str,
    training_known: bool,
) -> PathBuf {
    let address: SocketAddr = base_url
        .strip_prefix("http://")
        .and_then(|value| value.strip_suffix("/v1"))
        .expect("credential fixture must use the local HTTP endpoint")
        .parse()
        .expect("credential fixture endpoint must be a socket address");
    assert!(address.ip().is_loopback(), "fixture must stay on loopback");
    let endpoint = serde_json::to_string(base_url).expect("encode fixture endpoint");
    let (provider, endpoint_env, controls) = if training_known {
        (
            "cerebras",
            "CEREBRAS_BASE_URL",
            r#"[providers.cerebras.data_controls]
control_scope = "none"
retention_default = "unspecified"
training_default = "does_not_train"
checked_on = "2026-10-29"
sources = []
note = "The owned loopback fixture does not train on requests."
"#,
        )
    } else {
        ("fixture_undeclared", "FIXTURE_UNDECLARED_BASE_URL", "")
    };
    let path = dir.join("credential-smoke-host-providers.toml");
    std::fs::write(
        &path,
        format!(
            "[providers.{provider}]\nbase_url = {endpoint}\nbase_url_env = \"{endpoint_env}\"\nauth_env = \"CEREBRAS_API_KEY\"\n{controls}"
        ),
    )
    .expect("write fixture provider facts");
    path
}

pub(crate) fn spawn_local_openai_provider(
    expected_bearer: String,
) -> (
    String,
    mpsc::Receiver<ProviderRequestObservation>,
    LocalOpenAiProvider,
) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind local provider");
    let address = listener.local_addr().expect("local provider address");
    let (observations_tx, observations_rx) = mpsc::channel();
    let stopped = Arc::new(AtomicBool::new(false));
    let thread_stopped = stopped.clone();
    let thread = thread::spawn(move || loop {
        let (mut stream, _) = match listener.accept() {
            Ok(connection) => connection,
            Err(_) => break,
        };
        if thread_stopped.load(Ordering::Acquire) {
            break;
        }
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .expect("set provider read timeout");
        let mut request = Vec::new();
        let mut buffer = [0_u8; 16_384];
        let mut expected_request_len = None;
        loop {
            match std::io::Read::read(&mut stream, &mut buffer) {
                Ok(0) => break,
                Ok(read) => {
                    request.extend_from_slice(&buffer[..read]);
                    if expected_request_len.is_none() {
                        expected_request_len = request
                            .windows(4)
                            .position(|window| window == b"\r\n\r\n")
                            .map(|header_end| {
                                let headers = String::from_utf8_lossy(&request[..header_end]);
                                let content_len = headers
                                    .lines()
                                    .find_map(|line| {
                                        let (name, value) = line.split_once(':')?;
                                        name.eq_ignore_ascii_case("content-length")
                                            .then(|| value.trim().parse::<usize>().ok())
                                            .flatten()
                                    })
                                    .unwrap_or_default();
                                header_end + 4 + content_len
                            });
                    }
                    if expected_request_len.is_some_and(|expected| request.len() >= expected) {
                        break;
                    }
                }
                Err(error)
                    if matches!(
                        error.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    break;
                }
                Err(_) => break,
            }
        }
        let request = String::from_utf8_lossy(&request).to_ascii_lowercase();
        let request_path = request.lines().next().unwrap_or_default().to_string();
        let observation = ProviderRequestObservation {
            request_path,
            reached_chat_endpoint: request.starts_with("post /v1/chat/completions "),
            authorized: request.contains(&format!(
                "\r\nauthorization: bearer {}\r\n",
                expected_bearer.to_ascii_lowercase()
            )),
        };
        let _ = observations_tx.send(observation);

        let chunk = json!({
            "id": "chatcmpl-credential-smoke",
            "object": "chat.completion.chunk",
            "created": 1,
            "model": "credential-smoke-model",
            "choices": [{
                "index": 0,
                "delta": {
                    "content": "Credential reference resolved.\n\n<done>##DONE##</done>"
                }
            }]
        })
        .to_string();
        let terminal = json!({
            "id": "chatcmpl-credential-smoke",
            "object": "chat.completion.chunk",
            "created": 1,
            "model": "credential-smoke-model",
            "choices": [{ "index": 0, "delta": {}, "finish_reason": "stop" }],
            "usage": { "prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2 }
        });
        let terminal = terminal.to_string();
        let body = format!("data: {chunk}\n\ndata: {terminal}\n\ndata: [DONE]\n\n");
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(), body
        );
        let _ = stream.write_all(response.as_bytes());
    });
    (
        format!("http://{address}/v1"),
        observations_rx,
        LocalOpenAiProvider {
            address,
            stopped,
            thread: Some(thread),
        },
    )
}

pub(crate) fn write_done_mock(dir: &Path) -> PathBuf {
    write_llm_mock_jsonl(
        dir,
        "llm-mock.jsonl",
        &common::with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                llm_mock_agent_main_done("done", "Done.\n\n<done>##DONE##</done>"),
            ],
            "The fixture turn completed.",
        ),
    )
}

pub(crate) fn write_measured_done_mock(dir: &Path) -> PathBuf {
    let measured_turn = json!({
        "id": "measured-turn",
        "scope": "agent.main",
        "consume": "sticky",
        "match": "*",
        "text": "Done.\n\n<done>##DONE##</done>",
        "input_tokens": 37,
        "output_tokens": 5
    });
    write_llm_mock_jsonl(
        dir,
        "llm-mock-measured-prompt-error.jsonl",
        &common::with_completion_judge(
            [llm_mock_auxiliary_absorber(), measured_turn],
            "The measured fixture turn completed.",
        ),
    )
}

pub(crate) fn write_ask_user_mock(dir: &Path, file_name: &str) -> PathBuf {
    let ask = json!({
        "id": "ask",
        "scope": "agent.main",
        "consume": "once",
        "match": "*",
        "tool_calls": [{
            "name": "ask_user",
            "arguments": { "question": "Which output format should I use?" }
        }]
    });
    let finish = json!({
        "id": "finish",
        "scope": "agent.main",
        "consume": "once",
        "match": "*No human is present*",
        "text": "No human is present, so I will proceed best-effort.\n\n<done>##DONE##</done>"
    });
    write_llm_mock_jsonl(
        dir,
        file_name,
        &common::with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                ask,
                finish,
                llm_mock_agent_main_done(
                    "done-fallback",
                    "No human is present, so I will proceed best-effort.\n\n<done>##DONE##</done>",
                ),
            ],
            "The best-effort headless turn completed.",
        ),
    )
}

pub(crate) fn write_pr_trigger_inspect_mock(dir: &Path) -> PathBuf {
    write_llm_mock_jsonl(
        dir,
        "llm-mock.jsonl",
        &common::with_completion_judge(
            [
                llm_mock_auxiliary_absorber(),
                llm_mock_agent_main_done(
                    "inspect",
                    "I inspected the PR trigger context.\n\n<done>##DONE##</done>",
                ),
            ],
            "The PR trigger was inspected.",
        ),
    )
}
