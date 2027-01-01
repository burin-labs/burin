//! One decision shows one card, and "Allow for this session" covers only the
//! exact command the person saw (bc#9629).

use super::super::actions::{apply_action, resolve_key, Action};
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_input::{ChordResolver, KeyMap};
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};

fn deliver_consent(
    app: &mut App,
    transport: &ChannelTransport,
    id: u64,
    command: &str,
    risk_labels: &[&str],
) {
    let responder = burin_tui_engine::LocalHostResponder::new();
    let frame = json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "host/call",
        "params": {
            "name": "permission.request",
            "args": {
                "tool": "run",
                "command": command,
                "risk_labels": risk_labels,
                "reason": "command requires approval",
            }
        }
    })
    .to_string();
    handle_frame(app, transport, &responder, true, &frame, &mut |_| Ok(())).expect("consent frame");
    app.keys_ignored_since = None; // the card's first half second is over
}

fn allow_for_this_session(app: &mut App, transport: &ChannelTransport) {
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let event = KeyEvent::new(KeyCode::Char('a'), KeyModifiers::CONTROL);
    let action = resolve_key(app, &mut resolver, event);
    assert_eq!(action, Action::ApprovalAccelerator('a'));
    apply_action(app, transport, action).expect("allow for this session");
}

fn approved(reply: &Value) -> bool {
    reply["result"]["approved"] == json!(true)
}

fn deliver_card(app: &mut App, transport: &ChannelTransport, id: u64, command: &str) {
    let responder = burin_tui_engine::LocalHostResponder::new();
    let frame = json!({
        "jsonrpc": "2.0",
        "id": id,
        "method": "session/request_permission",
        "params": {
            "sessionId": "session",
            "toolCall": {
                "toolCallId": format!("call-{id}"),
                "title": "run",
                "kind": "execute",
                "rawInput": { "command": command },
                "_meta": { "harn": { "toolName": "run" } }
            },
            "options": [
                { "optionId": "allow", "name": "Allow", "kind": "allow_once" },
                { "optionId": "reject", "name": "Reject", "kind": "reject_once" }
            ]
        }
    })
    .to_string();
    handle_frame(app, transport, &responder, true, &frame, &mut |_| Ok(())).expect("card frame");
    app.keys_ignored_since = None; // the card's first half second is over
}

#[test]
fn a_session_grant_answers_only_its_exact_command() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);

    deliver_consent(
        &mut app,
        &transport,
        1,
        "npm install left-pad",
        &["package_install"],
    );
    assert!(app.approval.is_some(), "the first consent asks");
    allow_for_this_session(&mut app, &transport);
    assert!(approved(&req_rx.try_recv().expect("first reply")));

    deliver_consent(
        &mut app,
        &transport,
        2,
        "npm install left-pad",
        &["package_install"],
    );
    assert!(app.approval.is_none(), "the same command is remembered");
    assert!(approved(&req_rx.try_recv().expect("second reply")));

    // The same risk on a command the person never saw must still ask.
    deliver_consent(
        &mut app,
        &transport,
        3,
        "npm install lodash",
        &["package_install"],
    );
    assert!(
        req_rx.try_recv().is_err(),
        "another command must not be answered without the person"
    );
    assert!(app.approval.is_some(), "another command parks its own card");
}

#[test]
fn a_session_grant_on_the_tool_card_quiets_both_cards_for_that_command() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let command = "printf x >> first.txt";

    deliver_card(&mut app, &transport, 1, command);
    assert!(app.approval.is_some(), "the first call asks");
    allow_for_this_session(&mut app, &transport);
    assert_eq!(
        req_rx.try_recv().expect("card reply")["result"]["outcome"]["optionId"],
        json!("allow")
    );

    deliver_consent(&mut app, &transport, 2, command, &["write_intent"]);
    assert!(app.approval.is_none(), "one decision shows one card");
    assert!(approved(&req_rx.try_recv().expect("gate reply")));

    deliver_card(&mut app, &transport, 3, command);
    assert!(app.approval.is_none(), "the repeat does not ask");
    assert_eq!(
        req_rx.try_recv().expect("repeat reply")["result"]["outcome"]["optionId"],
        json!("allow")
    );

    let longer = "printf x >> first.txt; sudo -n true";
    deliver_card(&mut app, &transport, 4, longer);
    assert!(app.approval.is_some(), "a longer command asks");
}

