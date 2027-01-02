use std::time::Duration;

burin_tui_engine::process_guardian_test_fixture!();

use burin_tui_app::core::{
    apply_action, run_core_with_mode, Action, App, AppHostConfig, AppInput, BackgroundUpdate,
};
use burin_tui_engine::{
    bring_up, inherited_session_environment, AcpClientTransport, BringUpConfig, ChannelTransport,
    EngineConfig, StartupSessionRequest, Transport,
};
use burin_tui_host::BurinHostResponder;
use burin_tui_input::KeyMap;
use burin_tui_render::{permission_grant_option_id, permission_reject_option_id};
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::json;

#[tokio::test]
async fn a_program_without_trailing_prompt_runs_and_keeps_the_approval_choice() {
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_EVAL_ENV_FILE",
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "HARN_PROVIDERS_CONFIG",
        "HARN_HOST_PROVIDERS_CONFIG",
    ]);
    env.remove("HARN_PROVIDERS_CONFIG");
    env.set(
        "HARN_HOST_PROVIDERS_CONFIG",
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../Sources/BurinCore/Resources/providers.toml"),
    );
    for grant in [false, true] {
        let project = tempfile::tempdir().unwrap();
        let root = project.path().canonicalize().unwrap();
        let home = root.join("home");
        env.set("BURIN_HOME", &home);
        env.set("BURIN_SKIP_KEYCHAIN", "1");
        env.set("HARN_PROJECT_ROOT", &root);
        env.set("HARN_STATE_DIR", root.join(".harn"));
        env.set("HARN_LLM_PROVIDER", "local");
        env.set("HARN_LLM_MODEL", "program-without-inference");
        let empty_env = root.join("empty.env");
        std::fs::write(&empty_env, "").unwrap();
        env.set("BURIN_EVAL_ENV_FILE", empty_env);
        burin_tui_engine::declare_sandbox_profile_for_host(&home);
        let source = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/run_program_empty_prompt.harn");
        let entry = root.join("chosen program.harn");
        std::fs::copy(source, &entry).unwrap();

        let (transport, mut main_requests) = ChannelTransport::for_test();
        let mut app = App::new_with_host_config(root.to_str().unwrap(), AppHostConfig::fixed());
        app.host_session_controls.set_selected_model_policy(
            "local",
            "program-without-inference",
            128_000,
            None,
            None,
        );
        app.composer
            .insert_str(&format!("/run \"{}\"", entry.display()));
        apply_action(&mut app, &transport, Action::Submit).unwrap();
        assert!(
            app.composer.is_empty(),
            "the actual composer command was consumed"
        );
        let mut updates = app.background_rx.take().unwrap();
        let mut approvals = 0;
        let terminal = tokio::time::timeout(Duration::from_secs(60), async {
            loop {
                let update = updates
                    .recv()
                    .await
                    .expect("program worker reports a terminal outcome");
                match update {
                    update @ BackgroundUpdate::ApprovalRequested { .. } => {
                        approvals += 1;
                        app.apply_background_update(update);
                        let pending = app
                            .approval
                            .as_ref()
                            .expect("the normal approval modal opened");
                        assert_eq!(pending.request.tool_name, "write_marker");
                        let option = if grant {
                            permission_grant_option_id(&pending.request)
                        } else {
                            permission_reject_option_id(&pending.request)
                        }
                        .expect("the requested one-shot approval choice is available");
                        let key = pending
                            .request
                            .options
                            .iter()
                            .find(|candidate| candidate.id == option)
                            .and_then(|candidate| candidate.accelerator)
                            .expect("the choice has its normal keyboard shortcut");
                        apply_action(&mut app, &transport, Action::ApprovalAccelerator(key))
                            .unwrap();
                        assert!(
                            app.approval.is_none(),
                            "the keyboard choice answered the modal"
                        );
                    }
                    BackgroundUpdate::Notice(message) if message.starts_with("/run ") => {
                        break message
                    }
                    other => app.apply_background_update(other),
                }
            }
        })
        .await
        .expect("the no-prompt program reaches its terminal outcome");
        assert!(terminal.contains(" finished ("), "{terminal}");
        assert_eq!(
            approvals, 1,
            "the real program reached exactly one approval"
        );
        assert!(
            terminal.contains(if grant {
                "1/1 tool calls approved"
            } else {
                "0/1 tool calls approved"
            }),
            "{terminal}"
        );
        assert_eq!(
            std::fs::read_to_string(root.join("program-reached.txt")).unwrap(),
            "empty prompt reached the selected program"
        );
        let output = root.join("tool-ran.txt");
        let tool_result: serde_json::Value =
            serde_json::from_slice(&std::fs::read(root.join("tool-result.json")).unwrap()).unwrap();
        assert_eq!(tool_result["ok"], json!(grant), "{tool_result}");
        if grant {
            assert_eq!(
                std::fs::read_to_string(output).unwrap().trim(),
                "approved-program-ran"
            );
        } else {
            assert_eq!(tool_result["denial"]["gate"], json!("host_rejected"));
            assert!(
                !output.exists(),
                "refusal must keep the command from writing its marker"
            );
        }
        assert!(
            main_requests.try_recv().is_err(),
            "the program ran in its own engine"
        );
        println!("No-prompt /run proof: program reached, approvals={approvals}, granted={grant}, command marker={grant}");
    }

    assert_image_only_composer_reaches_the_program(&env, "openai").await;
    assert_empty_headless_prompt_reaches_the_program(&env).await;
}

