//! The pre-turn Git checkpoint must not be taken on the input/render thread.
//!
//! `create_checkpoint` shells out to Git across the whole worktree — measured
//! at roughly two seconds on the Burin checkout, and unbounded whenever another
//! Burin process holds the checkpoint lock or retention trims the store with
//! `git gc`. Run inline from `submit_prompt`, that is exactly how long the
//! keyboard and the screen are dead after the user presses Enter.

use std::time::{Duration, Instant};

use burin_tui_state::AgentStatus;

use burin_tui_engine::ChannelTransport;
use burin_tui_input::KeyMap;
use serde_json::Value;
use tokio::sync::mpsc;
use tokio::time::timeout;

use super::super::actions::{apply_action, submit_prompt, Action};
use super::super::runtime::handle_frame;
use super::super::{
    run_core, App, AppInput, BackgroundUpdate, PendingCommandResponse, PromptCheckpointOutcome,
};
use super::slash_model::init_git_repo;
use super::NullResponder;

fn app_in_repo(repo: &std::path::Path) -> App {
    let mut app = App::new_with_project_root(repo.to_string_lossy().into_owned());
    app.session_id = Some("sess-checkpoint".to_string());
    app
}

/// The ticket of the prompt currently parked on its checkpoint.
fn parked_ticket(app: &App) -> u64 {
    app.pending_checkpoint_submission
        .as_ref()
        .expect("a prompt is parked")
        .ticket
}

/// How many user bubbles on the transcript carry exactly `text`.
fn user_bubbles(app: &App, text: &str) -> usize {
    app.timeline
        .iter()
        .filter(|item| {
            matches!(&item.kind, burin_tui_state::TimelineKind::Message(message)
                if message.role == burin_tui_state::MessageRole::User && message.text == text)
        })
        .count()
}

/// Answer the newest save request, as the frame loop does.
fn answer_save(app: &mut App, result: Value) {
    let id = app
        .pending_command_responses
        .iter()
        .filter(|(_, pending)| matches!(pending, PendingCommandResponse::SavePrompt { .. }))
        .map(|(id, _)| *id)
        .max()
        .expect("the message was sent to be stored");
    assert!(app.handle_command_response(&Value::from(id), &result));
}

/// Press Enter in a session whose history cannot take the message early, so
/// Burin alone holds it until its checkpoint lands.
fn submit_unstored(app: &mut App, transport: &ChannelTransport) {
    submit_prompt(app, transport).expect("submit");
    answer_save(app, serde_json::json!({"saved": false}));
}

fn submit_stored(app: &mut App, transport: &ChannelTransport) {
    submit_prompt(app, transport).expect("submit");
    answer_save(app, serde_json::json!({"saved": true, "messageIndex": 0}));
}

/// The parameters of every request with `method`, oldest first.
fn sent_params(rx: &mut mpsc::UnboundedReceiver<Value>, method: &str) -> Vec<Value> {
    let mut sent = Vec::new();
    while let Ok(frame) = rx.try_recv() {
        if frame["method"] == method {
            sent.push(frame["params"].clone());
        }
    }
    sent
}

fn sent_methods(rx: &mut mpsc::UnboundedReceiver<Value>) -> Vec<String> {
    let mut methods = Vec::new();
    while let Ok(frame) = rx.try_recv() {
        if let Some(method) = frame.get("method").and_then(Value::as_str) {
            methods.push(method.to_string());
        }
    }
    methods
}

/// The falsifier for the freeze the founder reported after pressing Enter: on
/// the inline implementation this call does not return until Git has finished,
/// and the prompt is already on the wire when it does. Here it must return with
/// the prompt parked and nothing sent yet.
#[test]
fn a_checkpointed_submit_returns_before_the_prompt_is_sent() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");

    submit_prompt(&mut app, &transport).expect("submit");

    assert!(
        app.pending_checkpoint_submission.is_some(),
        "the prompt must be parked while the checkpoint runs off the loop"
    );
    assert!(
        !sent_methods(&mut request_rx)
            .iter()
            .any(|method| method == "session/prompt"),
        "no prompt may reach the engine before its checkpoint resolves"
    );
    assert!(
        app.composer.is_empty(),
        "the composer clears on submit, as it always has"
    );
    let checkpoint_rows = app
        .timeline
        .iter()
        .filter(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => {
                notice.text.contains("safety checkpoint")
            }
            _ => false,
        })
        .count();
    assert_eq!(
        checkpoint_rows, 0,
        "a routine checkpoint shows in the status bar only, never as a transcript row"
    );
}

