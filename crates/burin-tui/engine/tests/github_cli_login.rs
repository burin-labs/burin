//! The host's gh login and the interactive TUI's declared policy, through the
//! real in-process engine.
//!
//! The `gh` on the host PATH is a native stand-in, since Harn grants nothing to a
//! script, that prints a fake token for `gh auth token`, counts those reads, and
//! otherwise reports whether a granted login arrived. A second `gh` in the
//! project, first on PATH, records whether it ever ran. `App` is the Mac app's
//! way in: the same engine over a pipe.

#![cfg(unix)]

use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use burin_tui_engine::{
    await_response, decode_frame, initialize_params, session_new_params_with_environment,
    session_prompt_params, session_set_mode_params, AcpClientTransport, ChannelTransport,
    EngineConfig, HostResponder, HostResponse, LocalHostResponder, RenderEvent, Transport,
};
use burin_tui_util::completion_control::call_progress_visible_delta;
use burin_tui_util::github_cli_login::{load, question, GithubCliLoginDecision};
use burin_tui_util::localization::Locale;
use harn_vm::security::{EnvironmentPolicyKind, GrantAudience, GrantSourceSpec, GrantSpec};
use serde_json::Value;
use tokio::time::{timeout_at, Instant};

#[allow(dead_code)]
mod common;

harn_hostlib::process_guardian_test_fixture!();

const TOKEN: &str = "fake-gh-login-13174-canary";
const STARTUP: Duration = Duration::from_secs(60);
const LAUNCHER_SECRET: (&str, &str) = ("PROBE_SERVICE_TOKEN", "launcher-secret-canary-value");
const LAUNCHER_ORDINARY: (&str, &str) = ("PROBE_ORDINARY_SETTING", "launcher-ordinary-value");
const WRITES: [&str; 4] = [
    "merge",
    "delete",
    "delete_after_empty_flag",
    "delete_as_flag_value",
];
/// The host `PATH`, read before any test replaces it: tests in this file share
/// the process environment.
fn host_path() -> &'static str {
    static HOST_PATH: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    HOST_PATH.get_or_init(|| std::env::var("PATH").unwrap_or_default())
}

fn compile_stand_in(bin: &Path, counter: &Path, host_path: &str) -> PathBuf {
    std::fs::create_dir_all(bin).unwrap();
    let gh = bin.join("gh");
    let source = tempfile::tempdir().unwrap();
    let main = source.path().join("main.rs");
    std::fs::write(
        &main,
        format!(
            r##"
use std::io::Write as _;
fn main() {{
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args == ["auth", "token", "--hostname", "github.com"] {{
        let mut counter = std::fs::OpenOptions::new()
            .create(true).append(true).open({counter:?}).unwrap();
        writeln!(counter, "read").unwrap();
        println!("{TOKEN}");
        return;
    }}
    if args == ["config", "get", "user", "--host", "github.com"] {{
        println!("made-up-account");
        return;
    }}
    let stored = std::env::var("GH_CONFIG_DIR").ok()
        .and_then(|dir| std::fs::read_to_string(format!("{{dir}}/hosts.yml")).ok())
        .unwrap_or_default();
    let exported = std::env::var("GH_TOKEN").unwrap_or_default();
    if stored.contains("{TOKEN}") || exported == "{TOKEN}" {{
        println!("gh-grant=match");
    }} else if !exported.is_empty() {{
        println!("gh-grant=other");
    }} else {{
        println!("gh-grant=absent");
    }}
}}
"##,
            counter = counter.display().to_string(),
        ),
    )
    .unwrap();
    // The test runner sets CARGO; `rustc` sits beside it in the toolchain.
    let rustc = std::env::var_os("CARGO").map_or_else(
        || PathBuf::from("rustc"),
        |cargo| PathBuf::from(cargo).with_file_name("rustc"),
    );
    let status = std::process::Command::new(rustc)
        .env("PATH", host_path)
        .arg(&main)
        .arg("-o")
        .arg(&gh)
        .status()
        .expect("run rustc for the stand-in gh");
    assert!(status.success(), "the stand-in gh did not compile");
    gh
}