async fn assert_image_only_composer_reaches_the_program(env: &EnvGuard, provider: &str) {
    let project = tempfile::tempdir().unwrap();
    let root = project.path().canonicalize().unwrap();
    let home = root.join("home");
    env.set("BURIN_HOME", &home);
    env.set("HARN_PROJECT_ROOT", &root);
    env.set("HARN_STATE_DIR", root.join(".harn"));
    // The selected model supports image input on its catalog route.
    // The deterministic program makes no model call and receives no credentials.
    env.set("HARN_LLM_PROVIDER", provider);
    env.set("HARN_LLM_MODEL", "gpt-6-luna");
    let empty_env = root.join("empty.env");
    std::fs::write(&empty_env, "").unwrap();
    env.set("BURIN_EVAL_ENV_FILE", empty_env);
    burin_tui_engine::declare_sandbox_profile_for_host(&home);
    let pipeline = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/image_only_prompt.harn");
    let mut transport = ChannelTransport::spawn_with_config(
        Some(pipeline.to_string_lossy().into_owned()),
        EngineConfig::default()
            .with_project_root(&root)
            .without_provider_credentials(),
    )
    .unwrap();
    let mut frames = transport.take_frames().unwrap();
    std::fs::write(root.join("shot.jpg"), b"foo").unwrap();
    if provider == "openai" {
        assert_eq!(
            transport.selected_model_image_support("openai:gpt-6-luna"),
            Some(true)
        );
        assert_eq!(
            transport
                .selected_model_image_support("fireworks:accounts/fireworks/models/gpt-oss-120b"),
            Some(false)
        );
        assert_eq!(
            transport.selected_model_image_support("openai:not-a-catalog-model"),
            Some(false)
        );
        assert_eq!(
            transport.selected_model_image_support("mlx:qwen3-8b"),
            Some(false),
            "legacy vision metadata alone must not admit images"
        );
        let mut text_only =
            App::new_with_host_config(root.to_str().unwrap(), AppHostConfig::fixed());
        text_only.host_session_controls.set_selected_model(
            "fireworks",
            "accounts/fireworks/models/gpt-oss-120b",
            128_000,
            None,
        );
        // A made-up key: the offer names only a provider the person can use.
        let keyed_env = root.join("keyed.env");
        std::fs::write(&keyed_env, "OPENAI_API_KEY=made-up\n").unwrap();
        env.set("BURIN_EVAL_ENV_FILE", &keyed_env);
        text_only.image_input_supported = transport
            .selected_model_image_support("fireworks:accounts/fireworks/models/gpt-oss-120b")
            .unwrap();
        text_only.composer.insert_str("/image shot.jpg");
        apply_action(&mut text_only, &transport, Action::Submit).unwrap();
        text_only.composer.insert_str("what is this?");
        apply_action(&mut text_only, &transport, Action::Submit).unwrap();
        assert_eq!(
            (
                text_only.composer.images().len(),
                text_only.composer.text().as_str()
            ),
            (1, "what is this?"),
            "nothing is sent, and the image and the words are kept"
        );
        let offer = text_only.notice_text().unwrap_or_default().to_string();
        assert!(
            offer.contains("Ctrl+P") && offer.contains("OpenAI"),
            "{offer}"
        );

        apply_action(&mut text_only, &transport, Action::SwitchToImageModel).unwrap();
        assert_eq!(
            text_only.host_session_controls.selected_model().provider,
            "openai"
        );
        assert!(text_only.image_input_supported);
        assert_eq!(text_only.composer.images().len(), 1);
        env.set("BURIN_EVAL_ENV_FILE", root.join("empty.env"));
    }
    let responder = std::sync::Arc::new(BurinHostResponder::new(&root));
    let session = bring_up(
        &transport,
        &mut frames,
        responder.as_ref(),
        root.to_str().unwrap(),
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::New,
            new_session_model: Some(format!("{provider}:gpt-6-luna")),
            set_mode: Some("code".into()),
            environment_policy: Some(inherited_session_environment()),
        },
    )
    .await
    .unwrap();
    assert!(
        session.image_input_supported,
        "the selected {provider} model accepts image input"
    );
    let mut app = App::new_with_host_config(root.to_str().unwrap(), AppHostConfig::fixed());
    app.host_session_controls = responder.session_controls();
    app.session_id = Some(session.session_id);
    app.image_input_supported = session.image_input_supported;
    app.composer.insert_str("/image shot.jpg");
    apply_action(&mut app, &transport, Action::Submit).unwrap();
    assert_eq!(
        app.composer.images().len(),
        1,
        "the actual image command attached the file"
    );
    let (input, mut keys) = tokio::sync::mpsc::unbounded_channel();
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
    .expect("image-only composer turn completes")
    .unwrap();
    let received: serde_json::Value = serde_json::from_slice(
        &std::fs::read(root.join("received-image.json")).expect("the image program fired"),
    )
    .unwrap();
    assert_eq!(
        received,
        json!([{ "type": "image", "base64": "Zm9v", "media_type": "image/jpeg" }])
    );
    assert!(
        app.composer.images().is_empty(),
        "submission consumed the attachment"
    );
    println!("Image-only composer proof: runtime admitted one image with unchanged bytes, no text or model call");
}