#[test]
fn routine_checkpoint_does_not_announce_internal_save_activity() {
    let repo = init_git_repo();
    let (transport, _) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_prompt(&mut app, &transport).expect("submit");

    assert!(app.pending_checkpoint_submission.is_some());
    let running = app
        .runtime
        .running_header(Instant::now())
        .expect("turn is working");
    assert_eq!(
        running.phase, None,
        "ordinary preparation stays in the generic working state"
    );
    assert!(
        app.notice_text().is_none(),
        "routine checkpoint should not add a status notice"
    );
}

/// A second Enter while the first prompt is still parked keeps the newly typed
/// text instead of silently stacking a second parked prompt.
#[test]
fn a_second_submit_while_parked_keeps_the_composer_text() {
    let repo = init_git_repo();
    let (transport, _request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("first");
    submit_prompt(&mut app, &transport).expect("first submit");

    app.composer.set_text("second");
    submit_prompt(&mut app, &transport).expect("second submit");

    assert_eq!(app.composer.text(), "second");
    assert_eq!(user_bubbles(&app, "first"), 1);
    assert_eq!(user_bubbles(&app, "second"), 0, "no orphan bubble");
}

/// Enter, Esc, Enter before the first checkpoint worker finishes. Esc cannot
/// stop that worker, so its result lands while the second prompt is parked on
/// a checkpoint of its own. It must not release the second prompt early, or
/// withdraw it if the first checkpoint failed; only the second worker's result
/// may.
#[test]
fn a_cancelled_prompts_late_checkpoint_does_not_release_the_next_prompt() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("first");
    submit_unstored(&mut app, &transport);
    let first = parked_ticket(&app);
    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");
    app.composer.set_text("second");
    submit_unstored(&mut app, &transport);
    let second = parked_ticket(&app);

    for stale in [
        PromptCheckpointOutcome::Failed("git exploded".to_string()),
        PromptCheckpointOutcome::Created("ckpt-first".to_string()),
    ] {
        super::super::actions::deliver_pending_checkpoint_submission(
            &mut app, &transport, first, stale,
        )
        .expect("stale result");
        assert_eq!(parked_ticket(&app), second, "still waiting on its own");
        assert_eq!(user_bubbles(&app, "second"), 1);
        assert_eq!(app.runtime.status(), AgentStatus::Running);
        assert!(!sent_methods(&mut request_rx)
            .iter()
            .any(|method| method == "session/prompt"));
    }

    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        second,
        PromptCheckpointOutcome::Created("ckpt-second".to_string()),
    )
    .expect("own result");

    assert!(app.pending_checkpoint_submission.is_none());
    assert_eq!(
        sent_methods(&mut request_rx)
            .iter()
            .filter(|method| *method == "session/prompt")
            .count(),
        1
    );
    assert_eq!(user_bubbles(&app, "first"), 0);
    assert_eq!(user_bubbles(&app, "second"), 1);
    assert_eq!(
        app.overlay_data.review.run_checkpoint_id(),
        Some("ckpt-second"),
        "the run's undo point is its own checkpoint"
    );
}

/// Esc during the checkpoint window is a real control, not decoration: the
/// prompt is dropped and the text comes back so the user has not lost it.
#[test]
fn esc_discards_a_prompt_parked_on_its_checkpoint() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_unstored(&mut app, &transport);

    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

    assert!(app.pending_checkpoint_submission.is_none());
    assert_eq!(app.composer.text(), "run the tests");
    assert_eq!(
        user_bubbles(&app, "run the tests"),
        0,
        "the early echo is withdrawn"
    );
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(!sent_methods(&mut request_rx)
        .iter()
        .any(|method| method == "session/prompt"));
}

