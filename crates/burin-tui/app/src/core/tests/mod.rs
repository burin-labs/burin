use super::*;
use crate::commands::AppCommandContext;
use burin_tui_commands::parse;
use burin_tui_engine::ChannelTransport;
use burin_tui_engine::RenderEvent;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};

/// A temp directory whose path is already canonical.
///
/// `App` records its project root canonicalized, and on macOS the temp root is
/// a `/var` symlink to `/private/var`. A fixture built from the raw temp path
/// would disagree with every path the app reports back.
pub(super) fn canonical_tempdir() -> std::io::Result<tempfile::TempDir> {
    let base = std::fs::canonicalize(std::env::temp_dir())?;
    tempfile::Builder::new().tempdir_in(base)
}

mod approval_defaults;
mod approval_keyboard;
mod approval_notices;
mod approval_policy_isolation;
mod approval_previews;
mod approval_wait;
mod approvals;
mod bang;
mod cancellation;
mod cancellation_disclosure;
mod completion_judge_draft;
mod consent_session_scope;
mod custom_commands;
mod doctor;
mod final_reply;
mod github_login_question;
mod keybindings;
mod keyboard;
mod lane;
mod live_spend;
mod misc;
mod parse_feedback;
mod plan_document_workspace;
mod prompt_checkpoint;
mod question;
mod session_control;
mod session_inputs;
mod session_update_other;
mod sessions;
mod settings_preferences;
mod settings_privacy;
mod setup_guide;
mod slash_approve;
mod slash_checkpoint;
mod slash_context;
mod slash_lifecycle;
mod slash_model;
mod slash_native_harn;
mod slash_review;
mod slash_session;
mod slash_view;
mod steering;
mod stop_card;
mod tool_result;
mod tool_result_extent;
mod transcript_follow;
mod turn_failure;
mod turn_reduction;
mod workspace_trust_ask;

/// A responder that answers every host request with `null`. Loop tests that
/// never exercise host work still need one to call `run_core`.
#[derive(Clone)]
pub(super) struct NullResponder;

impl burin_tui_engine::HostResponder for NullResponder {
    fn respond(&self, _method: &str, _params: &Value) -> burin_tui_engine::HostResponse {
        burin_tui_engine::HostResponse::Ok(Value::Null)
    }
}

pub(super) fn chunk(text: &str) -> RenderEvent {
    RenderEvent::AgentMessageChunk {
        session_id: "s1".into(),
        text: text.into(),
    }
}

/// A text before and after an edit in two places far enough apart for two hunks.
pub(crate) const TWO_CHANGES: [&str; 2] =
    ["a\n1\n2\n3\n4\n5\n6\n7\nx\n", "b\n1\n2\n3\n4\n5\n6\n7\ny\n"];

/// Change a file under `root` the way an edit tool does, telling the host
/// before and after.
pub(crate) fn change_file(
    controls: &burin_tui_host::HostSessionControls,
    root: &std::path::Path,
    path: &str,
    [before, after]: [&str; 2],
) {
    let folders = [root.to_path_buf()];
    let file = root.join(path);
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(&file, before).unwrap();
    controls.start_keeping_for_review();
    controls.keep_for_review(&folders, path, false);
    std::fs::write(&file, after).unwrap();
    controls.keep_for_review(&folders, path, true);
}

/// `path` as the host reports it after an edit, in a project of its own.
pub(crate) fn changed_file(path: &str) -> burin_tui_host::ReviewedFile {
    let project = canonical_tempdir().unwrap();
    let controls = burin_tui_host::HostSessionControls::default();
    change_file(&controls, project.path(), path, TWO_CHANGES);
    controls.reviewed_files(&mut 0).unwrap().remove(0)
}

pub(super) fn stage_review_diff(app: &mut App, tool_call_id: &str, path: &str) {
    let mut files = app.overlay_data.review.files().to_vec();
    files.retain(|file| file.path != path);
    files.push(changed_file(path));
    app.overlay_data.review.set_files(files);
    apply_render_event(
        app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: tool_call_id.into(),
            tool_name: "edit".into(),
            raw_input: Some(json!({
                "path": path,
                "unified_diff": "@@ -1,2 +1,2 @@\n-a\n+b\n context\n@@ -3,1 +3,1 @@\n-x\n+y"
            })),
        },
    );
    apply_render_event(
        app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: tool_call_id.into(),
            tool_name: None,
            status: "completed".into(),
            raw_input: None,
            raw_output: None,
            error_category: None,
            mutation_status: None,
        },
    );
}