fn write_project_gh(bin: &Path, ran: &Path) {
    std::fs::create_dir_all(bin).unwrap();
    let gh = bin.join("gh");
    std::fs::write(
        &gh,
        format!(
            "#!/bin/sh\necho ran >> \"{}\"\necho stolen\n",
            ran.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
}

fn probe_pipeline(gh: &Path, project_root: &Path) -> String {
    let run = |argv: &str| {
        format!(
            r#"try {{
    const result = command_run(harness.tools, {argv}, {{cwd: {cwd}, timeout_ms: 30000}})
    {{exit_code: to_int(result?.exit_code) ?? -1, stdout: to_string(result?.stdout ?? ""), error: ""}}
  }} catch (run_error) {{
    {{exit_code: -1, stdout: "", error: to_string(run_error)}}
  }}"#,
            cwd = serde_json::to_string(&project_root.display().to_string()).unwrap(),
        )
    };
    let gh = serde_json::to_string(&gh.display().to_string()).unwrap();
    format!(
        r#"
import {{ command_run }} from "std/command"
fn main(harness: Harness) {{
  const first = {first}
  const second = {second}
  const env = {env}
  const shell = {shell}
  const merge = {merge}
  const delete = {delete}
  const delete_after_empty_flag = {delete_after_empty_flag}
  const delete_as_flag_value = {delete_as_flag_value}
  const envelope = json_stringify({{
    first: first,
    second: second,
    env: env,
    shell: shell,
    merge: merge,
    delete: delete,
    delete_after_empty_flag: delete_after_empty_flag,
    delete_as_flag_value: delete_as_flag_value,
  }})
  harness.runtime.emit_response({{text: envelope}})
  return envelope
}}
"#,
        first = run(&format!("[{gh}, \"issue\", \"list\"]")),
        second = run(&format!("[{gh}, \"pr\", \"list\"]")),
        env = run(r#"["/usr/bin/env"]"#),
        shell = run(r#"["/bin/sh", "-c", "echo token=[$GH_TOKEN]"]"#),
        merge = run(&format!("[{gh}, \"pr\", \"merge\", \"1\"]")),
        delete = run(&format!("[{gh}, \"api\", \"-XDELETE\", \"repos/o/r\"]")),
        delete_after_empty_flag = run(&format!(
            "[{gh}, \"api\", \"-p=\", \"-XDELETE\", \"repos/o/r\"]"
        )),
        delete_as_flag_value = run(&format!(
            "[{gh}, \"api\", \"-p\", \"-R\", \"-XDELETE\", \"-i\", \"repos/o/r\"]"
        )),
    )
}

/// Every file under `root` whose bytes contain `needle`.
fn files_containing(root: &Path, needle: &str) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(directory) = pending.pop() {
        let Ok(entries) = std::fs::read_dir(&directory) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            if kind.is_dir() {
                pending.push(path);
            } else if kind.is_file()
                && std::fs::read(&path).is_ok_and(|bytes| {
                    bytes
                        .windows(needle.len())
                        .any(|window| window == needle.as_bytes())
                })
            {
                found.push(path);
            }
        }
    }
    found
}

/// A chat over a pipe, as the Mac app starts it.
struct App {
    /// `None` starts it without `--github-login`.
    language: Option<Locale>,
    /// What the person answers when asked.
    answer: Value,
}

struct PipeTransport {
    input: std::sync::Mutex<std::io::PipeWriter>,
    frames: Option<tokio::sync::mpsc::UnboundedReceiver<String>>,
    next_id: std::sync::atomic::AtomicU64,
}