/// Quitting while a prompt is parked withdraws it without cancelling unrelated
/// background work in the session.
#[test]
fn quit_withdraws_a_parked_prompt_without_cancelling_the_session() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_unstored(&mut app, &transport);
    assert_eq!(sent_methods(&mut request_rx), ["session/save_prompt"]);

    app.request_quit(&transport);

    assert!(app.should_quit);
    assert!(app.pending_checkpoint_submission.is_none());
    assert_eq!(app.composer.text(), "run the tests");
    assert!(
        sent_methods(&mut request_rx).is_empty(),
        "a prompt that never reached Harn cannot cancel unrelated session work"
    );
}

/// A command deferred behind a parked prompt comes back with that prompt,
/// rather than running at the terminal boundary of a later turn.
#[test]
fn esc_hands_back_a_command_queued_behind_a_parked_prompt() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_unstored(&mut app, &transport);
    assert_eq!(sent_methods(&mut request_rx), ["session/save_prompt"]);

    let notice = super::run_command(&mut app, &transport, "/compact")
        .expect("compact dispatches")
        .expect("queued notice");
    assert_eq!(notice, "Queued /compact to run after this turn.");
    assert!(app.deferred_conversation_command.is_some());

    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

    assert!(app.pending_checkpoint_submission.is_none());
    assert!(app.take_deferred_conversation_command().is_none());
    assert_eq!(
        app.ui.notice().map(|notice| notice.text.clone()),
        Some("Message cancelled before it was sent.".to_string())
    );
    assert_eq!(app.composer.text(), "run the tests\n\n/compact");

    // A later turn reaching its terminal frame must not release the old command.
    app.ignore_late_turn_frames = false;
    app.active_prompt_id = Some(99);
    app.runtime.set_status(AgentStatus::Running);
    let terminal = serde_json::json!({
        "jsonrpc": "2.0",
        "id": 99,
        "result": { "stopReason": "end_turn" }
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &NullResponder,
        false,
        &terminal,
        &mut |_| Ok(()),
    )
    .expect("later turn terminal frame");
    assert!(sent_methods(&mut request_rx).is_empty());
}

/// Esc puts the parked prompt and its image in front of a draft typed while
/// the checkpoint ran, and overwrites neither.
#[test]
fn esc_keeps_a_draft_typed_while_the_checkpoint_ran() {
    let repo = init_git_repo();
    let (transport, _request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    app.composer
        .attach_image("image/png", "AAAA", 3, "clipboard");
    submit_unstored(&mut app, &transport);
    app.composer.set_text("and then lint");

    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

    assert!(app.pending_checkpoint_submission.is_none());
    assert_eq!(app.composer.text(), "run the tests\n\nand then lint");
    assert_eq!(app.composer.images().len(), 1);
    assert_eq!(user_bubbles(&app, "run the tests"), 0);
}

/// A parked prompt already holds the session: its bubble is up and its clock
/// runs, and its worker will send it to whatever session is current when the
/// checkpoint lands. So a session switch waits for it, and a lifecycle
/// interrupt (remote cancel, quit) withdraws it rather than leaving it to be
/// sent afterwards.
#[test]
fn a_parked_prompt_holds_the_session_until_it_is_sent_or_withdrawn() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.session_load_supported = true;
    app.composer.set_text("run the tests");
    submit_unstored(&mut app, &transport);
    assert!(app.turn_in_flight());

    app.request_session_load(&transport, "sess-other", "other")
        .expect("load request");

    assert_eq!(app.session_id.as_deref(), Some("sess-checkpoint"));
    assert!(!sent_methods(&mut request_rx)
        .iter()
        .any(|method| method == "session/load"));
    assert!(app.pending_checkpoint_submission.is_some());

    // A command-built prompt (`/plan`, a skill) must not jump ahead of it.
    assert!(app.submit_text(&transport, "plan the refactor").is_err());
    assert_eq!(user_bubbles(&app, "plan the refactor"), 0);
    assert!(!sent_methods(&mut request_rx)
        .iter()
        .any(|method| method == "session/prompt"));

    let outcome = app.interrupt_in_flight(&transport).expect("interrupt");

    assert!(outcome.interrupted);
    assert!(!app.turn_in_flight());
    assert_eq!(user_bubbles(&app, "run the tests"), 0);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(!sent_methods(&mut request_rx)
        .iter()
        .any(|method| method == "session/prompt"));
}