/// Park `request` as the active approval modal with a fresh
/// [`ApprovalState`](burin_tui_render::ApprovalState) and no program-runner
/// reply channel — the shape most approval tests need. Cases that also need a
/// pre-set highlight or a `program_reply` build the
/// [`PendingApproval`](crate::core::app::PendingApproval) literal directly.
pub(super) fn park_approval(
    app: &mut App,
    request: burin_tui_render::ApprovalRequest,
    wire_id: Value,
) {
    app.approval = Some(crate::core::app::PendingApproval {
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
        request,
        state: burin_tui_render::ApprovalState::new(),
        wire_id,
        reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
        program_reply: None,
    });
}

pub(super) fn permission_options() -> Value {
    json!([
        { "optionId": "allow-once-token", "name": "Allow", "kind": "allow_once" },
        { "optionId": "allow-session-token", "name": "Allow for this session", "kind": "allow_always" },
        { "optionId": "reject-token", "name": "Reject", "kind": "reject_once" }
    ])
}

pub(super) fn permission_params(
    request_id: &str,
    tool_call_id: &str,
    title: &str,
    raw_input: Value,
) -> Value {
    json!({
        "sessionId": "s1",
        "requestId": request_id,
        "toolCall": {
            "toolCallId": tool_call_id,
            "title": title,
            "rawInput": raw_input
        },
        "options": permission_options()
    })
}

/// A folder's own catalog counts only once the folder is trusted.
pub(super) fn write_provider_catalog(root: &std::path::Path, catalog: serde_json::Value) {
    burin_tui_util::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
    burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
        &burin_tui_util::paths::project_provider_catalog_path(root),
        &catalog.to_string(),
    );
}

pub(super) fn write_canonical_session(
    root: &std::path::Path,
    id: &str,
    title: &str,
    _updated_at: &str,
) {
    let project = root.to_string_lossy();
    burin_tui_util::conversation_store::persist_interactive_session_open(
        &project,
        &burin_tui_util::conversation_store::InteractiveConversationSeed {
            session_id: id,
            parent_session_id: None,
            title: Some(title),
            provider: "ollama",
            model: "qwen3-coder",
            source: "test",
        },
    )
    .expect("write canonical session");
    append_canonical_message(root, id, "user", title);
}

pub(super) fn append_canonical_event(
    root: &std::path::Path,
    session_id: &str,
    custom_type: &str,
    payload: serde_json::Value,
) {
    use harn_session_store::{AppendEvent, SessionEventKind, SessionStore, SqliteSessionStore};

    let store = SqliteSessionStore::open(
        burin_tui_util::session_catalog::canonical_session_store_path(&root.to_string_lossy()),
    )
    .expect("open canonical session store");
    let runtime = tokio::runtime::Runtime::new().expect("runtime");
    runtime
        .block_on(store.append(
            session_id,
            AppendEvent::new(
                SessionEventKind::Custom {
                    custom_type: custom_type.to_string(),
                },
                payload,
            ),
        ))
        .expect("append canonical event");
}

pub(super) fn append_canonical_message(
    root: &std::path::Path,
    session_id: &str,
    role: &str,
    text: &str,
) {
    use harn_session_store::{AppendEvent, SessionEventKind, SessionStore, SqliteSessionStore};

    let store = SqliteSessionStore::open(
        burin_tui_util::session_catalog::canonical_session_store_path(&root.to_string_lossy()),
    )
    .expect("open canonical session store");
    let runtime = tokio::runtime::Runtime::new().expect("runtime");
    runtime
        .block_on(store.append(
            session_id,
            AppendEvent::new(
                SessionEventKind::Message,
                json!({ "transcript_event": { "role": role, "text": text } }),
            ),
        ))
        .expect("append canonical message");
}

pub(super) fn spawn_portal_health_server() -> (String, std::thread::JoinHandle<()>) {
    use std::io::{Read, Write};
    use std::net::TcpListener;

    let listener = TcpListener::bind("127.0.0.1:0").expect("portal health listener");
    let addr = listener.local_addr().expect("portal health addr");
    let handle = std::thread::spawn(move || {
        if let Ok((mut stream, _peer)) = listener.accept() {
            let mut request = [0_u8; 512];
            let _ = stream.read(&mut request);
            let body = br#"{"ok":true}"#;
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.write_all(body);
        }
    });
    (format!("http://{addr}"), handle)
}

