//! `/doctor` against one broken setup for each thing it tests.

use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_util::test_env::EnvGuard;
use serde_json::json;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::time::Duration;

const KEY: &str = "made-up-doctor-key";

/// A provider that repeats the key it was sent, as some real ones do.
/// `accepts` decides the status from the request.
fn stand_in_provider(accepts: fn(&str) -> bool) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").expect("stand-in provider");
    let address = format!("http://{}", listener.local_addr().expect("address"));
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            let mut buffer = [0_u8; 8192];
            let read = stream.read(&mut buffer).unwrap_or(0);
            let request = String::from_utf8_lossy(&buffer[..read]).into_owned();
            let status = if accepts(&request) {
                "200 OK"
            } else {
                "401 Unauthorized"
            };
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{request}",
                request.len()
            );
        }
    });
    address
}

/// The next result the sign-in worker posts.
fn posted(app: &mut App) -> String {
    let updates = app.background_rx.as_mut().expect("updates");
    for _ in 0..300 {
        match updates.try_recv() {
            Ok(BackgroundUpdate::Notice(message)) => return message,
            _ => std::thread::sleep(Duration::from_millis(50)),
        }
    }
    panic!("the sign-in check posted no result");
}

#[test]
fn doctor_tests_the_sign_in_and_never_shows_the_key() {
    let root = canonical_tempdir().expect("project");
    let guard = EnvGuard::new(&[
        "DEEPSEEK_API_KEY",
        "DEEPSEEK_BASE_URL",
        "OLLAMA_HOST",
        "BURIN_CREDENTIAL_STORE_PATH",
    ]);
    guard.set(
        "BURIN_CREDENTIAL_STORE_PATH",
        root.path().join("credentials.json"),
    );
    let refusing = stand_in_provider(|_| false);
    let closed = {
        let listener = TcpListener::bind("127.0.0.1:0").expect("unused port");
        format!("http://{}", listener.local_addr().expect("address"))
    };

    // Before anyone allows online models, only a local one is asked.
    guard.set("DEEPSEEK_API_KEY", KEY);
    guard.set("DEEPSEEK_BASE_URL", &refusing);
    guard.set("OLLAMA_HOST", stand_in_provider(|_| true));
    for (provider, model, expected) in [
        (
            "deepseek",
            "deepseek-chat",
            "your privacy setting blocks DeepSeek",
        ),
        ("ollama", "made-up-model", "Sign-in: checking"),
    ] {
        let mut app = App::new_with_project_root(root.path().to_string_lossy());
        app.settings_config_path = Some(root.path().join("config.json"));
        app.host_session_controls
            .set_selected_model(provider, model, None, None);
        let (transport, _requests) = ChannelTransport::for_test();
        let report = run_command(&mut app, &transport, "/doctor")
            .expect("doctor")
            .expect("report");
        assert!(report.contains(expected), "{report}");
        if provider == "ollama" {
            assert!(posted(&mut app).contains("answers."));
        }
    }

    // Harn admits no online provider at a changed address, so the stand-ins
    // are asked without the admission that `/doctor` runs first.
    for (key, address, expected) in [
        (Some(KEY), refusing.clone(), "refused your key (status 401)"),
        (
            Some(KEY),
            stand_in_provider(|request| request.contains(KEY)),
            "accepts your key",
        ),
        (
            Some(KEY),
            stand_in_provider(|_| true),
            "does not say whether your key works",
        ),
        (Some(KEY), closed, "could not reach"),
        (None, refusing, "Run /keys set deepseek"),
    ] {
        guard.remove("DEEPSEEK_API_KEY");
        if let Some(key) = key {
            guard.set("DEEPSEEK_API_KEY", key);
        }
        guard.set("DEEPSEEK_BASE_URL", address);
        let result = crate::commands::doctor::sign_in_result(
            &root.path().to_string_lossy(),
            "deepseek",
            "DeepSeek",
        );
        assert!(result.contains(expected), "{expected}: {result}");
        assert!(!result.contains(KEY));
    }
}