/// The real slash dispatcher uses the app's in-flight predicate while a
/// checkpoint is parked, and dispatches normally once the session is idle.
#[test]
fn slash_dispatch_defers_conversation_changes_during_a_parked_checkpoint() {
    let repo = init_git_repo();
    for command in ["/compact", "/apply"] {
        let (transport, mut request_rx) = ChannelTransport::for_test();
        let mut app = app_in_repo(repo.path());
        app.composer.set_text("run the tests");
        submit_unstored(&mut app, &transport);
        assert_eq!(sent_methods(&mut request_rx), ["session/save_prompt"]);

        let notice = super::run_command(&mut app, &transport, command)
            .expect("conversation command dispatches")
            .expect("queued notice");

        assert_eq!(notice, format!("Queued {command} to run after this turn."));
        assert_eq!(
            app.take_deferred_conversation_command()
                .expect("command was queued")
                .name,
            command
        );
        assert!(sent_methods(&mut request_rx).is_empty());
    }

    let (idle_transport, mut idle_request_rx) = ChannelTransport::for_test();
    let mut idle_app = app_in_repo(repo.path());
    super::run_command(&mut idle_app, &idle_transport, "/compact")
        .expect("idle compact dispatches");
    assert!(sent_methods(&mut idle_request_rx)
        .iter()
        .any(|method| method == "session/set_config_option"));
}

/// Retention clearing is exclusive maintenance and must see a parked prompt
/// through the same lifecycle owner as dispatch-time conversation commands.
#[test]
fn retention_clear_refuses_while_checkpoint_is_parked() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_unstored(&mut app, &transport);
    assert_eq!(sent_methods(&mut request_rx), ["session/save_prompt"]);

    let result = super::run_command(&mut app, &transport, "/retention clear confirm");

    assert!(matches!(
        result,
        Err(message) if message.contains("A turn is running. Stop it with /cancel")
    ));
    assert!(app.pending_checkpoint_submission.is_some());
    assert!(sent_methods(&mut request_rx).is_empty());
}

/// The command context answers "is a turn running" from the same owner as
/// every other guard, so `/cancel` withdraws a parked prompt instead of
/// reporting nothing to cancel and letting its worker send it.
#[test]
fn slash_cancel_withdraws_a_parked_prompt() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_unstored(&mut app, &transport);
    assert_eq!(sent_methods(&mut request_rx), ["session/save_prompt"]);

    assert_eq!(
        super::run_command(&mut app, &transport, "/cancel"),
        Ok(None)
    );

    let notice = app.notice_text().unwrap_or_default().to_string();
    assert!(
        notice.starts_with("Message cancelled before it was sent."),
        "{notice}"
    );
    assert!(app.pending_checkpoint_submission.is_none());
    assert_eq!(user_bubbles(&app, "run the tests"), 0);
    assert!(sent_methods(&mut request_rx).is_empty());
}

/// A checkpoint that could not be taken still refuses the turn — the user asked
/// for a safety net and does not have one — but now hands the prompt back
/// instead of eating it.
#[test]
fn a_failed_checkpoint_returns_the_prompt_to_the_composer() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_unstored(&mut app, &transport);

    let ticket = parked_ticket(&app);
    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        ticket,
        PromptCheckpointOutcome::Failed("git exploded".to_string()),
    )
    .expect("deliver failure");

    assert!(app.pending_checkpoint_submission.is_none());
    assert_eq!(app.composer.text(), "run the tests");
    assert_eq!(
        user_bubbles(&app, "run the tests"),
        0,
        "the early echo is withdrawn"
    );
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(!sent_methods(&mut request_rx)
        .iter()
        .any(|method| method == "session/prompt"));
}