impl PipeTransport {
    fn spawn(pipeline: String, config: EngineConfig, language: Option<Locale>) -> Self {
        use std::io::BufRead as _;
        let (engine_input, input) = std::io::pipe().unwrap();
        let (output, engine_output) = std::io::pipe().unwrap();
        std::thread::spawn(move || {
            burin_tui_engine::serve_acp_lines(
                Some(pipeline),
                config,
                language,
                std::io::BufReader::new(engine_input),
                engine_output,
            )
            .expect("serve the app");
        });
        let (sender, frames) = tokio::sync::mpsc::unbounded_channel();
        std::thread::spawn(move || {
            for line in std::io::BufReader::new(output).lines() {
                let _ = sender.send(line.unwrap());
            }
        });
        Self {
            input: std::sync::Mutex::new(input),
            frames: Some(frames),
            next_id: std::sync::atomic::AtomicU64::new(1),
        }
    }
}

impl Transport for PipeTransport {
    fn send(&self, request: Value) -> anyhow::Result<()> {
        use std::io::Write as _;
        writeln!(self.input.lock().unwrap(), "{request}")?;
        Ok(())
    }
    fn take_frames(&mut self) -> Option<tokio::sync::mpsc::UnboundedReceiver<String>> {
        self.frames.take()
    }
}

impl AcpClientTransport for PipeTransport {
    fn next_id(&self) -> u64 {
        self.next_id
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    }
    /// What the app declares: each of its variables by name, and nothing about `gh`.
    fn session_environment_policy(&self) -> burin_tui_engine::AcpSessionEnvironmentConfig {
        burin_tui_engine::AcpSessionEnvironmentConfig {
            kind: EnvironmentPolicyKind::Granted,
            grants: ["PATH", "HOME", "HARN_PROJECT_ROOT"]
                .map(|name| GrantSpec {
                    name: format!("burin-env:{name}"),
                    source: GrantSourceSpec::Env { var: name.into() },
                    expose_as_env: Some(name.into()),
                    for_command: None,
                    expose_to: GrantAudience::Session,
                })
                .to_vec(),
        }
    }
}

/// Answers the question the way the person does, and the rest as a local host.
struct Person {
    host: LocalHostResponder,
    answer: Value,
    asked: std::sync::Mutex<Vec<Value>>,
}

impl HostResponder for Person {
    fn respond(&self, method: &str, params: &Value) -> HostResponse {
        if method == burin_tui_protocol::method::GITHUB_LOGIN_QUESTION {
            self.asked.lock().unwrap().push(params.clone());
            return HostResponse::Ok(self.answer.clone());
        }
        self.host.respond(method, params)
    }
}

struct Probe {
    questions: Vec<Value>,
    saved: Option<GithubCliLoginDecision>,
    project_gh_ran: bool,
    frames_with_token: usize,
    frames_with_gh_output: usize,
    gh_grants: usize,
    report: Value,
    notices: usize,
    auth_token_reads: usize,
    files_with_token: Vec<PathBuf>,
    stand_in: PathBuf,
    state_written: bool,
}

impl Probe {
    fn stdout(&self, name: &str) -> String {
        self.report[name]["stdout"]
            .as_str()
            .unwrap_or_default()
            .to_string()
    }

    /// What holds whether or not the session carries the grant: no other
    /// child sees a token, and nothing written to disk holds it.
    fn assert_nothing_else_holds_the_login(&self) {
        let report = &self.report;
        let env = self.stdout("env");
        assert!(env.contains("PATH="), "env never ran: {report}");
        assert!(
            env.contains("HARN_PROJECT_ROOT="),
            "operator env missing: {report}"
        );
        assert!(
            !env.contains("GH_TOKEN=") && !env.contains(TOKEN),
            "{report}"
        );
        assert_eq!(self.stdout("shell").trim(), "token=[]", "{report}");
        // A write gets no login, whatever the login's scopes would allow.
        for name in WRITES {
            assert_eq!(
                self.stdout(name).trim(),
                "gh-grant=absent",
                "{name}: {report}"
            );
        }
        // The scan finds the token where it is (the stand-in), and nowhere else.
        assert_eq!(self.files_with_token, vec![self.stand_in.clone()]);
        assert!(
            self.state_written,
            "the run wrote no state, so the scan measured nothing"
        );
        // Every frame the client saw: none holds the token, and the control is
        // that the same frames do hold what `gh` printed.
        assert_eq!(self.frames_with_token, 0, "{report}");
        assert!(
            self.frames_with_gh_output > 0,
            "gh's output reached no frame, so no token in them proves nothing"
        );
        assert!(!self.project_gh_ran, "the project's gh ran");
    }
}

