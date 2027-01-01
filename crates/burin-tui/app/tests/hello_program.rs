//! The real CLI owns native command containment; libtest does not own `main`.

mod common;

use std::io::{BufRead, BufReader, Read, Write};
use std::path::Path;
use std::process::{Child, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use anyhow::Result;
use burin_tui_app::core::approval_request_from_params;
use burin_tui_engine::{
    bring_up, decode_frame, inherited_session_environment, session_prompt_params,
    AcpClientTransport, BringUpConfig, HostResponse, RenderEvent, StartupSessionRequest, Transport,
};
use burin_tui_host::BurinHostResponder;
use serde_json::{json, Value};
use tokio::sync::mpsc::UnboundedReceiver;

struct HelloClient {
    child: Child,
    requests: Option<Sender<Value>>,
    frames: Option<UnboundedReceiver<String>>,
    next_id: AtomicU64,
    writer: Option<JoinHandle<()>>,
    reader: Option<JoinHandle<()>>,
    stderr: Option<JoinHandle<String>>,
}

impl HelloClient {
    fn start(project: &Path) -> Self {
        let entry = Path::new(env!("CARGO_MANIFEST_DIR")).join("../harn/personas/hello.harn");
        let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
        command
            .arg("acp-serve")
            .arg(&entry)
            .current_dir(project)
            .env("BURIN_PIPELINE_DIR", common::bundled_pipelines_dir())
            .env("BURIN_SKIP_KEYCHAIN", "1")
            .env("HARN_LLM_PROVIDER", "local")
            .env("HARN_LLM_MODEL", "hello-without-inference")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        common::with_hermetic_burin_home(&mut command, project);
        common::with_hermetic_harn_roots(&mut command, project);
        common::with_hermetic_git_config_block(&mut command);
        let mut child = command.spawn().expect("start the actual Burin CLI");
        let mut stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();
        let mut stderr = child.stderr.take().unwrap();
        let (requests, outbound) = mpsc::channel::<Value>();
        let (inbound, frames) = tokio::sync::mpsc::unbounded_channel();
        let writer = thread::spawn(move || {
            for frame in outbound {
                if writeln!(stdin, "{frame}")
                    .and_then(|_| stdin.flush())
                    .is_err()
                {
                    break;
                }
            }
        });
        let reader = thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                if inbound.send(line).is_err() {
                    break;
                }
            }
        });
        let stderr = thread::spawn(move || {
            let mut text = String::new();
            stderr
                .read_to_string(&mut text)
                .expect("read CLI diagnostics");
            text
        });
        Self {
            child,
            requests: Some(requests),
            frames: Some(frames),
            next_id: AtomicU64::new(1),
            writer: Some(writer),
            reader: Some(reader),
            stderr: Some(stderr),
        }
    }

    fn finish(&mut self) {
        self.requests.take();
        let expires = Instant::now() + Duration::from_secs(5);
        let status = loop {
            if let Some(status) = self.child.try_wait().expect("observe CLI exit") {
                break status;
            }
            assert!(
                Instant::now() < expires,
                "CLI did not stop after input closed"
            );
            thread::sleep(Duration::from_millis(10));
        };
        self.writer.take().unwrap().join().expect("close CLI input");
        self.reader
            .take()
            .unwrap()
            .join()
            .expect("drain CLI output");
        let stderr = self
            .stderr
            .take()
            .unwrap()
            .join()
            .expect("drain diagnostics");
        assert!(status.success(), "CLI failed: {status}\n{stderr}");
        println!(
            "Actual hello CLI reaped: pid={}, status={status}",
            self.child.id()
        );
    }
}

impl Drop for HelloClient {
    fn drop(&mut self) {
        self.requests.take();
        if !matches!(self.child.try_wait(), Ok(Some(_))) {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
        if let Some(writer) = self.writer.take() {
            let _ = writer.join();
        }
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
        if let Some(stderr) = self.stderr.take() {
            if let Ok(text) = stderr.join() {
                eprintln!("hello CLI diagnostics: {text}");
            }
        }
    }
}

impl Transport for HelloClient {
    fn send(&self, request: Value) -> Result<()> {
        self.requests.as_ref().unwrap().send(request)?;
        Ok(())
    }