/// Enter is answered at once: the prompt is on the transcript and the turn is
/// running before the checkpoint resolves, not a second or two later.
#[test]
fn a_parked_prompt_is_echoed_and_running_before_its_checkpoint_resolves() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");

    submit_prompt(&mut app, &transport).expect("submit");

    assert!(app.pending_checkpoint_submission.is_some());
    assert!(!sent_methods(&mut request_rx)
        .iter()
        .any(|method| method == "session/prompt"));
    assert_eq!(user_bubbles(&app, "run the tests"), 1);
    assert_eq!(app.runtime.status(), AgentStatus::Running);
}

/// Releasing the parked prompt sends it without a second bubble, and the turn
/// clock keeps counting from Enter rather than restarting at the send.
#[test]
fn a_released_prompt_is_not_echoed_twice_and_keeps_its_clock() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_prompt(&mut app, &transport).expect("submit");
    let entered = Instant::now();
    app.runtime.set_running_started_at(entered);

    let ticket = parked_ticket(&app);
    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        ticket,
        PromptCheckpointOutcome::Created("ckpt-1".to_string()),
    )
    .expect("deliver");

    assert!(sent_methods(&mut request_rx)
        .iter()
        .any(|method| method == "session/prompt"));
    assert_eq!(user_bubbles(&app, "run the tests"), 1);
    let header = app
        .runtime
        .running_header(entered + Duration::from_secs(10))
        .expect("the turn is running");
    assert_eq!(header.elapsed, Duration::from_secs(10));
}

/// The loop is what releases the parked prompt, and it does so while continuing
/// to serve input: the `Resize` below is drained from the same `select!` that
/// delivers the checkpoint result.
#[tokio::test(flavor = "current_thread")]
async fn the_loop_releases_the_parked_prompt_and_keeps_serving_input() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let keymap = KeyMap::defaults();
    let (key_tx, key_rx) = mpsc::unbounded_channel();
    let (frame_tx, mut frame_rx) = mpsc::unbounded_channel();
    let (render_tx, mut render_rx) = mpsc::unbounded_channel();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_prompt(&mut app, &transport).expect("submit");
    let updates = app.background_sender();
    let ticket = parked_ticket(&app);

    let drive = async move {
        render_rx.recv().await.expect("initial render");
        key_tx.send(AppInput::Resize).expect("resize input");
        render_rx
            .recv()
            .await
            .expect("input is served while the checkpoint runs");
        updates
            .send(BackgroundUpdate::PromptCheckpointReady {
                ticket,
                outcome: PromptCheckpointOutcome::Created("ckpt-1".to_string()),
            })
            .expect("checkpoint result");
        loop {
            let frame = request_rx.recv().await.expect("engine frame");
            if frame.get("method").and_then(Value::as_str) == Some("session/prompt") {
                break;
            }
        }
        drop(frame_tx);
        drop(key_tx);
    };

    let responder = NullResponder;
    let run = run_core(
        &mut app,
        &transport,
        key_rx,
        &mut frame_rx,
        &keymap,
        &responder,
        |_| {
            let _ = render_tx.send(());
            Ok(())
        },
    );
    let (result, ()) = timeout(Duration::from_secs(5), async { tokio::join!(run, drive) })
        .await
        .expect("the loop released the parked prompt");
    result.expect("run core");
    assert_eq!(
        app.overlay_data.review.run_checkpoint_id(),
        Some("ckpt-1"),
        "the created checkpoint is the run's undo point"
    );
}

/// Enter, then Burin dies while Git is still at work: the message has to be in
/// the history by then. So the checkpoint may not start before Harn answers.
#[test]
fn the_message_is_stored_before_its_checkpoint_starts() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    let mut updates = app.background_rx.take().expect("background updates");
    app.composer.set_text("run the tests");

    submit_prompt(&mut app, &transport).expect("submit");

    let saved = sent_params(&mut request_rx, "session/save_prompt");
    assert_eq!(saved.len(), 1);
    assert_eq!(saved[0]["prompt"][0]["text"], "run the tests");
    std::thread::sleep(Duration::from_millis(300));
    assert!(updates.try_recv().is_err(), "no checkpoint before the save");

    answer_save(
        &mut app,
        serde_json::json!({"saved": true, "messageIndex": 0}),
    );
    settle_until_checkpoint(&mut app, &transport, &mut updates);

    let prompts = sent_params(&mut request_rx, "session/prompt");
    assert_eq!(prompts.len(), 1);
    assert_eq!(prompts[0]["messageId"], saved[0]["messageId"]);
    assert_eq!(user_bubbles(&app, "run the tests"), 1);
}

