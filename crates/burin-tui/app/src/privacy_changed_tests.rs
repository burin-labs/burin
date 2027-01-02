//! Drive the production outer loop with a real engine and a stand-in provider
//! while the saved privacy setting changes, as the Mac app would change it.

use super::*;
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use std::path::Path;
use tokio::io::{AsyncBufReadExt, BufReader};

const WHY: &str = "Burin stopped this reply because your privacy settings changed.";

const REACHED: &str = "tightened to stopped and restarted";

/// Asks the model, waits, and asks again, like a reply with two steps.
const TWO_REQUESTS: &str = r#"
fn ask(harness: Harness) {
  return try {
    harness.llm.call("privacy probe", nil, {
      provider: "groq", model: "llama-3.3-70b-versatile",
      max_tokens: 16, retries: 0, stream: false,
    },)
    "allowed"
  } catch (error) {
    to_string(error)
  }
}

fn main(harness: Harness) {
  const first = ask(harness)
  harness.clock.sleep_ms(4000)
  const second = ask(harness)
  harness.runtime.emit_response({text: first + " / " + second})
}
"#;

/// Harn reads its provider list once per process.
#[test]
fn an_open_chat_follows_the_privacy_setting() {
    const ALONE: &str = "BURIN_TEST_PRIVACY_CHANGED_ALONE";
    if std::env::var_os(ALONE).is_some() {
        return tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .unwrap()
            .block_on(tighten_and_loosen());
    }
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "privacy_changed_tests::an_open_chat_follows_the_privacy_setting",
            "--nocapture",
        ])
        .env(ALONE, "1")
        .output()
        .unwrap();
    let (said, failed) = (
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
    );
    assert!(output.status.success(), "{said}\n{failed}");
    assert!(said.contains(REACHED), "{said}\n{failed}");
    println!("{said}");
}