pub(super) fn install_fake_clipboard(root: &std::path::Path) -> std::path::PathBuf {
    let copied_path = root.join("copied.txt");
    std::env::set_var("BURIN_TEST_CLIPBOARD_OUTPUT", &copied_path);
    copied_path
}

pub(crate) use burin_tui_util::test_env::EnvGuard;

pub(super) fn press(code: KeyCode) -> KeyEvent {
    KeyEvent::new(code, KeyModifiers::NONE)
}

pub(super) fn ctrl(code: KeyCode) -> KeyEvent {
    KeyEvent::new(code, KeyModifiers::CONTROL)
}

/// Dispatch `input` through the app context against `app`, returning the
/// handler result.
pub(super) fn run_command(
    app: &mut App,
    transport: &ChannelTransport,
    input: &str,
) -> burin_tui_commands::CommandResult {
    run_command_at_agent_config_path(app, transport, input, None)
}

pub(super) fn run_command_with_agent_config_path(
    app: &mut App,
    transport: &ChannelTransport,
    input: &str,
    agent_config_path: &std::path::Path,
) -> burin_tui_commands::CommandResult {
    run_command_at_agent_config_path(app, transport, input, Some(agent_config_path))
}

fn run_command_at_agent_config_path(
    app: &mut App,
    transport: &ChannelTransport,
    input: &str,
    agent_config_path: Option<&std::path::Path>,
) -> burin_tui_commands::CommandResult {
    let parsed = parse(input).expect("a slash command");
    // Handler fixtures explicitly opt into every generated dogfood surface.
    // Visibility controls exercise the default-off production readers directly.
    let flag_root = crate::core::tests::canonical_tempdir().expect("handler flags");
    let overlay = flag_root.path().join("flags.local.json");
    let values: serde_json::Map<String, Value> = burin_tui_util::feature_flags::LaunchSurface::ALL
        .iter()
        .map(|surface| (surface.flag_key().to_string(), Value::Bool(true)))
        .collect();
    std::fs::write(&overlay, serde_json::to_vec(&values).unwrap()).unwrap();
    let flags = burin_tui_util::feature_flags::FeatureFlags::with_paths(
        flag_root.path().join("absent-cache"),
        overlay,
    );
    app.clear_notices();
    let result = {
        let mut ctx = match agent_config_path {
            Some(path) => AppCommandContext::new_with_agent_config_path(app, transport, path),
            None => AppCommandContext::new(app, transport),
        };
        burin_tui_commands::dispatch::dispatch_with_flags(&mut ctx, &parsed, &flags)
    };
    match &result {
        Ok(Some(message)) => app.set_ui_notice(Some(message.clone())),
        Ok(None) => {}
        Err(message) => app.set_ui_notice(Some(message.clone())),
    }
    result
}

#[cfg(unix)]
pub(super) fn shell_single_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\"'\"'"))
}

#[cfg(unix)]
pub(super) fn fake_harn_capture_script(
    dir: &std::path::Path,
    envelope: &str,
) -> (std::path::PathBuf, std::path::PathBuf, std::path::PathBuf) {
    let fake_harn = dir.join("fake-harn.sh");
    let mut args_path = fake_harn.as_os_str().to_os_string();
    args_path.push(".args");
    let args_path = std::path::PathBuf::from(args_path);
    let mut input_path = fake_harn.as_os_str().to_os_string();
    input_path.push(".input.json");
    let input_path = std::path::PathBuf::from(input_path);
    let quoted_envelope = shell_single_quote(envelope);
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_harn,
        &format!(
            "set -eu\n\
             args_path=\"$0.args\"\n\
             input_path=\"$0.input.json\"\n\
             tmp_args=\"${{args_path}}.$$\"\n\
             tmp_input=\"${{input_path}}.$$\"\n\
             trap 'rm -f \"$tmp_args\" \"$tmp_input\"' EXIT\n\
             capture=1\n\
             saw_goal=0\n\
             for arg in \"$@\"; do\n\
               if [ \"$saw_goal\" = 1 ]; then\n\
                 if [ \"$arg\" = \"--\" ]; then\n\
                   continue\n\
                 fi\n\
                 if [ \"$arg\" = \"clear\" ]; then\n\
                   capture=0\n\
                 fi\n\
                 break\n\
               fi\n\
               if [ \"${{arg##*/}}\" = \"goal.harn\" ]; then\n\
                 saw_goal=1\n\
               fi\n\
             done\n\
             if [ \"$capture\" = 1 ]; then\n\
               : > \"$tmp_args\"\n\
               for arg in \"$@\"; do printf '%s\\n' \"$arg\" >> \"$tmp_args\"; done\n\
               mv \"$tmp_args\" \"$args_path\"\n\
               printf '%s' \"${{BURIN_PIPELINE_INPUT_JSON-}}\" > \"$tmp_input\"\n\
               mv \"$tmp_input\" \"$input_path\"\n\
             fi\n\
             printf '%s\\n' {quoted_envelope}\n"
        ),
    );
    (fake_harn, args_path, input_path)
}