/// Apply background updates until the checkpoint has reported.
fn settle_until_checkpoint(
    app: &mut App,
    transport: &ChannelTransport,
    updates: &mut mpsc::UnboundedReceiver<BackgroundUpdate>,
) {
    loop {
        let update = updates.blocking_recv().expect("a background update");
        let last = matches!(update, BackgroundUpdate::PromptCheckpointReady { .. });
        super::super::runtime::handle_background_update(app, transport, update)
            .expect("apply the update");
        if last {
            return;
        }
    }
}

/// Harn never answers the save: the turn still goes out, asking for the same
/// save under the same id. An answer that comes after all starts nothing twice.
#[test]
fn a_save_nobody_answers_does_not_hold_the_message() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    let mut updates = app.background_rx.take().expect("background updates");
    app.composer.set_text("run the tests");
    submit_prompt(&mut app, &transport).expect("submit");
    let saved = sent_params(&mut request_rx, "session/save_prompt");

    let overdue = updates.blocking_recv().expect("the limit passed");
    assert!(matches!(
        overdue,
        BackgroundUpdate::PromptSaveOverdue { .. }
    ));
    app.apply_background_update(overdue);
    answer_save(
        &mut app,
        serde_json::json!({"saved": true, "messageIndex": 0}),
    );
    settle_until_checkpoint(&mut app, &transport, &mut updates);

    let prompts = sent_params(&mut request_rx, "session/prompt");
    assert_eq!(prompts.len(), 1);
    assert_eq!(prompts[0]["messageId"], saved[0]["messageId"]);
    assert_eq!(prompts[0]["saveOnArrival"], true);
    assert_eq!(user_bubbles(&app, "run the tests"), 1);
    std::thread::sleep(Duration::from_millis(300));
    assert!(updates.try_recv().is_err(), "one checkpoint only");
}

/// The checkpoint fails before Harn answers the save, then Harn refuses it. No
/// history holds the message, so it may not stay as one that can be retried.
#[test]
fn a_save_refused_after_the_checkpoint_failed_returns_the_image() {
    let repo = init_git_repo();
    let (transport, _request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer
        .attach_image("image/png", "AAAA", 3, "clipboard");
    let label = app.composer.image_strip_label();
    submit_prompt(&mut app, &transport).expect("submit");
    let ticket = parked_ticket(&app);
    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        ticket,
        PromptCheckpointOutcome::Failed("git exploded".to_string()),
    )
    .expect("deliver failure");
    assert_eq!(user_bubbles(&app, &label), 1);

    answer_save(&mut app, serde_json::json!({"saved": false}));

    assert_eq!(user_bubbles(&app, &label), 0);
    assert_eq!(app.composer.text(), "");
    assert_eq!(app.composer.images().len(), 1);
    assert_eq!(app.composer.images()[0].data_base64, "AAAA");
    assert!(!app.view().unanswered);
}

/// A prompt that could not be sent leaves no turn behind, whether it is new or
/// tried again: the app may not stay "working" on nothing.
#[test]
fn a_prompt_that_cannot_be_sent_ends_its_turn() {
    for again in [false, true] {
        let (transport, request_rx) = ChannelTransport::for_test();
        drop(request_rx);
        let mut app = App::new();
        app.session_id = Some("sess-1".to_string());
        let sent = if again {
            let echoed = app
                .timeline
                .append_message(burin_tui_state::MessageRole::User, "hello");
            app.send_prompt_again(&transport, "hello", &echoed, "m1", app.runtime.mode())
        } else {
            let blocks = vec![serde_json::json!({"type": "text", "text": "hello"})];
            app.submit_prompt_blocks(&transport, "hello", blocks)
        };
        assert!(sent.is_err(), "the engine is gone");
        assert!(!app.turn_in_flight());
        assert_eq!(app.runtime.status(), AgentStatus::Idle);
    }
}