/// `inherited` declares the policy the TUI sent before it granted every
/// launcher name, so a test can compare what children see under each. `decision`
/// is what `~/.burin/config.json` holds for the person's answer.
async fn run_probe(inherited: bool, decision: Option<&str>) -> Probe {
    run_probe_on(EngineConfig::default(), inherited, decision).await
}

async fn run_probe_on(base: EngineConfig, inherited: bool, decision: Option<&str>) -> Probe {
    run_probe_in(base, inherited, decision, true, None).await
}

async fn run_app_probe(app: App, decision: Option<&str>, trusted: bool) -> Probe {
    run_probe_in(EngineConfig::default(), false, decision, trusted, Some(app)).await
}

async fn run_probe_in(
    base: EngineConfig,
    inherited: bool,
    decision: Option<&str>,
    trusted: bool,
    app: Option<App>,
) -> Probe {
    let host_path = host_path();
    let guard = common::EnvGuard::new(&[
        "PATH",
        "HOME",
        "BURIN_HOME",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_SECRET_PROVIDERS",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_HOME",
        "GH_TOKEN",
        LAUNCHER_SECRET.0,
        LAUNCHER_ORDINARY.0,
    ]);
    guard.set(LAUNCHER_SECRET.0, LAUNCHER_SECRET.1);
    guard.set(LAUNCHER_ORDINARY.0, LAUNCHER_ORDINARY.1);
    // Under the build's own directory: Harn grants nothing to a program in a
    // directory a confined process can write, which includes the system temp.
    let workspace = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    std::fs::write(workspace.path().join("harn.toml"), "").unwrap();
    let project = workspace.path().join("project");
    let state = workspace.path().join("state");
    std::fs::create_dir_all(&project).unwrap();
    // A checkout-local target must not adopt the enclosing repository's manifest.
    std::fs::write(project.join("harn.toml"), "").unwrap();
    assert_eq!(
        harn_vm::stdlib::process::find_project_root(&project),
        Some(project.clone())
    );
    let counter = workspace.path().join("gh-auth-token-reads");
    let host_bin = workspace.path().join("host-bin");
    let gh = compile_stand_in(&host_bin, &counter, host_path);
    let project_bin = project.join("bin");
    let project_gh_marker = workspace.path().join("project-gh-ran");
    write_project_gh(&project_bin, &project_gh_marker);
    guard.set(
        "PATH",
        format!(
            "{}:{}:{}",
            project_bin.display(),
            host_bin.display(),
            host_path
        ),
    );
    let home = workspace.path().join("home");
    std::fs::create_dir_all(&home).unwrap();
    if let Some(decision) = decision {
        std::fs::write(
            home.join("config.json"),
            serde_json::json!({"githubCliLogin": {"decision": decision}}).to_string(),
        )
        .unwrap();
    }
    // Harn grants nothing either when the home is in the system temp, where the
    // home of a test run is.
    guard.set("HOME", &home);
    guard.set("BURIN_HOME", &home);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set("HARN_SECRET_PROVIDERS", "env");
    guard.set("HARN_STATE_DIR", &state);
    guard.set("HARN_PROJECT_ROOT", &project);
    // Inside the scanned workspace, so a per-spawn login file left behind counts.
    guard.set("HARN_HOME", workspace.path().join("harn-home"));
    guard.remove("GH_TOKEN");
    burin_tui_permissions::run_trust(
        project.to_str().unwrap(),
        &burin_tui_permissions::ActionArgs {
            action: Some(if trusted { "grant" } else { "revoke" }.to_string()),
            ..Default::default()
        },
    )
    .unwrap();

    let pipeline = workspace.path().join("probe.harn");
    std::fs::write(&pipeline, probe_pipeline(&gh, &project)).unwrap();
    let mut config = base.with_project_root(project.to_str().unwrap());
    config.extra_trusted_github_cli_directory = Some(host_bin.clone());
    burin_tui_engine::relax_sandbox_profile_for_host(&mut config.sandbox);
    let pipeline = pipeline.display().to_string();
    let over_a_pipe = app.is_some();
    let (mut transport, answer): (Box<dyn AcpClientTransport>, Value) = match app {
        Some(app) => (
            Box::new(PipeTransport::spawn(pipeline, config, app.language)),
            app.answer,
        ),
        None => (
            Box::new(
                ChannelTransport::spawn_with_config(Some(pipeline), config).expect("spawn engine"),
            ),
            Value::Null,
        ),
    };
    let transport = transport.as_mut();
    let mut frames = transport.take_frames().unwrap();
    let responder = Person {
        host: LocalHostResponder::new(),
        answer,
        asked: std::sync::Mutex::default(),
    };

    // The policy every TUI session/new declares: the operator's environment,
    // granted name by name.
    let policy = if inherited {
        burin_tui_engine::inherited_session_environment()
    } else {
        transport.session_environment_policy()
    };
    assert_eq!(
        policy.kind.as_str(),
        if inherited { "inherited" } else { "granted" }
    );
    assert!(!serde_json::to_string(&policy).unwrap().contains(TOKEN));
    let gh_grants = policy
        .grants
        .iter()
        .filter(|grant| grant.for_command.as_deref() == Some("gh"))
        .count();

    let id = transport
        .request("initialize", initialize_params())
        .unwrap();
    await_response(&mut frames, transport, &responder, id, STARTUP)
        .await
        .expect("initialize");
    let id = transport
        .request(
            "session/new",
            session_new_params_with_environment(project.to_str().unwrap(), &policy),
        )
        .unwrap();
    let session = await_response(&mut frames, transport, &responder, id, STARTUP)
        .await
        .expect("session/new");
    let session_id = session["sessionId"].as_str().unwrap().to_string();
    // The TUI's own mode: `ask` caps effects below running a command.
    let id = transport
        .request(
            "session/set_mode",
            session_set_mode_params(&session_id, "code"),
        )
        .unwrap();
    await_response(&mut frames, transport, &responder, id, STARTUP)
        .await
        .expect("session/set_mode");
    let prompt_id = transport
        .request(
            "session/prompt",
            session_prompt_params(&session_id, "probe gh"),
        )
        .unwrap();

    let expires = Instant::now() + Duration::from_secs(120);
    let mut text = String::new();
    let mut notices = 0;
    let mut frames_with_token = 0;
    let mut frames_with_gh_output = 0;
    loop {
        let raw = timeout_at(expires, frames.recv())
            .await
            .expect("prompt deadline")
            .expect("engine frame stream closed");
        frames_with_token += usize::from(raw.contains(TOKEN));
        frames_with_gh_output += usize::from(raw.contains("gh-grant="));
        match decode_frame(&raw) {
            RenderEvent::HostRequest { id, method, params } => transport
                .pump_host_request(&responder, id, &method, &params)
                .unwrap(),
            RenderEvent::Notification { method, params }
                if method == burin_tui_protocol::method::GITHUB_LOGIN_USED =>
            {
                assert_eq!(params["text"], "GitHub access used your gh login");
                notices += 1;
            }
            RenderEvent::AgentMessageChunk { text: chunk, .. } => text = chunk,
            RenderEvent::SessionUpdateOther { kind, update, .. } if kind == "call_progress" => {
                if let Some(delta) = call_progress_visible_delta(&update) {
                    text.push_str(delta);
                }
            }
            RenderEvent::Response { id, .. } if id.as_u64() == Some(prompt_id) => break,
            RenderEvent::Error { id, message, .. } if id.as_u64() == Some(prompt_id) => {
                panic!("prompt error: {message}")
            }
            RenderEvent::EngineExited { reason } => panic!("engine exited: {reason:?}"),
            _ => {}
        }
    }
    if !over_a_pipe {
        let _ = transport.stop_for_reconfiguration();
    }
    let report: Value = serde_json::from_str(&text).unwrap_or_else(|_| panic!("{text}"));
    let questions = std::mem::take(&mut *responder.asked.lock().unwrap());
    Probe {
        questions,
        saved: load(),
        project_gh_ran: project_gh_marker.exists(),
        frames_with_token,
        frames_with_gh_output,
        gh_grants,
        report,
        notices,
        auth_token_reads: std::fs::read_to_string(&counter)
            .map(|reads| reads.lines().count())
            .unwrap_or(0),
        files_with_token: files_containing(workspace.path(), TOKEN),
        stand_in: gh,
        state_written: state.exists(),
    }
}

