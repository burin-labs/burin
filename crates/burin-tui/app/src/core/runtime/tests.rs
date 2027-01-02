//! Tests for the runtime event loop.
//!
//! Moved out of `runtime.rs` verbatim to keep that file under the Rust
//! file-length cap; no test was changed, added, or dropped.

use super::*;

use burin_tui_engine::{ChannelTransport, LocalHostResponder};
use burin_tui_input::KeyMap;
use burin_tui_render::{ApprovalRequest, ApprovalState};
use burin_tui_state::MessageRole;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::json;
use tokio::sync::mpsc;
use tokio::time::{timeout, Duration};

/// Build one `SessionUpdateOther` the way `decode_frame` does, so a fixture
/// carries the payload Harn's generated contract actually makes of it rather
/// than a hand-chosen one.
fn session_update_other(session_id: &str, kind: &str, update: serde_json::Value) -> RenderEvent {
    let payload = burin_tui_engine::decode_harn_extension(&update);
    RenderEvent::SessionUpdateOther {
        session_id: session_id.to_string(),
        kind: kind.to_string(),
        update,
        payload,
    }
}

#[test]
fn agent_permission_path_reaches_harn_floor_before_approval() {
    let app = App::new_with_project_root("/home/dev/project".to_string());
    let request =
        ApprovalRequest::with_local_decision_options("approval-1", "run", "git reset --hard");
    let params = json!({
        "toolCall": {
            "rawInput": {
                "argv": ["sh", "-c", "git reset --hard"]
            }
        }
    });

    let reason = floor_denial_for_permission(&app, &params, &request)
        .expect("catastrophic agent argv must bypass approval");
    assert!(
        reason.contains("Harn command-risk scanner"),
        "agent-path receipt must identify the canonical scanner: {reason}"
    );
}

/// bc#9634 items 2 and 3 on the interactive path: a forced push never reaches
/// a prompt, and a remote-ref deletion or worktree discard always asks the
/// person at the keyboard in the default rung instead of running.
#[test]
fn remote_rewrites_and_discards_ask_or_refuse_in_the_default_rung() {
    let workspace = tempfile::tempdir().expect("workspace");
    let root = workspace.path().canonicalize().unwrap();
    let app = App::new_with_project_root(root.to_string_lossy().into_owned());
    assert_eq!(
        app.approval_mode(),
        burin_tui_permissions::permission_policy::ApprovalMode::AutoEdit,
        "control: the interactive surface starts in auto-edit"
    );
    let request_for = |command: &str| {
        let request = ApprovalRequest::with_local_decision_options("approval-1", "run", command);
        let params = json!({"toolCall": {"rawInput": {"argv": ["sh", "-c", command]}}});
        (request, params)
    };

    let (request, params) = request_for("git push origin +main");
    assert!(
        floor_denial_for_permission(&app, &params, &request).is_some(),
        "a forced push is refused before any prompt"
    );

    for command in [
        "git push origin :main",
        "git push --delete origin main",
        "git checkout -- .",
        "git restore .",
        "git checkout -f main",
        "git switch --discard-changes main",
    ] {
        let (request, params) = request_for(command);
        assert!(
            floor_denial_for_permission(&app, &params, &request).is_none(),
            "{command} is a question, not a floor refusal"
        );
        assert!(
            matches!(
                evaluate_session_approval(&app, &params, &request),
                SessionApprovalDecision::Prompt { .. }
            ),
            "{command} must ask the person, never run unasked"
        );
    }
}