/// Esc takes a stored message back: the text returns only once Harn has removed
/// it, so the model never reads two versions. Without that, it stays.
#[test]
fn esc_takes_a_stored_message_out_of_the_history_first() {
    let repo = init_git_repo();
    for removed in [Some(true), Some(false), None] {
        let (transport, mut request_rx) = ChannelTransport::for_test();
        let mut app = app_in_repo(repo.path());
        app.composer.set_text("run the tests");
        app.composer
            .attach_image("image/png", "AAAA", 3, "clipboard");
        submit_stored(&mut app, &transport);
        let ticket = parked_ticket(&app);

        let stored = sent_params(&mut request_rx, "session/save_prompt");
        assert_eq!(stored.len(), 1);
        assert!(stored[0]["messageId"].is_string());
        apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");
        let truncated = sent_params(&mut request_rx, "session/truncate");
        assert_eq!(truncated.len(), 1);
        assert_eq!(truncated[0]["messageId"], stored[0]["messageId"]);
        assert!(truncated[0].get("keepFirst").is_none());
        assert_eq!(app.composer.text(), "");
        assert_eq!(user_bubbles(&app, "run the tests"), 1);
        let request = app
            .pending_command_responses
            .iter()
            .find(|(_, pending)| matches!(pending, PendingCommandResponse::TakeBackPrompt { .. }))
            .map(|(id, _)| Value::from(*id))
            .expect("the removal is pending");
        match removed {
            Some(true) => {
                app.handle_command_response(&request, &serde_json::json!({}));
            }
            Some(false) => {
                app.handle_command_error(&request, "the store is busy", None);
            }
            None => app.apply_background_update(BackgroundUpdate::PromptTakeBackOverdue { ticket }),
        }

        let gone = removed == Some(true);
        assert_eq!(app.composer.text(), if gone { "run the tests" } else { "" });
        assert_eq!(user_bubbles(&app, "run the tests"), usize::from(!gone));
        assert_eq!(app.view().unanswered, !gone);
        assert!(!app.turn_in_flight());

        // An answer that comes too late still says what the history holds.
        if removed.is_none() {
            app.composer.set_text("and then lint");
            app.composer
                .attach_image("image/png", "BBBB", 3, "clipboard");
            app.handle_command_response(&request, &serde_json::json!({}));
            assert_eq!(user_bubbles(&app, "run the tests"), 0);
            assert_eq!(app.composer.text(), "run the tests\n\nand then lint");
            assert_eq!(app.composer.images().len(), 2);
            assert_eq!(app.composer.images()[0].data_base64, "AAAA");
            assert_eq!(app.composer.images()[1].data_base64, "BBBB");
        }
    }
}

/// Esc, then another conversation opens before Harn answers the save. The place
/// it names belongs to the first one, so nothing may be cut from the second.
#[test]
fn a_late_answer_never_cuts_another_conversation() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_prompt(&mut app, &transport).expect("submit");
    apply_action(&mut app, &transport, Action::CancelTurn).expect("cancel");

    app.session_id = Some("sess-other".to_string());
    answer_save(
        &mut app,
        serde_json::json!({"saved": true, "messageIndex": 0}),
    );
    app.request_prompt_take_back(&transport);

    assert!(sent_params(&mut request_rx, "session/truncate").is_empty());
    assert!(!app.turn_in_flight());
}