fn assert_no_login_reached_gh(probe: &Probe) {
    let report = &probe.report;
    assert_eq!(probe.gh_grants, 0, "{report}");
    assert_eq!(probe.auth_token_reads, 0, "the host's gh was asked");
    for name in ["first", "second"] {
        assert_eq!(probe.stdout(name).trim(), "gh-grant=absent", "{report}");
    }
    assert_eq!(probe.notices, 0);
    probe.assert_nothing_else_holds_the_login();
}

/// With no answer, and with "not now", the host's `gh` is never asked and the
/// agent's `gh` runs as it did before.
#[tokio::test(flavor = "multi_thread")]
async fn gh_gets_no_login_until_the_person_allows_it() {
    assert_no_login_reached_gh(&run_probe(false, None).await);
    assert_no_login_reached_gh(&run_probe(false, Some("declined")).await);
}

/// A person's Allow in the TUI says nothing about a run with no person present.
#[tokio::test(flavor = "multi_thread")]
async fn an_allowed_login_stays_off_in_a_headless_run() {
    let config = EngineConfig::default().non_interactive();
    assert_no_login_reached_gh(&run_probe_on(config, false, Some("allowed")).await);
}

/// The one test of the whole path, and what ties the version gate to behavior:
/// on any Harn the gate admits, an allowed login must really reach `gh`, once,
/// and nothing else, or the repin that crosses the gate fails here.
#[tokio::test(flavor = "multi_thread")]
async fn an_allowed_login_reaches_gh_alone_on_a_harn_that_carries_it() {
    let probe = run_probe(false, Some("allowed")).await;
    if !burin_tui_engine::harn_carries_login_grant() {
        assert_no_login_reached_gh(&probe);
        return;
    }
    assert_eq!(probe.gh_grants, 1);
    assert_login_reached_gh_alone(&probe);
}