#[test]
fn doctor_tells_an_engine_that_answers_from_one_that_does_not() {
    let root = canonical_tempdir().expect("project");
    let mut app = App::new_with_project_root(root.path().to_string_lossy());
    let (transport, mut requests) = ChannelTransport::for_test();
    let report = run_command(&mut app, &transport, "/doctor")
        .unwrap()
        .unwrap();
    assert!(report.contains("Engine: not checked until the session starts"));

    app.session_id = Some("s1".into());
    for answers in [true, false] {
        run_command(&mut app, &transport, "/doctor").unwrap();
        let request_id = requests.try_recv().expect("a question")["id"]
            .as_u64()
            .expect("id");
        if answers {
            assert!(app.handle_command_response(&json!(request_id), &json!({})));
            assert_eq!(app.notice_text(), Some("Engine: answers"));
        }
        app.clear_notices();
        app.apply_background_update(BackgroundUpdate::DoctorEngineOverdue { request_id });
        assert_eq!(app.notice_text().is_some(), !answers);
    }

    drop(requests);
    let report = run_command(&mut app, &transport, "/doctor")
        .unwrap()
        .unwrap();
    assert!(report.contains("Engine: stopped. Run /restart-harn."));
}

#[test]
fn doctor_reports_a_folder_it_cannot_save_in_or_change() {
    let root = canonical_tempdir().expect("project");
    let policy = canonical_tempdir().expect("policy");
    let _guard = burin_tui_util::test_env::permission_policy(
        &policy.path().join("user.json"),
        &policy.path().join("trust.json"),
    );
    let project = root.path().to_string_lossy().into_owned();
    let report = || {
        let (transport, _requests) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(project.clone());
        run_command(&mut app, &transport, "/doctor")
            .unwrap()
            .unwrap()
    };
    let before = report();
    assert!(before.contains("Saving conversations: works"), "{before}");
    assert!(before.contains("Folder: read-only. Run /trust"), "{before}");

    burin_tui_permissions::run_trust(&project, &Default::default()).expect("trust");
    std::fs::remove_dir_all(root.path().join(".burin")).expect("clear records");
    std::fs::write(root.path().join(".burin"), b"in the way").expect("block records");
    let after = report();
    assert!(after.contains("Saving conversations: failed."), "{after}");
    assert!(after.contains("Folder: trusted"), "{after}");
}

#[test]
fn doctor_names_tool_servers_whose_program_is_missing() {
    let root = canonical_tempdir().expect("project");
    let home = canonical_tempdir().expect("home");
    let _policy = burin_tui_util::test_env::permission_policy(
        &home.path().join("user.json"),
        &home.path().join("trust.json"),
    );
    let env = EnvGuard::new(&["BURIN_TUI_CONFIG_DIR"]);
    env.set("BURIN_TUI_CONFIG_DIR", home.path());
    std::fs::create_dir_all(root.path().join(".burin")).expect("project settings");
    std::fs::write(root.path().join("here"), b"").expect("program");
    let user = |servers: serde_json::Value| {
        let settings = json!({ "mcpServers": servers }).to_string();
        std::fs::write(home.path().join("mcp.json"), settings).expect("user settings");
    };
    std::fs::write(
        root.path().join(".burin/mcp.json"),
        json!({"mcpServers": {"from-project": {"command": "made-up-project-tool"}}}).to_string(),
    )
    .expect("project settings");
    let project = root.path().to_string_lossy().into_owned();
    let report = || {
        let (transport, _requests) = ChannelTransport::for_test();
        let mut app = App::new_with_project_root(project.clone());
        run_command(&mut app, &transport, "/doctor")
            .unwrap()
            .unwrap()
    };

    user(json!({
        "installed": {"command": "./here"},
        "missing": {"command": "made-up-tool", "args": [KEY], "env": {"TOKEN": KEY}},
        "one-line": {"command": format!("made-up-line --token {KEY}")},
        "remote": {"url": "https://tools.example/mcp"}
    }));
    let text = report();
    assert!(
        text.contains("MCP server missing: made-up-tool was not found."),
        "{text}"
    );
    assert!(
        text.contains("MCP server one-line: made-up-line ... was not found."),
        "{text}"
    );
    for absent in [KEY, "server installed", "server remote", "from-project"] {
        assert!(!text.contains(absent), "{absent}: {text}");
    }

    user(json!({"installed": {"command": "./here"}}));
    let text = report();
    assert!(
        text.contains("MCP servers: their programs are installed"),
        "{text}"
    );

    burin_tui_permissions::run_trust(&project, &Default::default()).expect("trust");
    let text = report();
    assert!(
        text.contains("MCP server from-project: made-up-project-tool"),
        "{text}"
    );
}
