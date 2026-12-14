use std::time::Duration;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_app::core::{
    apply_action, run_core_with_mode, Action, App, AppHostConfig, AppInput, BackgroundUpdate,
};
use burin_tui_engine::{
    bring_up, inherited_session_environment, BringUpConfig, ChannelTransport, EngineConfig,
    StartupSessionRequest, Transport,
};
use burin_tui_host::BurinHostResponder;
use burin_tui_input::KeyMap;
use burin_tui_state::Overlay;
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

async fn receive_request(stream: &mut tokio::net::TcpStream) -> Option<Value> {
    let mut bytes = Vec::new();
    let header_end = loop {
        let mut chunk = [0_u8; 4096];
        let count = stream.read(&mut chunk).await.unwrap();
        assert!(count > 0, "provider request ended before its headers");
        bytes.extend_from_slice(&chunk[..count]);
        if let Some(end) = bytes.windows(4).position(|part| part == b"\r\n\r\n") {
            break end + 4;
        }
    };
    let headers = std::str::from_utf8(&bytes[..header_end]).unwrap();
    if headers.starts_with("GET ") {
        return None;
    }
    assert!(
        headers.starts_with("POST /v1/chat/completions "),
        "{headers}"
    );
    let length: usize = headers
        .lines()
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse().unwrap())
        })
        .expect("provider request content length");
    while bytes.len() < header_end + length {
        let mut chunk = [0_u8; 4096];
        let count = stream.read(&mut chunk).await.unwrap();
        assert!(count > 0, "provider request ended before its body");
        bytes.extend_from_slice(&chunk[..count]);
    }
    Some(serde_json::from_slice(&bytes[header_end..header_end + length]).unwrap())
}

#[tokio::test]
async fn new_sessions_and_run_programs_use_the_picker_selection_without_exporting_it() {
    let listener = std::sync::Arc::new(TcpListener::bind("127.0.0.1:0").await.unwrap());
    for provider in ["local", "llamacpp"] {
        assert_selected_route(provider, listener.clone()).await;
    }
}