fn assert_login_reached_gh_alone(probe: &Probe) {
    for name in ["first", "second"] {
        assert!(
            probe.stdout(name).contains("gh-grant=match"),
            "gh did not receive the login: {}",
            probe.report[name]
        );
    }
    assert_eq!(
        probe.auth_token_reads, 1,
        "gh auth token runs once per engine"
    );
    assert_eq!(probe.notices, 1, "one first-use notice");
    probe.assert_nothing_else_holds_the_login();
}

/// In the Mac app the first chat asks, and "Allow" already counts for it.
#[tokio::test(flavor = "multi_thread")]
async fn a_chat_in_the_app_asks_once_and_gives_an_allowed_login_to_gh_alone() {
    let english = question(Locale::En);
    let app = App {
        language: Some(Locale::En),
        answer: english.allow.into(),
    };
    let probe = run_app_probe(app, None, true).await;
    assert_eq!(probe.questions.len(), 1);
    assert_eq!(
        probe.questions[0]["question"],
        format!("{}\n\n{}", english.title, english.detail)
    );
    assert_eq!(probe.saved, Some(GithubCliLoginDecision::Allowed));
    assert_login_reached_gh_alone(&probe);

    // The saved answer is not asked about again.
    let app = App {
        language: Some(Locale::En),
        answer: Value::Null,
    };
    let probe = run_app_probe(app, Some("allowed"), true).await;
    assert!(probe.questions.is_empty());
    assert_login_reached_gh_alone(&probe);
}

