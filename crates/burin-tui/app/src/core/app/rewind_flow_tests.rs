//! "Conversation and code": files are restored only after the fork loads, and
//! every way the fork can fail leaves files untouched and says so.

use super::*;
use burin_tui_engine::ChannelTransport;
use tokio::sync::mpsc::UnboundedReceiver;

fn boundary(event_id: Option<u64>) -> Value {
    json!({"schema":"harn.canonical_session_boundary.v1", "session_id":"parent",
        "event_id":event_id, "record_hash":event_id.map(|id| format!("hash-{id}"))})
}

fn history() -> Value {
    json!({"tip":boundary(Some(9)), "positions":[
        {"source_event_id":"evt-1", "origin_session_id":"parent",
            "before_boundary":boundary(Some(3)), "boundary":boundary(Some(4))}
    ]})
}

/// An app whose one prompt has a file boundary, after the person chose
/// "Conversation and code". Returns the boundary identity.
fn chose_conversation_and_code(app: &mut App, transport: &ChannelTransport) -> String {
    app.session_id = Some("parent".to_string());
    app.session_load_supported = true;
    let echo = app.timeline.append_message(MessageRole::User, "edit it");
    let identity = app.prompt_identity(&echo);
    app.bind_user_message_anchor(Some(&identity), "evt-1".to_string());
    assert_eq!(app.rewind_to(transport, &echo), Ok(true));
    app.rewind_with_scope(transport, "conversation-and-code")
        .unwrap();
    identity
}

fn drain(requests: &mut UnboundedReceiver<Value>) -> Vec<Value> {
    std::iter::from_fn(|| requests.try_recv().ok()).collect()
}

fn no_restore_was_sent(sent: &[Value]) -> bool {
    sent.iter()
        .all(|request| request["method"] != "session/workspace_checkpoint")
}

#[test]
fn files_are_restored_on_the_loaded_fork_only_after_it_loads() {
    for (inherited, restore_on) in [(true, "child"), (false, "parent")] {
        let (transport, mut requests) = ChannelTransport::for_test();
        let mut app = App::new();
        let identity = chose_conversation_and_code(&mut app, &transport);

        let query = requests.try_recv().unwrap();
        assert_eq!(query["method"], "harn.session_history.boundaries");
        assert!(app.handle_command_response(&query["id"], &history()));
        app.request_queued_canonical_fork(&transport).unwrap();
        let fork = requests.try_recv().unwrap();
        assert_eq!(fork["method"], "session/fork");
        assert_eq!(fork["params"]["inheritWorkspaceCheckpoint"], true);
        let created = json!({"sessionId":"child",
            "workspaceCheckpoint": {"available": inherited}});
        assert!(app.handle_command_response(&fork["id"], &created));
        app.request_queued_fork_to_new_session_load(&transport)
            .unwrap();
        let sent = drain(&mut requests);
        assert_eq!(sent[0]["method"], "session/load");
        assert!(
            no_restore_was_sent(&sent),
            "files wait for the fork to load"
        );

        app.announce_rewind_after_load("child");
        app.request_queued_rewind_restore(&transport).unwrap();
        let restore = requests.try_recv().unwrap();
        assert_eq!(
            restore["params"],
            json!({"sessionId": restore_on, "action": "restore", "boundaryId": identity})
        );
        let receipt = json!({"available": true, "restored": [{"path": "a.txt"}],
            "refused": [], "skipped": [], "failed": [], "irreversible": []});
        assert!(app.handle_command_response(&restore["id"], &receipt));
        let last = app.timeline.messages().last().unwrap().text.clone();
        assert_eq!(last, "Files: Restored 1 file: a.txt.");
    }
}

#[test]
fn a_fork_that_never_starts_leaves_files_untouched_and_says_so() {
    for failure in [
        "history_error",
        "fork_error",
        "draft_typed",
        "fork_send_failed",
    ] {
        let (transport, mut requests) = ChannelTransport::for_test();
        let mut app = App::new();
        chose_conversation_and_code(&mut app, &transport);
        let query = requests.try_recv().unwrap();
        match failure {
            "history_error" => {
                assert!(app.handle_command_error(&query["id"], "store offline", None));
            }
            "fork_send_failed" => {
                assert!(app.handle_command_response(&query["id"], &history()));
                drop(requests);
                app.request_queued_canonical_fork(&transport).unwrap();
                assert!(app
                    .ui
                    .notice()
                    .unwrap()
                    .text
                    .ends_with("Files were not changed."));
                continue;
            }
            _ => {
                assert!(app.handle_command_response(&query["id"], &history()));
                app.request_queued_canonical_fork(&transport).unwrap();
                let fork = requests.try_recv().unwrap();
                if failure == "fork_error" {
                    assert!(app.handle_command_error(&fork["id"], "refused", None));
                } else {
                    app.composer.set_text("new draft");
                    assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
                }
            }
        }
        app.request_queued_fork_to_new_session_load(&transport)
            .unwrap();
        app.announce_rewind_after_load("child");
        app.request_queued_rewind_restore(&transport).unwrap();
        assert!(no_restore_was_sent(&drain(&mut requests)), "{failure}");
        let notice = app.ui.notice().unwrap().text.clone();
        assert!(
            notice.ends_with("Files were not changed."),
            "{failure}: {notice}"
        );
    }
}