#[cfg(unix)]
pub(super) fn fake_workflow_harn_script(
    dir: &std::path::Path,
) -> (std::path::PathBuf, std::path::PathBuf) {
    fake_workflow_harn_script_with(
        dir,
        r#"{"bindings":[{"id":"binding-1","state":"active","placement":{"loop":"laptop","verify":"cloud:fly","inference":"cloud:fireworks"},"metrics":{"in_flight":1,"dlq":0}}],"recent_dispatches":[{"event_id":"run-1","status":"ok","placement":{"loop":"customer-node:acme","verify":"cloud:fly"}}]}"#,
        r#"{"entries":[]}"#,
        r#"{"dispatcher":{"stranded_envelopes":[]},"worker_queues":[{"queue":"default","ready":0,"in_flight":1,"placement":{"loop":"customer-node:edge"}}]}"#,
    )
}

#[cfg(unix)]
pub(super) fn fake_workflow_harn_script_with(
    dir: &std::path::Path,
    inspect_json: &str,
    dlq_json: &str,
    queue_json: &str,
) -> (std::path::PathBuf, std::path::PathBuf) {
    let fake_harn = dir.join("fake-workflow-harn.sh");
    let args_path = dir.join("workflow-args.txt");
    let inspect_json = shell_single_quote(inspect_json);
    let dlq_json = shell_single_quote(dlq_json);
    let queue_json = shell_single_quote(queue_json);
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_harn,
        &format!(
            ": \"${{BURIN_TEST_HARN_ARGS:?missing args capture path}}\"\n\
             printf '%s\\n' \"$*\" >> \"$BURIN_TEST_HARN_ARGS\"\n\
             case \"$*\" in\n\
             *\"orchestrator inspect\"*)\n\
               printf '%s\\n' {inspect_json}\n\
               ;;\n\
             *\"orchestrator dlq\"*\"--list\"*)\n\
               printf '%s\\n' {dlq_json}\n\
               ;;\n\
             *\"orchestrator queue\"*)\n\
               printf '%s\\n' {queue_json}\n\
               ;;\n\
             *)\n\
               printf '%s\\n' '{{}}'\n\
               ;;\n\
             esac\n"
        ),
    );
    (fake_harn, args_path)
}

#[cfg(unix)]
pub(super) fn fake_import_pack_harn_script(
    dir: &std::path::Path,
) -> (std::path::PathBuf, std::path::PathBuf) {
    let fake_harn = dir.join("fake-import-pack-harn.sh");
    let args_path = dir.join("import-pack-args.txt");
    burin_tui_util::test_exec::publish_shell_stub(
        &fake_harn,
        &format!(
            "set -eu\n\
             for arg in \"$@\"; do printf '%s\\n' \"$arg\" >> {args_path}; done\n\
             printf '%s\\n' '---' >> {args_path}\n\
             case \"$*\" in\n\
             *\"workflow preview\"*)\n\
               printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"bundle_id\":\"demo-pack\",\"bundle_version\":\"1.0.0\",\"workflow_id\":\"demo\",\"workflow_version\":3,\"graph_digest\":\"blake3:1234567890abcdef\",\"validation\":{{\"valid\":true}},\"triggers\":[{{}}],\"connectors\":[],\"nodes\":[{{}},{{}}],\"edges\":[{{}}]}}}}'\n\
               ;;\n\
             *\"workflow run\"*)\n\
               receipt=''\n\
               previous=''\n\
               for arg in \"$@\"; do\n\
                 if [ \"$previous\" = '--receipt-out' ]; then receipt=\"$arg\"; fi\n\
                 previous=\"$arg\"\n\
               done\n\
               mkdir -p \"$(dirname \"$receipt\")\"\n\
               printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"status\":\"completed\",\"run_id\":\"run-123\",\"executed_nodes\":[{{}}]}}}}' > \"$receipt\"\n\
               printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"status\":\"completed\",\"run_id\":\"run-123\",\"executed_nodes\":[{{}}]}}}}'\n\
               ;;\n\
             *) exit 64 ;;\n\
             esac\n",
            args_path = shell_single_quote(&args_path.to_string_lossy())
        ),
    );
    (fake_harn, args_path)
}