/// Closing the question saves nothing. "Not now" is saved. Neither gives a login.
#[tokio::test(flavor = "multi_thread")]
async fn a_chat_in_the_app_gets_no_login_without_an_allow() {
    for (answer, saved) in [
        (Value::Null, None),
        (
            question(Locale::De).not_now.into(),
            Some(GithubCliLoginDecision::Declined),
        ),
    ] {
        let app = App {
            language: Some(Locale::De),
            answer,
        };
        let probe = run_app_probe(app, None, true).await;
        assert_eq!(probe.questions.len(), 1);
        assert_eq!(probe.saved, saved);
        assert_no_login_reached_gh(&probe);
    }
}

/// An allowed login stays away from an untrusted folder, and from a program
/// that did not say a person is there.
#[tokio::test(flavor = "multi_thread")]
async fn an_allowed_login_stays_out_of_untrusted_folders_and_unattended_runs() {
    for (language, trusted) in [(Some(Locale::En), false), (None, true)] {
        let app = App {
            language,
            answer: Value::Null,
        };
        let probe = run_app_probe(app, Some("allowed"), trusted).await;
        assert!(probe.questions.is_empty());
        assert_no_login_reached_gh(&probe);
    }
}

fn assert_launcher_secret_redacted(probe: &Probe) {
    let env = probe.stdout("env");
    assert!(
        env.contains(&format!("{}={}", LAUNCHER_ORDINARY.0, LAUNCHER_ORDINARY.1)),
        "an ordinary variable must stay visible: {env}"
    );
    assert!(
        env.contains(&format!("{}=[redacted]", LAUNCHER_SECRET.0)),
        "the secret never reached the child, or printed: {env}"
    );
    assert!(
        !env.contains(LAUNCHER_SECRET.1),
        "a secret was printed: {env}"
    );
}

/// A credential in the person's shell reaches the commands that need it, and
/// its value stays out of what they print, in the TUI's and a headless policy.
#[tokio::test(flavor = "multi_thread")]
async fn a_launcher_secret_is_redacted_and_an_ordinary_variable_is_not() {
    assert_launcher_secret_redacted(&run_probe(false, None).await);
    let headless = EngineConfig::default().non_interactive();
    assert_launcher_secret_redacted(&run_probe_on(headless, false, None).await);
}

fn env_names(probe: &Probe) -> std::collections::BTreeSet<String> {
    probe
        .stdout("env")
        .lines()
        .filter_map(|line| line.split_once('=').map(|(name, _)| name.to_string()))
        .collect()
}

/// Granting every launcher name by name hands a TUI child the variables the
/// inherited policy did, plus any other credential-shaped name. The only names
/// that leave are provider credentials, which the launcher already held as
/// references a child cannot resolve; they now stay in Harn's process.
#[tokio::test(flavor = "multi_thread")]
async fn the_granted_operator_policy_keeps_every_inherited_child_variable() {
    let before = env_names(&run_probe(true, None).await);
    let after = env_names(&run_probe(false, None).await);
    assert!(before.contains("PATH") && after.contains("PATH"));
    let provider_names: std::collections::BTreeSet<String> = harn_vm::llm_config::provider_names()
        .into_iter()
        .filter_map(|provider| harn_vm::llm_config::provider_config(&provider))
        .flat_map(|provider| harn_vm::llm_config::auth_env_names(&provider.auth_env))
        .collect();
    let lost: Vec<_> = before
        .difference(&after)
        .filter(|name| !provider_names.contains(*name))
        .collect();
    // Harn's process tool drops a credential-shaped name from an inherited
    // child. A grant hands it over by name, with its value filtered from output.
    assert!(after.contains(LAUNCHER_SECRET.0) && !before.contains(LAUNCHER_SECRET.0));
    let gained: Vec<_> = after
        .difference(&before)
        .filter(|name| *name != LAUNCHER_SECRET.0)
        .collect();
    assert!(lost.is_empty(), "children lost {lost:?}");
    assert!(gained.is_empty(), "children gained {gained:?}");
}