async fn tighten_and_loosen() {
    let root = tempfile::tempdir().unwrap();
    let root = root.path().canonicalize().unwrap();
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_TESTING",
        "BURIN_WORKSPACE_TRUST_PATH",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_CODE_INDEX_SESSION_WARM",
        "HARN_STATE_DIR",
        "HARN_HOST_PROVIDERS_CONFIG",
        "HARN_INFERENCE_BOUNDARY_JSON",
        "HARN_LLM_CALLS_DISABLED",
        "GROQ_API_KEY",
        "GROQ_BASE_URL",
    ]);
    let (home, project) = (root.join("home"), root.join("project"));
    std::fs::create_dir(&home).unwrap();
    std::fs::create_dir(&project).unwrap();
    let receipt = root.join("requests.json");
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Tests/Fixtures/privacy-model-server.py");
    let mut server = tokio::process::Command::new(if cfg!(windows) { "python" } else { "python3" })
        .arg(fixture)
        .arg(&receipt)
        .arg(std::process::id().to_string())
        .stdout(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let mut endpoint = String::new();
    BufReader::new(server.stdout.take().unwrap())
        .read_line(&mut endpoint)
        .await
        .unwrap();
    let endpoint = endpoint.trim();
    assert!(endpoint.starts_with("http://127.0.0.1:"));
    let requests = || {
        serde_json::from_slice::<Vec<String>>(&std::fs::read(&receipt).unwrap())
            .map_or(0, |requests| requests.len())
    };
    let save = |reach: &str| {
        let privacy = serde_json::json!({"inferenceReach": reach, "allowTrainingDiscounts": false});
        let config = serde_json::json!({ "privacy": privacy }).to_string();
        std::fs::write(home.join("new.json"), config).unwrap();
        std::fs::rename(home.join("new.json"), home.join("config.json")).unwrap();
    };
    save("anyHosted");
    let providers = root.join("providers.toml");
    std::fs::write(
        &providers,
        format!("[providers.groq]\nbase_url = \"{endpoint}/v1\"\nauth_style = \"none\"\n"),
    )
    .unwrap();
    std::fs::write(root.join("empty.env"), "").unwrap();
    let pipeline = root.join("two-requests.harn");
    std::fs::write(&pipeline, TWO_REQUESTS).unwrap();
    env.set("BURIN_HOME", &home);
    env.set("BURIN_TESTING", "1");
    env.set("BURIN_WORKSPACE_TRUST_PATH", root.join("trust.json"));
    env.set("BURIN_EVAL_ENV_FILE", root.join("empty.env"));
    env.set("BURIN_CODE_INDEX_SESSION_WARM", "0");
    env.set("HARN_STATE_DIR", root.join("state"));
    env.set("HARN_HOST_PROVIDERS_CONFIG", &providers);
    env.set("GROQ_API_KEY", "synthetic-privacy-probe");
    env.set("GROQ_BASE_URL", format!("{endpoint}/v1"));

    let project_text = project.to_string_lossy().into_owned();
    let transport_config = TransportStartupConfig {
        llm_mock: burin_tui_engine::llm_mock::Mode::Off,
        acp: None,
        pipeline: Some(pipeline.to_string_lossy().into_owned()),
        budget: BudgetConfig::default(),
        project_root: project_text.clone(),
    };
    let responder = BurinHostResponder::new(&project);
    responder
        .session_controls()
        .set_selected_model("groq", "llama-3.3-70b-versatile", None, None);
    let live_session = start_live_harn_session(
        &transport_config,
        &responder,
        &project_text,
        StartupSessionRequest::New,
    )
    .await
    .unwrap();
    let startup = InteractiveStartup {
        resume_arguments: vec![project_text.clone()],
        offers_folder_consent: false,
        offline_demo: None,
        first_use_warm_allowed: false,
        local_model_notice: None,
        model_suggestion: None,
        grounding: StartupGrounding::default(),
        spend_limits: SpendLimits::default(),
        spend_ceiling_source: Default::default(),
        color_profile: burin_tui_render::ColorProfile::TrueColor,
        mouse_capture: false,
        mouse_available: false,
        continue_notice: None,
        runtime_stderr_degraded: None,
        first_run_hosted_credential: false,
        first_run_asks_destination: false,
        awaits_folder_keys: false,
    };
    let (key_tx, key_rx) = mpsc::unbounded_channel();
    let key = |code, modifiers| {
        key_tx
            .send(AppInput::Key(KeyEvent::new(code, modifiers)))
            .unwrap();
    };
    let enter = |text: &str| {
        for c in text.chars() {
            key(KeyCode::Char(c), KeyModifiers::NONE);
        }
        key(KeyCode::Enter, KeyModifiers::NONE);
    };
    let mut steps: Vec<(&str, std::time::Instant)> = Vec::new();
    let mut told = false;
    let mut last = String::new();
    let result = tokio::time::timeout(
        Duration::from_secs(60),
        run_ui_with_input(
            transport_config,
            live_session,
            responder,
            startup,
            key_rx,
            Arc::new(AtomicBool::new(false)),
            |app| {
                told |= app.notice_text() == Some(WHY);
                last = format!(
                    "notice {:?}, box {:?}, queued {}, in flight {}, card {}, chat {:?}",
                    app.notice_text(),
                    app.composer.text(),
                    app.queued_prompts.len(),
                    app.turn_in_flight(),
                    app.approval.is_some(),
                    app.timeline
                        .messages()
                        .map(|message| &message.text)
                        .collect::<Vec<_>>(),
                );
                let next = match steps.len() {
                    0 => {
                        key(KeyCode::Esc, KeyModifiers::NONE);
                        enter("first");
                        "the first message is typed"
                    }
                    1 if requests() == 1 => {
                        enter("second");
                        "the reply asked once"
                    }
                    2 if !app.pending_steering.is_empty() => {
                        save("localOnly");
                        "the limit is tightened in the middle of the reply"
                    }
                    3 if told => {
                        assert_eq!(requests(), 1, "no request under the old limit");
                        assert_eq!(app.composer.text(), "second");
                        save("anyHosted");
                        key(KeyCode::Enter, KeyModifiers::NONE);
                        "the waiting message is back and sent again"
                    }
                    4 if requests() == 3 && !app.turn_in_flight() => {
                        key(KeyCode::Char('c'), KeyModifiers::CONTROL);
                        key(KeyCode::Char('c'), KeyModifiers::CONTROL);
                        "it went out under the looser limit"
                    }
                    _ => return Ok(()),
                };
                steps.push((next, std::time::Instant::now()));
                Ok(())
            },
        ),
    )
    .await;
    let reached: Vec<_> = steps.iter().map(|(step, _)| *step).collect();
    assert!(
        result.is_ok(),
        "stuck after {reached:?}, {} requests, {last}",
        requests()
    );
    result.unwrap().expect("run UI");
    assert_eq!(reached.len(), 5, "{reached:?}");
    assert!(told, "the person is told why the reply ended");
    println!("{REACHED}: {:?}", steps[3].1.duration_since(steps[2].1));
    server.kill().await.unwrap();
}