/// The no-change guard skips its own question only for a call that brings a card.
#[test]
fn a_remembered_tool_or_command_shows_no_card() {
    let workspace = tempfile::tempdir().expect("workspace");
    let home = tempfile::tempdir().expect("home");
    let _env = burin_tui_util::test_env::permission_policy(
        &home.path().join("policy.json"),
        &home.path().join("trust.json"),
    );
    let root = workspace.path().to_string_lossy().into_owned();
    burin_tui_permissions::run_trust(&root, &burin_tui_permissions::ActionArgs::default())
        .expect("trust the workspace");
    let mut app = App::new_with_project_root(root);
    app.policy_files = burin_tui_permissions::permission_policy::PolicyFilePaths::from_host();
    app.set_approval_rung(
        burin_tui_permissions::permission_policy::approval_rung_by_name("prompt").unwrap(),
    );
    let call = |tool: &str, input: Value| json!({"toolCall": {"title": tool, "rawInput": input}});
    let edit = call("edit", json!({"path": "first.py"}));
    let remove = call("run", json!({"command": "rm first.py"}));
    assert!(permission_shows_card(&app, &edit), "control");
    assert!(permission_shows_card(&app, &remove), "control");

    app.remember_session_command("run", "rm first.py");
    assert!(!permission_shows_card(&app, &remove));
    let other = call("run", json!({"command": "rm second.py"}));
    assert!(permission_shows_card(&app, &other));
    app.session_allowed_tools.insert("edit".to_string());
    assert!(!permission_shows_card(&app, &edit));
}