/// Rewind to a replayed prompt, which has no file checkpoint, through to its
/// loaded fork, and return every request that sent.
fn rewind_replayed_prompt(
    app: &mut App,
    transport: &ChannelTransport,
    requests: &mut UnboundedReceiver<Value>,
) -> Vec<Value> {
    let replayed = app.timeline.append_message(MessageRole::User, "replayed");
    app.bind_restored_prompt(replayed.clone(), RewindAnchor::StoreEvent(4), None);
    assert_eq!(app.rewind_to(transport, &replayed), Ok(false));
    let query = requests.try_recv().unwrap();
    assert!(app.handle_command_response(&query["id"], &history()));
    app.request_queued_canonical_fork(transport).unwrap();
    let fork = requests.try_recv().unwrap();
    assert!(app.handle_command_response(
        &fork["id"],
        &json!({"sessionId":"child-2",
        "workspaceCheckpoint": {"available": true}})
    ));
    app.request_queued_fork_to_new_session_load(transport)
        .unwrap();
    app.announce_rewind_after_load("child-2");
    app.request_queued_rewind_restore(transport).unwrap();
    drain(requests)
}

#[test]
fn an_abandoned_file_restore_never_rides_along_with_a_later_rewind() {
    for abandoned in ["load_refused", "load_declined"] {
        let (transport, mut requests) = ChannelTransport::for_test();
        let mut app = App::new();
        chose_conversation_and_code(&mut app, &transport);
        let query = requests.try_recv().unwrap();
        assert!(app.handle_command_response(&query["id"], &history()));
        app.request_queued_canonical_fork(&transport).unwrap();
        let fork = requests.try_recv().unwrap();
        assert!(app.handle_command_response(
            &fork["id"],
            &json!({"sessionId":"child",
            "workspaceCheckpoint": {"available": true}})
        ));
        if abandoned == "load_declined" {
            app.session_load_supported = false;
        }
        app.request_queued_fork_to_new_session_load(&transport)
            .unwrap();
        if abandoned == "load_refused" {
            let load = requests.try_recv().unwrap();
            assert_eq!(load["method"], "session/load");
            assert!(app.fail_session_load(&load["id"], -32603, "store offline"));
        }
        app.session_load_supported = true;
        let notice = app.ui.notice().unwrap().text.clone();
        assert!(
            notice.ends_with("Files were not changed."),
            "{abandoned}: {notice}"
        );

        let sent = rewind_replayed_prompt(&mut app, &transport, &mut requests);
        assert!(no_restore_was_sent(&sent), "{abandoned}: {sent:?}");
        let last = app.timeline.messages().last().unwrap().text.clone();
        assert!(last.ends_with(NO_FILE_CHECKPOINT), "{abandoned}: {last}");
    }
}

/// Esc-Esc, opening another conversation, and forking are each refused, and
/// none of them sends a request.
fn assert_picker_refused(app: &mut App, stage: &str) {
    app.open_rewind_picker();
    assert_ne!(app.ui.overlay(), Overlay::RewindPicker, "{stage}");
    assert_eq!(app.ui.notice().unwrap().text, REWIND_IN_FLIGHT, "{stage}");
    let (other, mut sent) = ChannelTransport::for_test();
    app.set_ui_notice(None);
    app.request_session_load(&other, "elsewhere", "Another conversation")
        .unwrap();
    assert_eq!(app.ui.notice().unwrap().text, REWIND_IN_FLIGHT, "{stage}");
    assert_eq!(
        app.request_canonical_fork(&other, false, String::new(), None),
        Err(REWIND_IN_FLIGHT.to_string()),
        "{stage}"
    );
    assert!(sent.try_recv().is_err(), "{stage}");
}