#[test]
fn a_card_approval_answers_its_own_gate_once() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let command = "printf x >> first.txt";
    app.note_card_approval("call-1", "run", command);

    deliver_consent(&mut app, &transport, 1, "sudo make install", &["sudo"]);
    assert!(app.approval.is_some(), "another command's gate still asks");
    app.approval = None;
    assert!(req_rx.try_recv().is_err());

    deliver_consent(&mut app, &transport, 2, command, &["write_intent"]);
    assert!(app.approval.is_none(), "its own gate is answered");
    assert!(approved(&req_rx.try_recv().expect("gate reply")));

    deliver_consent(&mut app, &transport, 3, command, &["write_intent"]);
    assert!(app.approval.is_some(), "the answer is used once");
}

#[test]
fn two_identical_cards_each_answer_their_own_gate() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let command = "printf x >> first.txt";
    app.note_card_approval("call-1", "run", command);
    app.note_card_approval("call-2", "run", command);

    for id in [1, 2] {
        deliver_consent(&mut app, &transport, id, command, &["write_intent"]);
        assert!(app.approval.is_none(), "gate {id} is answered");
        assert!(approved(&req_rx.try_recv().expect("gate reply")));
    }
    deliver_consent(&mut app, &transport, 3, command, &["write_intent"]);
    assert!(app.approval.is_some(), "a third call was never approved");
}

#[test]
fn a_call_that_ended_before_its_gate_leaves_no_approval_behind() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let command = "printf x >> first.txt";
    app.note_card_approval("call-1", "run", command);

    let ended = json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "session",
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": "call-1",
                "title": "run",
                "status": "failed",
            }
        }
    })
    .to_string();
    super::super::events::apply_render_event(&mut app, &burin_tui_engine::decode_frame(&ended));

    deliver_consent(&mut app, &transport, 1, command, &["write_intent"]);
    assert!(app.approval.is_some(), "the later call asks for itself");
}

#[test]
fn a_finished_turn_leaves_no_approval_behind() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let command = "printf x >> first.txt";
    app.note_card_approval("call-1", "run", command);

    app.take_turn_identity();
    app.active_prompt_id = Some(6);

    deliver_consent(&mut app, &transport, 1, command, &["write_intent"]);
    assert!(app.approval.is_some(), "a later turn asks for itself");
}

#[test]
fn another_tools_card_does_not_answer_a_run_gate() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    let command = "printf x >> first.txt";
    app.note_card_approval("call-1", "deploy", command);

    deliver_consent(&mut app, &transport, 1, command, &["write_intent"]);
    assert!(app.approval.is_some(), "the card approved another tool");
}

#[test]
fn a_session_grant_treats_glob_characters_literally() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    app.remember_session_command("run", "rm *.txt");

    deliver_consent(&mut app, &transport, 1, "rm secrets.txt", &["write_intent"]);
    assert!(
        app.approval.is_some(),
        "a command the glob would match asks"
    );
    app.approval = None;
    assert!(req_rx.try_recv().is_err());

    deliver_consent(&mut app, &transport, 2, "rm *.txt", &["write_intent"]);
    assert!(app.approval.is_none(), "the exact command is remembered");
    assert!(approved(&req_rx.try_recv().expect("gate reply")));
}

#[test]
fn forgetting_one_tools_commands_keeps_other_tools() {
    let mut app = App::new();
    app.remember_session_command("run", "make test");
    app.remember_session_command("exec", "make lint");

    app.forget_session_commands("run");

    assert_eq!(app.session_command_rules.len(), 1);
    assert!(app.session_command_rules[0].r#match.is_for_tool("exec"));
}

#[test]
fn allowing_a_plain_run_does_not_approve_a_risky_consent() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    // What "Allow for this session" on an ordinary `run` card records.
    app.session_allowed_tools.insert("run".to_string());

    deliver_consent(&mut app, &transport, 7, "sudo make install", &["sudo"]);
    assert!(
        req_rx.try_recv().is_err(),
        "a sudo consent is not pre-approved"
    );
    assert!(app.approval.is_some(), "a sudo consent asks");
}