#[test]
fn live_approval_locations_reach_the_workspace_boundary() {
    let workspace = tempfile::tempdir().expect("workspace");
    let outside = tempfile::tempdir().expect("outside workspace");
    let root = workspace.path().canonicalize().unwrap();
    let app = App::new_with_project_root(root.to_string_lossy().into_owned());
    let mut request =
        ApprovalRequest::with_local_decision_options("approval-1", "edit", "edit file");
    let params = json!({"toolCall": {"rawInput": {}}});

    request.locations = vec![root.join("notes.md").to_string_lossy().into_owned()];
    assert!(
        !matches!(
            evaluate_session_approval(&app, &params, &request),
            SessionApprovalDecision::Deny
        ),
        "control: an ordinary workspace path must reach the configured approval policy"
    );
    request.locations.push(
        outside
            .path()
            .canonicalize()
            .unwrap()
            .join("notes.md")
            .to_string_lossy()
            .into_owned(),
    );
    assert!(
        matches!(
            evaluate_session_approval(&app, &params, &request),
            SessionApprovalDecision::Deny
        ),
        "any outside location must refuse the whole approval"
    );

    request.locations.clear();
    let projected = policy_request_from_permission_params(&app.project_root, &params, &request);
    assert!(projected
        .workspace_boundary
        .unwrap()
        .declared_paths
        .is_empty());
    assert!(
        !matches!(
            evaluate_session_approval(&app, &params, &request),
            SessionApprovalDecision::Deny
        ),
        "locationless requests retain the configured approval policy"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn run_core_coalesces_streaming_frame_bursts_until_terminal_response() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel();
    drop(key_tx);
    let (frame_tx, mut frame_rx) = mpsc::unbounded_channel();
    let mut app = App::new();
    app.active_prompt_id = Some(7);

    for text in ["H", "He", "Hel", "Hell", "Hello"] {
        frame_tx.send(agent_message_chunk_frame(text)).unwrap();
    }
    frame_tx.send(response_frame(7)).unwrap();
    drop(frame_tx);

    let mut renders = 0usize;
    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |_| {
                renders += 1;
                Ok(())
            },
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    let assistant_text = app
        .timeline
        .messages()
        .find(|message| matches!(message.role, MessageRole::Assistant))
        .map(|message| message.text.as_str());
    assert_eq!(assistant_text, Some("Hello"));
    assert_eq!(renders, 2, "initial draw plus terminal response draw");
}

#[tokio::test(flavor = "current_thread")]
async fn ctrl_c_stands_down_active_turn_before_loop_exit() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    let (_frame_tx, mut frame_rx) = mpsc::unbounded_channel::<String>();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(7);
    app.timeline.begin_streaming();
    app.timeline.begin_tool_call("tool-1", "run");
    app.approval = Some(PendingApproval {
        request: ApprovalRequest::with_local_decision_options("approval-1", "run", "cargo test"),
        state: ApprovalState::new(),
        wire_id: json!(11),
        reply_kind: ApprovalReplyKind::AcpPermission,
        program_reply: None,
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    key_tx
        .send(AppInput::Key(KeyEvent::new(
            KeyCode::Char('c'),
            KeyModifiers::CONTROL,
        )))
        .expect("send Ctrl+C");
    drop(key_tx);

    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |_| Ok(()),
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    let approval_reply = req_rx.try_recv().expect("approval answered before exit");
    assert_eq!(approval_reply["id"], json!(11));
    assert_eq!(
        approval_reply["result"]["outcome"]["outcome"],
        json!("cancelled")
    );
    let cancel = req_rx
        .try_recv()
        .expect("active turn cancelled before exit");
    assert_eq!(cancel["method"], json!("session/cancel"));
    assert!(req_rx.try_recv().is_err(), "teardown sends no extra frames");
    assert!(app.should_quit);
    assert!(app.approval.is_none());
    assert_eq!(app.active_prompt_id, None);
    assert!(!app.timeline.is_streaming());
    assert!(
        app.timeline
            .tool_call("tool-1")
            .expect("tool call retained")
            .status
            .is_terminal(),
        "running tool becomes terminal"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn run_core_applies_background_updates_as_notices() {
    use burin_tui_state::TimelineKind;

    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    // Keep the frame channel open (no frames) so the loop blocks on the
    // background arm rather than exiting on a closed frame channel.
    let (_frame_tx, mut frame_rx) = mpsc::unbounded_channel::<String>();
    let mut app = App::new();

    // Queue a background update before the loop takes the receiver; the
    // unbounded channel delivers it once `run_core` starts draining.
    app.background_sender()
        .send(BackgroundUpdate::Notice("backgrounded-notice".to_string()))
        .expect("send background update");

    // Once the notice lands, close the key channel so the loop exits.
    let mut key_tx = Some(key_tx);
    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |app| {
                let arrived = app.timeline.items().iter().any(|item| {
                    matches!(&item.kind, TimelineKind::Notice(notice) if notice.text == "backgrounded-notice")
                });
                if arrived {
                    key_tx.take();
                }
                Ok(())
            },
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    let has_notice = app.timeline.items().iter().any(|item| {
        matches!(&item.kind, TimelineKind::Notice(notice) if notice.text == "backgrounded-notice")
    });
    assert!(
        has_notice,
        "background update should appear as a timeline notice"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn run_core_clears_transient_notice_on_input() {
    use ratatui::crossterm::event::{KeyCode, KeyEvent};

    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    let (_frame_tx, mut frame_rx) = mpsc::unbounded_channel::<String>();
    let mut app = App::new();

    // A transient confirmation is visible when the user starts typing.
    app.set_ui_notice(Some("Model set to fast".to_string()));
    assert!(app.has_active_transient_notice());

    // One plain keystroke (resolves to an insert action), then close the key
    // channel so the loop exits after servicing it.
    key_tx
        .send(AppInput::Key(KeyEvent::from(KeyCode::Char('a'))))
        .expect("send key");
    drop(key_tx);

    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |_| Ok(()),
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    // The keystroke swept the transient confirmation away.
    assert!(
        app.notice_text().is_none(),
        "transient notice should clear on the next input"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn run_core_applies_mouse_wheel_scroll_input() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    let (_frame_tx, mut frame_rx) = mpsc::unbounded_channel::<String>();
    let mut app = App::new();
    app.scroll = 1;

    // The empty viewport has no older content. Both wheel directions retain
    // tail-following rather than leaving a stale fixed offset for future rows.
    key_tx.send(AppInput::Scroll(-4)).expect("send scroll up");
    key_tx.send(AppInput::Scroll(5)).expect("send scroll down");
    drop(key_tx);

    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |_| Ok(()),
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    assert_eq!(app.scroll, burin_tui_render::FOLLOW_TRANSCRIPT_TAIL);
}

#[tokio::test(flavor = "current_thread")]
async fn run_core_repaints_on_terminal_resize() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    let (_frame_tx, mut frame_rx) = mpsc::unbounded_channel::<String>();
    let mut app = App::new();
    let mut render_count = 0;

    key_tx.send(AppInput::Resize).expect("send resize");
    drop(key_tx);

    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |_| {
                render_count += 1;
                Ok(())
            },
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    assert_eq!(render_count, 2, "initial frame plus resize repaint");
}

#[test]
fn classifies_visible_stream_frames_as_coalesced() {
    assert_eq!(
        render_request_for_event(
            &RenderEvent::AgentMessageChunk {
                session_id: "s1".to_string(),
                text: "hello".to_string()
            },
            false,
        ),
        RenderRequest::Coalesced
    );
    assert_eq!(
        render_request_for_event(
            &session_update_other(
                "s1",
                "call_progress",
                json!({ "content": { "visible_delta": "tok" } })
            ),
            false,
        ),
        RenderRequest::Coalesced
    );
    assert_eq!(
        render_request_for_event(
            &session_update_other(
                "s1",
                "call_progress",
                json!({
                    "content": {
                        "visible_delta": "internal",
                        "user_visible": false
                    }
                })
            ),
            false,
        ),
        RenderRequest::None
    );
    assert_eq!(
        render_request_for_event(
            &session_update_other(
                "s1",
                "call_progress",
                json!({
                    "content": {
                        "_meta": { "harn": { "visible_delta": "tok" } }
                    }
                })
            ),
            false,
        ),
        RenderRequest::Coalesced
    );
    // bc#9801: the whole-text projection alone is what the transcript applies,
    // so it must repaint even with no delta beside it.
    assert_eq!(
        render_request_for_event(
            &session_update_other(
                "s1",
                "call_progress",
                json!({ "content": { "toolCallId": "c1", "visible_text": "whole text" } })
            ),
            false,
        ),
        RenderRequest::Coalesced
    );
    assert_eq!(
        render_request_for_event(
            &RenderEvent::SkillActivated {
                session_id: "s1".to_string(),
                name: "zsh-scripting".to_string(),
                iteration: 1,
                reason: Some("fixture".to_string()),
            },
            false,
        ),
        RenderRequest::Coalesced
    );
    assert_eq!(
        render_request_for_event(
            &RenderEvent::StanceTransition {
                session_id: "s1".to_string(),
                phase: "armed".to_string(),
                escape_tool: "request_write_access".to_string(),
                allowed_tools: vec!["look".to_string()],
                justification: None,
                consent: None,
                reason: Some("read-only task".to_string()),
            },
            false,
        ),
        RenderRequest::Coalesced
    );
    assert_eq!(
        render_request_for_event(
            &RenderEvent::AgentThoughtChunk {
                session_id: "s1".to_string(),
                text: "hidden".to_string()
            },
            false,
        ),
        RenderRequest::None
    );
}

#[test]
fn finish_turn_arms_a_settle_repaint() {
    // A settled turn folds the full text + adopted totals into state, then
    // owes the render loop one unconditional terminal paint so the screen can
    // never keep a truncated coalesced frame while state holds the full text.
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.timeline.begin_streaming();
    app.timeline
        .set_streaming_text("The directory listing shows the first two files are:");
    app.runtime
        .sync_usage_totals_from_turn(1200, 55, 0, 0, 0.01);

    let finished = apply_render_event(&mut app, &decode_frame(&response_frame(7)));

    assert!(finished, "a matching Response settles the active turn");
    assert!(
        app.settle_repaint_armed,
        "a settled turn owes the loop one terminal repaint"
    );
    assert!(!app.timeline.is_streaming(), "streaming bubble finalized");
    assert_eq!(app.runtime.usage().output_tokens, 55);
}

#[tokio::test(flavor = "current_thread")]
async fn settled_turn_final_paint_reflects_full_state() {
    use std::cell::RefCell;
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel();
    drop(key_tx);
    let (frame_tx, mut frame_rx) = mpsc::unbounded_channel();
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    // Totals as if an iteration_end had been adopted this turn.
    app.runtime
        .sync_usage_totals_from_turn(1200, 55, 0, 0, 0.01);

    // A partial first chunk, then the full cumulative text, then the terminal
    // Response — the observed truncation repro (partial tail on screen while
    // state holds the full answer).
    let partial = "The directory listing shows the first two files are:";
    let full = "The directory listing shows the first two files are:\n\n1. doc.go\n2. errors.go";
    frame_tx.send(agent_message_chunk_frame(partial)).unwrap();
    frame_tx.send(agent_message_chunk_frame(full)).unwrap();
    frame_tx.send(response_frame(7)).unwrap();
    drop(frame_tx);

    let painted: RefCell<Vec<(String, u64)>> = RefCell::new(Vec::new());
    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |a| {
                let text = a
                    .timeline
                    .messages()
                    .find(|message| matches!(message.role, MessageRole::Assistant))
                    .map(|message| message.text.clone())
                    .unwrap_or_default();
                painted
                    .borrow_mut()
                    .push((text, a.runtime.usage().output_tokens));
                Ok(())
            },
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    let painted = painted.into_inner();
    let last = painted.last().expect("at least one paint");
    assert_eq!(
        last.0, full,
        "final paint shows the full settled message, not the truncated first chunk"
    );
    assert_eq!(last.1, 55, "final paint shows the settled token total");
    assert!(
        !app.settle_repaint_armed,
        "the loop consumed the settle repaint armed by finish_turn"
    );
}

fn agent_message_chunk_frame(text: &str) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "s1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {
                    "type": "text",
                    "text": text,
                    "_meta": { "harn": { "visible_text": text } }
                }
            }
        }
    })
    .to_string()
}