    fn take_frames(&mut self) -> Option<UnboundedReceiver<String>> {
        self.frames.take()
    }
}

impl AcpClientTransport for HelloClient {
    fn next_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }
}

#[tokio::test]
async fn hello_program_executes_after_approval_and_stops_on_refusal() {
    for grant in [false, true] {
        let project = tempfile::TempDir::new().unwrap();
        let project_root = project.path().to_string_lossy().into_owned();
        let responder = BurinHostResponder::new(project_root.clone());
        let mut client = HelloClient::start(project.path());
        let mut frames = client.take_frames().unwrap();
        let session = bring_up(
            &client,
            &mut frames,
            &responder,
            &project_root,
            BringUpConfig {
                workspace_checkpoint: false,
                request: StartupSessionRequest::New,
                new_session_model: None,
                set_mode: Some("code".into()),
                environment_policy: Some(inherited_session_environment()),
            },
        )
        .await
        .expect("the actual hello entry starts");
        responder.set_agent_session_id(Some(session.session_id.clone()));
        let prompt = client
            .request(
                "session/prompt",
                session_prompt_params(&session.session_id, "run the hello program"),
            )
            .unwrap();
        let mut approvals = 0;
        tokio::time::timeout(Duration::from_secs(60), async {
            loop {
                let frame = frames.recv().await.expect("CLI remains connected");
                match decode_frame(&frame) {
                    RenderEvent::HostRequest { id, method, params } => {
                        if method == burin_tui_protocol::method::SESSION_REQUEST_PERMISSION {
                            approvals += 1;
                            let request = approval_request_from_params(&params).unwrap();
                            assert_eq!(request.tool_name, "run");
                            assert_eq!(
                                params["toolCall"]["rawInput"]["command"],
                                "echo hello from burin run-program"
                            );
                            let choice = if grant {
                                burin_tui_render::permission_grant_option_id(&request)
                            } else {
                                burin_tui_render::permission_reject_option_id(&request)
                            }
                            .expect("offered one-shot approval choice");
                            let reply = burin_tui_render::permission_response(&request, choice)
                                .expect("valid selected option");
                            client.respond_to_host(id, HostResponse::Ok(reply)).unwrap();
                        } else {
                            client
                                .pump_host_request(&responder, id, &method, &params)
                                .unwrap();
                        }
                    }
                    RenderEvent::Response { id, result } if id.as_u64() == Some(prompt) => {
                        assert_eq!(result["stopReason"], "end_turn");
                        break;
                    }
                    RenderEvent::Error { code, message, .. } => panic!("ACP {code}: {message}"),
                    _ => {}
                }
            }
        })
        .await
        .expect("the hello turn completes");
        assert_eq!(approvals, 1);
        let receipt = responder.take_result().expect("hello published its result");
        let receipt: Value = serde_json::from_str(receipt.as_str().unwrap()).unwrap();
        println!("Actual CLI hello receipt (granted={grant}): {receipt}");
        assert_eq!(receipt["ok"], json!(grant), "{receipt}");
        if grant {
            assert_eq!(receipt["data"]["command_status"], "succeeded", "{receipt}");
            assert_eq!(receipt["data"]["run_outcome"]["exit_code"], 0, "{receipt}");
            assert_eq!(receipt["tool_name"], "wait_command", "{receipt}");
            assert!(
                receipt["data"]["run_outcome"]["handle_id"]
                    .as_str()
                    .is_some_and(|id| !id.is_empty()),
                "{receipt}"
            );
            assert!(
                receipt["rendered_result"]
                    .as_str()
                    .unwrap()
                    .lines()
                    .any(|line| line == "hello from burin run-program"),
                "{receipt}"
            );
        } else {
            assert_eq!(receipt["denial"]["gate"], "host_rejected", "{receipt}");
            assert!(receipt["executor"].is_null(), "{receipt}");
            assert!(receipt["data"].is_null(), "{receipt}");
        }
        client.finish();
    }
}