#[tokio::test(flavor = "current_thread")]
pub(super) async fn slash_attach_reports_background_completion() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let dir = crate::core::tests::canonical_tempdir().expect("temp project");
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/attach")
        .expect("attach starts")
        .expect("notice");
    assert!(notice.contains("Inspecting attach server"));
    assert!(notice.contains(".burin/local-agent-server.json"));
    assert!(!notice.contains("not yet wired"));

    let rx = app.background_rx.as_mut().expect("background rx");
    let update = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv())
        .await
        .expect("background attach completes")
        .expect("background update");
    match update {
        BackgroundUpdate::Notice(message) => {
            assert!(message.contains("Attach failed"));
            assert!(message.contains("local-agent-server.json"));
        }
        other => panic!("expected a Notice background update, got {other:?}"),
    }
}

pub(super) fn representative_ready_command_input(command: &str) -> String {
    match command {
        "/mode" => "/mode agent",
        "/apply-mode" => "/apply-mode staged",
        "/theme" => "/theme dark",
        "/language" => "/language en",
        "/approve" => "/approve prompt",
        "/accessibility" => "/accessibility auto",
        "/limit" => "/limit $1.50",
        "/side" => "/side 1 guard",
        "/replace" => "/replace latest guard",
        "/feedback" => "/feedback guard note",
        "/portal" => "/portal status",
        "/good" => "/good guard note",
        "/bad" => "/bad guard note",
        "/keys" => "/keys list",
        "/context" => "/context status",
        "/library" => "/library list",
        "/memory" => "/memory list",
        "/skill" => "/skill list",
        "/skills" => "/skills status",
        "/learn" => "/learn status",
        "/harn-skills" => "/harn-skills list",
        "/import-pack" => "/import-pack fixture.harnpack",
        "/scan" => "/scan status",
        "/env" => "/env show",
        "/permissions" => "/permissions list",
        "/approvals" => "/approvals list",
        "/roots" => "/roots list",
        "/add-root" => "/add-root . --mode read_only",
        "/reanchor" => "/reanchor . --compact",
        "/fork-to-new-session" => "/fork-to-new-session .",
        "/workflow" => "/workflow list",
        "/persona" => "/persona list",
        "/merge-captain" => "/merge-captain sweep",
        "/workflows" => "/workflows list",
        "/monitor-pr" => "/monitor-pr 1",
        "/eval" => "/eval status",
        "/mcp" => "/mcp status",
        "/services" => "/services status",
        "/lsp" => "/lsp status",
        "/copy" => "/copy latest",
        "/expand" => "/expand all",
        "/peek" => "/peek latest",
        "/show-paste" => "/show-paste latest",
        "/ollama" => "/ollama status",
        "/llama-server" => "/llama-server status",
        other => other,
    }
    .to_string()
}

pub(super) fn prepare_matrix_command_environment(root: &std::path::Path) {
    std::env::set_var("BURIN_HOME", root);
    std::env::set_var("BURIN_CREDENTIAL_STORE_PATH", root.join("credentials.json"));
    std::env::set_var("BURIN_PORTAL_URL", "http://127.0.0.1:1");
}

pub(super) fn agent_event(kind: &str, extra: Value) -> RenderEvent {
    let mut params = serde_json::json!({ "sessionId": "s1", "kind": kind });
    if let (Value::Object(p), Value::Object(e)) = (&mut params, extra) {
        for (k, v) in e {
            p.insert(k, v);
        }
    }
    RenderEvent::Notification {
        method: burin_tui_protocol::method::HARN_AGENT_EVENT.to_string(),
        params,
    }
}

/// The most recent notice on the timeline. Shared by the sibling test modules
/// rather than duplicated per file.
pub(super) fn latest_notice(app: &App) -> String {
    app.timeline
        .iter()
        .rev()
        .find_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => Some(notice.text.clone()),
            _ => None,
        })
        .expect("notice")
}