fn response_frame(id: u64) -> String {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": {}
    })
    .to_string()
}

/// The loop is what keeps the control endpoint honest, so the loop is what
/// this enters.
///
/// The sibling tests for this behaviour call the sync directly, which proves
/// the mapping and nothing about whether anything calls it. Deleting the call
/// from the loop leaves those green and leaves the defect in place, so this
/// case exists to fail on exactly that.
#[tokio::test]
async fn the_loop_publishes_the_sessions_turn_state_to_the_control_endpoint() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = LocalHostResponder::new();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel::<AppInput>();
    let (_frame_tx, mut frame_rx) = mpsc::unbounded_channel::<String>();

    let project = tempfile::TempDir::new().expect("tempdir");
    // The product's own chooser. A socket inside the TempDir overran the
    // 103-byte ceiling under a CI runner's long TMPDIR (#9290).
    let socket = burin_tui_host::session_control_endpoint::socket_path_for_process();
    let handle = burin_tui_headless::control_socket::bind(&socket).expect("bind");
    let mut binding =
        crate::core::SessionControlBinding::new(project.path(), &socket, handle.clone());
    binding.adopt("sess-1").expect("publish");

    let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    app.session_control = Some(binding);
    // The measured starting point. Adopting publishes `running`, which is the
    // state being corrected, so this cannot pass by nothing ever saying it.
    assert_eq!(handle.status().state, "running");
    assert!(!app.is_turn_active());

    // No keys and no turn: the loop makes a pass and exits.
    drop(key_tx);
    timeout(
        Duration::from_secs(2),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &keymap,
            &responder,
            |_| Ok(()),
        ),
    )
    .await
    .expect("loop exits")
    .expect("run core");

    assert_eq!(
        handle.status().state,
        "idle",
        "the loop never published the session's turn state, so a controller \
         still reads live work on an idle session"
    );
    drop(handle);
    let _ = std::fs::remove_file(&socket);
}