/// A stored message whose checkpoint failed stays and can be sent again. Harn
/// has its content, so the retry carries only its id.
#[test]
fn retry_continues_a_stored_message_under_its_id() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_stored(&mut app, &transport);
    let stored = sent_params(&mut request_rx, "session/save_prompt");
    let ticket = parked_ticket(&app);
    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        ticket,
        PromptCheckpointOutcome::Failed("git exploded".to_string()),
    )
    .expect("deliver failure");
    assert_eq!(app.composer.text(), "");
    assert!(app.view().unanswered);

    assert_eq!(super::run_command(&mut app, &transport, "/retry"), Ok(None));
    assert!(!app.view().unanswered, "the label goes while it is sent");
    super::super::actions::settle_pending_checkpoint_submission(&mut app, &transport)
        .expect("checkpoint");

    let prompts = sent_params(&mut request_rx, "session/prompt");
    assert_eq!(prompts.len(), 1);
    assert_eq!(prompts[0]["messageId"], stored[0]["messageId"]);
    assert_eq!(prompts[0]["prompt"], serde_json::json!([]));
    assert_eq!(user_bubbles(&app, "run the tests"), 1);
}

/// The label belongs to the end of the conversation: an older message with a
/// reply below it never shows it, and there is nothing to retry.
#[test]
fn an_answered_message_cannot_be_sent_again() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    let echoed = app
        .timeline
        .append_message(burin_tui_state::MessageRole::User, "hello");
    app.unanswered_message_id = Some(app.prompt_identity(&echoed));
    assert!(app.view().unanswered);
    app.timeline
        .append_message(burin_tui_state::MessageRole::Assistant, "hi");
    assert!(!app.view().unanswered);

    assert_eq!(super::run_command(&mut app, &transport, "/retry"), Ok(None));

    assert!(sent_methods(&mut request_rx).is_empty());
    assert!(app.pending_checkpoint_submission.is_none());
}

#[test]
fn a_stored_message_survives_a_privacy_restart_without_a_second_copy_in_the_draft() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_stored(&mut app, &transport);
    let ticket = parked_ticket(&app);
    app.hand_back_unsent();
    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        ticket,
        PromptCheckpointOutcome::Created("late".into()),
    )
    .unwrap();
    assert!(app.composer.is_empty());
    assert!(app.view().unanswered);
    assert_eq!(user_bubbles(&app, "run the tests"), 1);
    assert_eq!(sent_methods(&mut request_rx), ["session/save_prompt"]);
}

#[test]
fn esc_during_retry_keeps_the_original_message() {
    let repo = init_git_repo();
    let (transport, mut request_rx) = ChannelTransport::for_test();
    let mut app = app_in_repo(repo.path());
    app.composer.set_text("run the tests");
    submit_stored(&mut app, &transport);
    let ticket = parked_ticket(&app);
    super::super::actions::deliver_pending_checkpoint_submission(
        &mut app,
        &transport,
        ticket,
        PromptCheckpointOutcome::Failed("git failed".to_string()),
    )
    .unwrap();
    assert_eq!(super::run_command(&mut app, &transport, "/retry"), Ok(None));
    assert!(app.turn_in_flight());
    apply_action(&mut app, &transport, Action::CancelTurn).unwrap();
    assert!(app.view().unanswered);
    assert_eq!(user_bubbles(&app, "run the tests"), 1);
    assert!(sent_params(&mut request_rx, "session/truncate").is_empty());
}

#[test]
fn retry_requires_the_message_harn_named_on_load() {
    let mut app = App::new();
    let (transport, mut requests) = ChannelTransport::for_test();
    for waiting in [None, Some("different"), Some("m1")] {
        app.adopt_loaded_session_snapshot(
            "s1",
            &serde_json::json!({"unansweredMessageId": waiting}),
        );
        app.sync_session_inputs(&transport).unwrap();
        if !app.session_inputs_ready() {
            let inputs = requests.try_recv().unwrap();
            assert!(
                app.handle_session_input_event(&burin_tui_engine::RenderEvent::Response {
                    id: inputs["id"].clone(),
                    result: serde_json::json!({"applied": true, "inputs": []}),
                })
            );
        }
        assert!(app.session_inputs_ready());
        let echoed = app
            .timeline
            .append_message(burin_tui_state::MessageRole::User, "hello");
        app.bind_restored_prompt(
            echoed,
            super::super::app::rewind::RewindAnchor::StoreEvent(1),
            Some("m1".to_string()),
        );
        assert_eq!(app.view().unanswered, waiting == Some("m1"));
    }
}