/// A rewind restores files once its fork loads, so until it finishes the
/// conversation cannot change under it.
#[test]
fn a_running_rewind_holds_the_conversation_until_it_finishes() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    chose_conversation_and_code(&mut app, &transport);
    assert_picker_refused(&mut app, "history query");
    let query = requests.try_recv().unwrap();
    assert!(app.handle_command_response(&query["id"], &history()));
    assert_picker_refused(&mut app, "fork queued");
    app.request_queued_canonical_fork(&transport).unwrap();
    assert_picker_refused(&mut app, "fork sent");
    let fork = requests.try_recv().unwrap();
    assert!(app.handle_command_response(
        &fork["id"],
        &json!({"sessionId":"child",
        "workspaceCheckpoint": {"available": true}})
    ));
    assert_picker_refused(&mut app, "load queued");
    app.request_queued_fork_to_new_session_load(&transport)
        .unwrap();
    assert_picker_refused(&mut app, "load sent");
    app.announce_rewind_after_load("child");
    assert_picker_refused(&mut app, "restore queued");
    drain(&mut requests);
    app.request_queued_rewind_restore(&transport).unwrap();
    assert_picker_refused(&mut app, "restore sent");
    let restore = requests.try_recv().unwrap();
    let receipt = json!({"available": true, "restored": [{"path": "a.txt"}],
        "refused": [], "skipped": [], "failed": [], "irreversible": []});
    assert!(app.handle_command_response(&restore["id"], &receipt));
    app.session_id = Some("child".into());
    app.set_ui_notice(None);
    app.open_rewind_picker();
    assert_ne!(
        app.ui.notice().map(|notice| notice.text.as_str()),
        Some(REWIND_IN_FLIGHT)
    );
}

#[test]
fn a_restore_error_is_reported_instead_of_a_pending_receipt() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    chose_conversation_and_code(&mut app, &transport);
    let query = requests.try_recv().unwrap();
    assert!(app.handle_command_response(&query["id"], &history()));
    app.request_queued_canonical_fork(&transport).unwrap();
    let fork = requests.try_recv().unwrap();
    assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
    app.request_queued_fork_to_new_session_load(&transport)
        .unwrap();
    drain(&mut requests);
    app.announce_rewind_after_load("child");
    app.request_queued_rewind_restore(&transport).unwrap();
    let restore = requests.try_recv().unwrap();
    assert!(app.handle_command_error(&restore["id"], "checkpoint store unreadable", None));
    let expected = "Files were not restored: checkpoint store unreadable.";
    assert_eq!(app.timeline.messages().last().unwrap().text, expected);
    assert_eq!(app.ui.notice().unwrap().text, expected);
}

/// Harn writes files before it replies, so a restore whose reply is lost to a
/// replaced connection may have changed files and must not claim it did not.
#[test]
fn a_restore_whose_reply_is_lost_says_files_may_have_changed() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = App::new();
    chose_conversation_and_code(&mut app, &transport);
    let query = requests.try_recv().unwrap();
    assert!(app.handle_command_response(&query["id"], &history()));
    app.request_queued_canonical_fork(&transport).unwrap();
    let fork = requests.try_recv().unwrap();
    assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
    app.request_queued_fork_to_new_session_load(&transport)
        .unwrap();
    drain(&mut requests);
    app.announce_rewind_after_load("child");
    app.request_queued_rewind_restore(&transport).unwrap();
    let restore = requests.try_recv().unwrap();
    assert_eq!(
        restore["params"]["action"], "restore",
        "the restore was dispatched"
    );

    app.retire_pending_command_responses();
    // Startup shows it once the replacing session settles; see live_session.
    app.surface_unconfirmed_restore();

    let last = &app.timeline.messages().last().unwrap().text;
    assert_eq!(last, translate(RESTORE_UNCONFIRMED));
    assert_eq!(
        app.ui.notice().unwrap().text,
        translate(RESTORE_UNCONFIRMED)
    );
    if burin_tui_util::localization::locale() == burin_tui_util::localization::Locale::Ru {
        assert!(last.contains("Некоторые файлы могли измениться"), "{last}");
    }
    assert!(
        !app.timeline
            .messages()
            .any(|message| message.text.starts_with("Files were not restored")),
        "a lost reply never claims files were left alone"
    );
    assert!(
        !app.rewind_in_flight(),
        "the rewind no longer blocks other controls"
    );
    assert!(
        !app.handle_command_response(&restore["id"], &json!({"available": true})),
        "a late reply on the old id is not applied"
    );
}