async fn assert_selected_route(provider: &str, listener: std::sync::Arc<TcpListener>) {
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_QC_MODEL",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_PROVIDERS_CONFIG",
        "HARN_HOST_PROVIDERS_CONFIG",
        "LOCAL_LLM_BASE_URL",
        "LLAMACPP_BASE_URL",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_SKIP_KEYCHAIN",
    ]);
    let project = tempfile::tempdir().unwrap();
    let root = project.path().canonicalize().unwrap();
    let project_root = root.to_str().unwrap();
    env.set("BURIN_HOME", root.join("home"));
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    burin_tui_engine::declare_sandbox_profile_for_host(&root.join("home"));
    env.set("HARN_PROJECT_ROOT", &root);
    env.set("HARN_STATE_DIR", root.join(".harn"));
    env.set("HARN_LLM_PROVIDER", "local");
    env.set("HARN_LLM_MODEL", "routing-ambient");
    let empty_env = root.join("empty.env");
    std::fs::write(&empty_env, "").unwrap();
    env.set("BURIN_EVAL_ENV_FILE", &empty_env);
    let catalog = burin_tui_util::paths::project_provider_catalog_path(&root);
    burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(&catalog, &json!({
        "providers": [{"id":provider, "display_name":"Local", "classification":"local", "auth":{"required":false,"env":[]}}],
        "models": [{"id":"routing-chosen", "name":"Chosen model", "provider":provider, "context_window":128000,"tier":"small"}],
        "aliases": [{"name":"chosen", "model_id":"routing-chosen", "provider":provider}]
    }).to_string());
    env.set("BURIN_PROVIDER_CATALOG_PATH", &catalog);

    let endpoint = format!("http://{}", listener.local_addr().unwrap());
    env.set("LOCAL_LLM_BASE_URL", &endpoint);
    env.set("LLAMACPP_BASE_URL", &endpoint);
    let providers = root.join("providers.toml");
    std::fs::write(
        &providers,
        format!("[providers.local]\nbase_url = \"{endpoint}\"\nauth_style = \"none\"\n[providers.llamacpp]\nbase_url = \"{endpoint}\"\nauth_style = \"none\"\n"),
    )
    .unwrap();
    env.set("HARN_PROVIDERS_CONFIG", &providers);
    env.set("HARN_HOST_PROVIDERS_CONFIG", &providers);
    let server = tokio::spawn(async move {
        let mut requests = Vec::new();
        while requests.len() < 4 {
            let (mut stream, _) = listener.accept().await.unwrap();
            let request = receive_request(&mut stream).await;
            let body = match &request {
                Some(request) => json!({
                    "id":"routing-proof", "object":"chat.completion", "model":request["model"],
                    "choices":[{"index":0,"message":{"role":"assistant","content":"route fired"},"finish_reason":"stop"}],
                    "usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}
                }),
                None => json!({
                    "object":"list", "data":[{"id":"routing-chosen","object":"model"}],
                    "default_generation_settings":{"n_ctx":128000}
                }),
            }.to_string();
            let response = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            stream.write_all(response.as_bytes()).await.unwrap();
            stream.shutdown().await.unwrap();
            if let Some(request) = request {
                requests.push(request);
            }
        }
        requests
    });
    let pipeline = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/selected_model_turn.harn");
    let mut transport = ChannelTransport::spawn_with_config(
        Some(pipeline.to_string_lossy().into_owned()),
        EngineConfig::default()
            .with_project_root(project_root)
            .without_provider_credentials(),
    )
    .unwrap();
    let mut frames = transport.take_frames().unwrap();
    let responder = std::sync::Arc::new(BurinHostResponder::new(&root));
    let mut app = App::new_with_host_config(project_root, AppHostConfig::fixed());
    app.host_session_controls = responder.session_controls();
    app.open_overlay(Overlay::ModelPicker);
    app.model_picker
        .as_mut()
        .expect("canonical fixture catalog opens the picker")
        .landing_mut()
        .set_query("chosen");
    apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
    assert_eq!(
        app.host_session_controls.selected_model().provider,
        provider
    );
    assert_eq!(
        app.host_session_controls.selected_model().model,
        "routing-chosen"
    );
    assert_eq!(std::env::var("HARN_LLM_MODEL").unwrap(), "routing-ambient");
    let session = bring_up(
        &transport,
        &mut frames,
        responder.as_ref(),
        project_root,
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::New,
            new_session_model: app.host_session_controls.selected_model().harn_selector(),
            set_mode: Some("code".into()),
            environment_policy: Some(inherited_session_environment()),
        },
    )
    .await
    .unwrap();
    app.session_id = Some(session.session_id);
    let (input, mut keys) = tokio::sync::mpsc::unbounded_channel();
    for character in "Check the selected route".chars() {
        input
            .send(AppInput::Key(KeyEvent::new(
                KeyCode::Char(character),
                KeyModifiers::NONE,
            )))
            .unwrap();
    }
    input
        .send(AppInput::Key(KeyEvent::new(
            KeyCode::Enter,
            KeyModifiers::NONE,
        )))
        .unwrap();
    drop(input);
    tokio::time::timeout(
        Duration::from_secs(60),
        run_core_with_mode(
            &mut app,
            &transport,
            &mut keys,
            &mut frames,
            &KeyMap::defaults(),
            responder,
            true,
            |_| Ok(()),
        ),
    )
    .await
    .expect("selected-model turn deadline")
    .unwrap();

    app.composer.insert_str(&format!(
        "/run \"{}\" Check the program route",
        pipeline.display()
    ));
    apply_action(&mut app, &transport, Action::Submit).unwrap();
    let mut updates = app.background_rx.take().unwrap();
    tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            if let BackgroundUpdate::Notice(message) = updates.recv().await.unwrap() {
                if message.starts_with("/run ") {
                    assert!(message.contains(" finished ("), "{message}");
                    break;
                }
            }
        }
    })
    .await
    .expect("the canonical /run command completes its separate session");

    let requests = tokio::time::timeout(Duration::from_secs(5), server)
        .await
        .expect("main and /run session and actor provider requests fired")
        .unwrap();
    assert_eq!(requests.len(), 4);
    assert!(
        requests
            .iter()
            .all(|request| request["model"] == "routing-chosen"),
        "{requests:?}"
    );
    for calls in requests.as_chunks::<2>().0 {
        assert!(calls[0]["messages"]
            .to_string()
            .contains("session routing probe"));
        assert!(calls[1]["messages"]
            .to_string()
            .contains("actor routing probe"));
    }
    assert_eq!(std::env::var("HARN_LLM_MODEL").unwrap(), "routing-ambient");
    assert_eq!(std::env::var("HARN_LLM_PROVIDER").unwrap(), "local");
    println!("Routing proof: four main and /run provider requests used routing-chosen; ambient routing-ambient stayed unchanged.");
}
