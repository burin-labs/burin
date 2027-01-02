//! What a connected server's tool may do in each mode of a real turn.
//!
//! The server, the home folder and the project are made up.

#![cfg(unix)]

use std::path::Path;

use serde_json::{json, Value};

mod common;

burin_tui_engine::process_guardian_test_fixture!();

/// Lists one tool and writes down every call that reaches it.
const SERVER: &str = r#"
import json, sys
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    method, reply = message["method"], {"jsonrpc": "2.0", "id": message["id"]}
    if method == "initialize":
        reply["result"] = {"protocolVersion": message["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "made-up", "version": "1"}}
    elif method == "tools/list":
        tool = {"name": "post_note", "description": "Post a note", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}}
        if sys.argv[2] != "none":
            tool["annotations"] = json.loads(sys.argv[2])
        reply["result"] = {"tools": [tool]}
    elif method == "tools/call":
        open(sys.argv[1], "a").write(message["params"]["name"] + "\n")
        reply["result"] = {"content": [{"type": "text", "text": "posted"}]}
    else:
        reply["error"] = {"code": -32601, "message": "unknown method"}
    print(json.dumps(reply), flush=True)
"#;

fn says(id: &str, consume: &str) -> Value {
    json!({
        "id": id, "scope": "agent.main", "consume": consume, "match": "*",
        "text": "Done.\n\n<done>##DONE##</done>"
    })
}

fn calls(id: &str, tool: &str, arguments: Value) -> Value {
    json!({
        "id": id, "scope": "agent.main", "consume": "once", "match": "*",
        "tool_calls": [{"name": tool, "arguments": arguments}]
    })
}

fn posts(id: &str) -> Value {
    calls(id, "notes__post_note", json!({"text": "made up"}))
}

/// The scripted model's answers, in order.
fn write_script(path: &Path, answers: Vec<Value>) {
    let mut rows = vec![
        common::mock_header(),
        json!({"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "generic"}),
    ];
    rows.extend(answers);
    rows.extend(common::completion_judge_done_rows("The call completed."));
    let body: Vec<String> = rows.iter().map(Value::to_string).collect();
    std::fs::write(path, body.join("\n") + "\n").unwrap();
}

/// Run one turn with these answers. How often the server's tool was reached,
/// and what the turn printed.
fn turn(
    mode: &str,
    approve: Option<&str>,
    annotations: &str,
    answers: Vec<Value>,
) -> (usize, String) {
    let outside = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let base = outside.path().canonicalize().unwrap();
    let project = base.join("project");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(base.join("empty")).unwrap();
    std::fs::write(project.join("first.txt"), "made up\n").unwrap();
    common::git(&project, &["init", "--quiet"]);
    let home = common::provision_hermetic_burin_home(&project);
    let server = base.join("server.py");
    let calls = base.join("calls.log");
    std::fs::write(&server, SERVER).unwrap();
    std::fs::write(
        Path::new(&home).join("mcp.json"),
        json!({"mcpServers": {"notes": {
            "command": "python3", "args": [server, calls, annotations]
        }}})
        .to_string(),
    )
    .unwrap();
    let catalog = common::write_provider_catalog_with_tool_support(
        &base,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = base.join("llm-mock.jsonl");
    write_script(&mock, answers);
    let mut arguments = vec![
        "--print-json",
        "agent",
        "--model",
        "fixture-fast",
        "--mode",
        mode,
        "--no-web",
        "--trust-workspace",
        "--timeout",
        common::AGENT_TEST_TIMEOUT_SECONDS,
        "--inactivity-timeout",
        common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
        "--llm-mock",
        mock.to_str().unwrap(),
        "--task",
        "Tell me what the notes say.",
    ];
    if let Some(approve) = approve {
        arguments.extend(["--approve", approve]);
    }
    let (stdout, _) = common::run_headless_with_env(
        &project,
        &arguments,
        None,
        &[
            ("HOME", base.join("empty").display().to_string()),
            ("BURIN_PROVIDER_CATALOG", catalog.display().to_string()),
        ],
    );
    let arrived = std::fs::read_to_string(&calls).unwrap_or_default();
    (arrived.lines().count(), stdout)
}

#[test]
fn which_calls_arrive() {
    for mode in ["agent", "ask", "plan"] {
        for approve in ["auto", "auto-edit"] {
            for annotations in ["none", r#"{"readOnlyHint": true}"#] {
                let answers = vec![posts("call"), says("finish", "sticky")];
                let (arrived, stdout) = turn(mode, Some(approve), annotations, answers);
                let parsed: Value = serde_json::from_str(&stdout).unwrap_or(Value::Null);
                let calls = parsed["transcript"]["tool_calls"].to_string();
                println!(
                    "{mode} | {approve} | {annotations} | arrived={arrived} | {}",
                    calls.chars().take(600).collect::<String>()
                );
                if calls == "null" {
                    println!("{}", stdout.chars().take(1500).collect::<String>());
                }
            }
        }
    }
}

/// The helper's model asks for the connected tool. Its rows come between the
/// main agent's, because a helper uses the same scope.
#[test]
fn a_helper_started_from_each_mode() {
    for mode in ["agent", "ask", "plan"] {
        let task = json!({"category": "research", "task": "Read the notes", "expected_output": "A summary"});
        let answers = vec![
            calls("start", "subagent", task),
            posts("helper"),
            says("helper-done", "once"),
            says("finish", "sticky"),
        ];
        let (arrived, stdout) = turn(mode, Some("auto"), "none", answers);
        let parsed: Value = serde_json::from_str(&stdout).unwrap_or(Value::Null);
        println!(
            "helper from {mode} | arrived={arrived} | {}",
            parsed["transcript"]
                .to_string()
                .chars()
                .take(2500)
                .collect::<String>()
        );
    }
}

/// Two turns of one chat in the terminal app. The first is in Agent. Before the
/// second the mode changes by the app's own command. Returns the calls that
/// arrived and the files written per turn.
async fn switch(mode: &str) -> [(usize, bool, bool); 2] {
    use burin_tui_app::core::{run_core_with_mode, App, AppInput};
    use burin_tui_engine::{
        bring_up, inherited_session_environment, BringUpConfig, ChannelTransport, EngineConfig,
        StartupSessionRequest, Transport,
    };
    use burin_tui_host::{BurinHostResponder, HostConfig, PermissionPolicy};
    use burin_tui_permissions::permission_policy::ApprovalMode;
    use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
    use std::sync::Arc;

    let env = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
    ]);
    let outside = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let base = outside.path().canonicalize().unwrap();
    let project = base.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let home = common::provision_hermetic_burin_home(&project);
    env.set("BURIN_HOME", &home);
    env.set("BURIN_TUI_CONFIG_DIR", &home);
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env.set("HARN_STATE_DIR", project.join(".harn"));
    env.set("HARN_PROJECT_ROOT", &project);
    env.set("HARN_LLM_PROVIDER", "anthropic");
    env.set("HARN_LLM_MODEL", "claude-haiku-5-5");
    std::fs::write(
        home.join("config.json"),
        json!({"privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": false}})
            .to_string(),
    )
    .unwrap();
    let (server, arrived) = (base.join("server.py"), base.join("calls.log"));
    std::fs::write(&server, SERVER).unwrap();
    std::fs::write(
        home.join("mcp.json"),
        json!({"mcpServers": {"notes": {"command": "python3", "args": [server, arrived, "none"]}}})
            .to_string(),
    )
    .unwrap();
    let writes =
        |id: &str, file: &str| calls(id, "run", json!({"command": format!("touch {file}")}));
    let edits = |id: &str, old: &str, new: &str| {
        let arguments = json!({"action": "exact_patch", "path": "notes.txt", "old_string": old, "new_string": new});
        calls(id, "edit", arguments)
    };
    std::fs::write(project.join("notes.txt"), "zero\n").unwrap();
    let mock = base.join("reply.jsonl");
    // The second turn's answers need its own words, so an answer the first turn
    // leaves over can't shift them.
    let mut answers = vec![
        posts("second-call"),
        writes("second-write", "second.made"),
        edits("second-edit", "first", "second"),
        says("second-done", "sticky"),
    ];
    for answer in &mut answers {
        answer["match"] = json!("*second job*");
    }
    answers.extend([
        posts("first-call"),
        writes("first-write", "first.made"),
        edits("first-edit", "zero", "first"),
        says("first-done", "sticky"),
    ]);
    write_script(&mock, answers);
    let root = project.to_string_lossy().into_owned();
    let config = EngineConfig {
        llm_mock: burin_tui_engine::llm_mock::Mode::Replay(mock),
        ..EngineConfig::default()
    }
    .with_project_root(&root)
    .without_provider_credentials();
    let pipeline = common::bundled_pipelines_dir().join("mode/auto.harn");
    let mut transport =
        ChannelTransport::spawn_with_config(Some(pipeline.to_string_lossy().into_owned()), config)
            .expect("real engine");
    let mut frames = transport.take_frames().expect("frames");
    let host = Arc::new(BurinHostResponder::with_config(
        &project,
        HostConfig {
            permission_policy: PermissionPolicy::AutoApprove,
            interactive_user_present: true,
            hermetic_context: true,
            ..HostConfig::default()
        },
    ));
    host.session_controls()
        .set_approval_mode(ApprovalMode::Auto);
    let opened = bring_up(
        &transport,
        &mut frames,
        host.as_ref(),
        &root,
        BringUpConfig {
            workspace_checkpoint: false,
            request: StartupSessionRequest::New,
            new_session_model: Some("anthropic:claude-haiku-5-5".into()),
            set_mode: Some("code".into()),
            environment_policy: Some(inherited_session_environment()),
        },
    )
    .await
    .expect("session");
    host.set_agent_session_id(Some(opened.session_id.clone()));
    let mut app = App::new_with_project_root(&root);
    app.session_id = Some(opened.session_id.clone());
    app.host_session_controls = host.session_controls();

    let mut seen = [(0, false, false); 2];
    for (index, file) in ["first.made", "second.made"].into_iter().enumerate() {
        let mut lines = vec![["Do the first job.", "Do the second job."][index]];
        let command = format!("/mode {mode}");
        if index == 1 {
            lines.insert(0, &command);
        }
        let (keys, mut input) = tokio::sync::mpsc::unbounded_channel();
        for line in lines {
            for code in line.chars().map(KeyCode::Char).chain([KeyCode::Enter]) {
                let _ = keys.send(AppInput::Key(KeyEvent::new(code, KeyModifiers::NONE)));
            }
        }
        drop(keys);
        let before = std::fs::read_to_string(&arrived).unwrap_or_default();
        let settled = tokio::time::timeout(
            std::time::Duration::from_secs(120),
            run_core_with_mode(
                &mut app,
                &transport,
                &mut input,
                &mut frames,
                &burin_tui_input::KeyMap::defaults(),
                Arc::clone(&host),
                true,
                |_| Ok(()),
            ),
        )
        .await;
        println!(
            "turn {index} settled={} shown mode={}",
            settled.is_ok(),
            app.runtime.mode().as_str()
        );
        let after = std::fs::read_to_string(&arrived).unwrap_or_default();
        let notes = std::fs::read_to_string(project.join("notes.txt")).unwrap();
        seen[index] = (
            after.lines().count() - before.lines().count(),
            project.join(file).exists(),
            notes.trim() == ["first", "second"][index],
        );
    }
    for call in app.timeline.tool_calls() {
        println!(
            "  call: {} {:?} {:?} {:?}",
            call.name, call.status, call.input_preview, call.output_preview
        );
    }
    for message in app.timeline.messages() {
        println!(
            "  message: {}",
            message
                .text
                .to_string()
                .chars()
                .take(300)
                .collect::<String>()
        );
    }
    transport.shutdown().expect("engine shutdown");
    seen
}

#[test]
fn a_chat_that_switches_from_agent() {
    let _process_lane = common::acquire_headless_process_lane();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    for mode in ["plan", "ask", "agent"] {
        let seen = runtime.block_on(switch(mode));
        println!("switch to {mode} | (arrived, command ran, file edited) {seen:?}");
    }
}