async fn assert_empty_headless_prompt_reaches_the_program(env: &EnvGuard) {
    let project = tempfile::tempdir().unwrap();
    let root = project.path().canonicalize().unwrap();
    let home = root.join("home");
    env.set("BURIN_HOME", &home);
    env.set("HARN_PROJECT_ROOT", &root);
    env.set("HARN_STATE_DIR", root.join(".harn"));
    env.set("HARN_LLM_PROVIDER", "local");
    env.set("HARN_LLM_MODEL", "program-without-inference");
    let empty_env = root.join("empty.env");
    std::fs::write(&empty_env, "").unwrap();
    env.set("BURIN_EVAL_ENV_FILE", empty_env);
    burin_tui_engine::declare_sandbox_profile_for_host(&home);
    let pipeline = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/headless_empty_prompt.harn");
    let result = tokio::task::spawn_blocking(move || {
        burin_tui_headless::engine_driver::run_pipeline_once(
            root.to_str().unwrap(),
            pipeline.to_string_lossy().into_owned(),
            "",
            json!({}),
            None,
            Duration::from_secs(15),
            Duration::from_secs(30),
        )
    })
    .await
    .unwrap()
    .unwrap();
    assert_eq!(result, json!({"program_reached": true, "prompt": ""}));
    println!(
        "Headless proof: the owning pipeline runner accepted an empty task and reached its program"
    );
}
