use super::super::actions::{apply_action, resolve_key, Action};
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_render::{ApprovalRequest, RenderConfig};
use burin_tui_state::AgentStatus;
use ratatui::backend::TestBackend;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use ratatui::Terminal;
use serde_json::{json, Value};

#[test]
fn approval_modal_routes_unclaimed_keys_through_the_composer() {
    // With an approval modal active (no picker), the dialog keeps only its
    // advertised controls. Every other key follows the normal composer path,
    // so text typed while a decision is pending can also be corrected.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_k", "write", "write a.rs"),
        json!(1),
    );
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('y'))),
        Action::Insert('y')
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Backspace)),
        Action::Edit(super::super::actions::EditOp::Backspace)
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Left)),
        Action::Edit(super::super::actions::EditOp::Left)
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('y'))),
        Action::ApprovalAccelerator('y')
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('n'))),
        Action::ApprovalAccelerator('n')
    );
    // Bare `q` is prose too; Esc is the explicit dismiss affordance.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('q'))),
        Action::Insert('q')
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Enter)),
        Action::ModalConfirm
    );

    for code in [
        KeyCode::Char('a'),
        KeyCode::Char('b'),
        KeyCode::Left,
        KeyCode::Backspace,
    ] {
        let action = resolve_key(&app, &mut resolver, press(code));
        apply_action(&mut app, &transport, action).expect("edit pending follow-up");
    }
    assert_eq!(app.composer.text(), "b");
    assert!(app.approval.is_some(), "editing must not answer the dialog");
}

/// bc#9660: a prompt typed while the spend stop card was up had its Enter
/// taken as the card's answer, and the card's first option raised the cap.
/// Drive the real key path: the Enter is held, the cap is untouched, the card
/// is still waiting, and the prompt is still in the composer.
#[test]
fn a_typed_prompt_enter_never_answers_the_spend_stop_card() {
    use burin_tui_render::spend::stop_card_request;
    use burin_tui_session_core::BudgetCeilingFacts;
    use burin_tui_state::SpendLimits;

    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(9);
    let limits = SpendLimits {
        max_cost_usd: Some(0.03),
        max_tokens: None,
    };
    app.runtime.set_spend_limits(limits);
    park_approval(
        &mut app,
        stop_card_request(
            BudgetCeilingFacts {
                kind: Some("llm_cost_usd".to_string()),
                spent_usd: Some(0.03),
                ..Default::default()
            },
            limits,
        ),
        Value::Null,
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    for c in "keep going".chars() {
        let action = resolve_key(&app, &mut resolver, press(KeyCode::Char(c)));
        apply_action(&mut app, &transport, action).expect("type the prompt");
    }
    let enter = resolve_key(&app, &mut resolver, press(KeyCode::Enter));
    apply_action(&mut app, &transport, enter).expect("press Enter");

    assert_eq!(
        app.runtime.spend_limits().max_cost_usd,
        Some(0.03),
        "cap raised"
    );
    assert!(app.approval.is_some(), "the card must still be waiting");
    assert_eq!(app.composer.text(), "keep going", "the prompt must be kept");
    assert!(
        req_rx.try_recv().is_err(),
        "nothing may be sent: no prompt, no budget re-arm"
    );

    // With the composer empty, Enter answers the card with its default: stop.
    app.composer.clear();
    let enter = resolve_key(&app, &mut resolver, press(KeyCode::Enter));
    apply_action(&mut app, &transport, enter).expect("answer the card");
    assert!(app.approval.is_none());
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(0.03));
}

#[test]
fn approval_modal_toggles_static_description_with_tab() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_d", "write", "write a.rs")
            .with_security_metadata(Some("Static write tool prose".to_string()), false, None),
        json!(1),
    );
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let tab = KeyEvent::new(KeyCode::Tab, KeyModifiers::NONE);
    assert_eq!(
        resolve_key(&app, &mut resolver, tab),
        Action::ApprovalToggleDescription
    );
    assert!(!app.approval.as_ref().unwrap().state.description_expanded());
    apply_action(&mut app, &transport, Action::ApprovalToggleDescription)
        .expect("show description");
    assert!(app.approval.as_ref().unwrap().state.description_expanded());
}

// ---- what the keypress actually sends -----------------------------------
//
// The tests below assert the *wire reply*, not the notice text. The modal is
// the one surface where approve/deny is a human decision rather than policy,
// so a regression that renders "Denied run." while sending an approval — or
// sending nothing at all — has to be caught by reading the reply. Every case
// here holds the request receiver instead of dropping it as `_req_rx`.

/// The ACP options in Harn's own vocabulary, so the ids under assertion are
/// the ones the wire owner supplied rather than client-local placeholders.
/// `reject_always` is included only where the deny-once/deny-always
/// distinction is the thing being tested.
fn wire_options(with_reject_always: bool) -> Value {
    let mut options = vec![
        json!({ "optionId": "allow-once-token", "name": "Allow", "kind": "allow_once" }),
        json!({
            "optionId": "allow-session-token",
            "name": "Allow for this session",
            "kind": "allow_always"
        }),
        json!({ "optionId": "reject-token", "name": "Reject", "kind": "reject_once" }),
    ];
    if with_reject_always {
        options.push(json!({
            "optionId": "reject-always-token",
            "name": "Always reject",
            "kind": "reject_always"
        }));
    }
    Value::Array(options)
}

/// A benign `run` request: it clears the safety floor and carries no ACP
/// locations, so the modal is reached with exactly the offered option set.
fn wire_params(wire_id: u64, request_id: &str, options: &Value) -> Value {
    json!({
        "sessionId": "s1",
        "requestId": request_id,
        "toolCall": {
            "toolCallId": format!("tc-{wire_id}"),
            "title": "run",
            "rawInput": { "command": "cargo build" }
        },
        "options": options
    })
}

/// Feed a real `session/request_permission` host request through the
/// interactive frame handler — the production park path, not a hand-built
/// `PendingApproval`.
fn deliver_request(app: &mut App, transport: &ChannelTransport, params: &Value, wire_id: u64) {
    let responder = burin_tui_engine::LocalHostResponder::new();
    app.active_prompt_id = Some(5);
    let frame = json!({
        "jsonrpc": "2.0",
        "id": wire_id,
        "method": "session/request_permission",
        "params": params
    })
    .to_string();
    handle_frame(app, transport, &responder, true, &frame, &mut |_| Ok(()))
        .expect("permission frame");
    app.keys_ignored_since = None; // the card's first half second is over
}

/// Type `key` at the parked modal, resolving it through the real keymap so the
/// test exercises the keypress rather than the action it is supposed to map to.
fn press_accelerator(app: &mut App, transport: &ChannelTransport, key: char) {
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let event = KeyEvent::new(KeyCode::Char(key), KeyModifiers::CONTROL);
    let action = resolve_key(app, &mut resolver, event);
    assert_eq!(action, Action::ApprovalAccelerator(key));
    apply_action(app, transport, action).expect("apply accelerator");
}

#[test]
fn approval_modal_preserves_typed_follow_up_and_bare_y_does_not_approve() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let options = wire_options(false);
    let params = wire_params(40, "hitl_typed_follow_up", &options);
    let mut app = App::new();
    deliver_request(&mut app, &transport, &params, 40);

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    for key in ['Z', 'X', 'W', 'V', 'y'] {
        let event = KeyEvent::new(KeyCode::Char(key), KeyModifiers::NONE);
        let action = resolve_key(&app, &mut resolver, event);
        assert_eq!(action, Action::Insert(key));
        apply_action(&mut app, &transport, action).expect("apply typed follow-up key");
    }

    assert_eq!(app.composer.text(), "ZXWVy");
    assert!(app.approval.is_some(), "bare y must leave approval pending");
    assert!(
        req_rx.try_recv().is_err(),
        "typing prose must not answer the approval wire"
    );
}

fn selected_option_id(reply: &Value) -> &Value {
    &reply["result"]["outcome"]["optionId"]
}

#[test]
fn deny_keypress_sends_the_one_shot_rejection_outcome_on_the_wire() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let options = wire_options(false);
    let params = wire_params(41, "hitl_deny", &options);
    let mut app = App::new();
    deliver_request(&mut app, &transport, &params, 41);
    assert!(app.approval.is_some(), "the request must park the modal");
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);

    press_accelerator(&mut app, &transport, 'n');

    assert!(app.approval.is_none(), "the modal clears on a decision");
    let reply = req_rx.try_recv().expect("deny must answer the wire");
    assert_eq!(reply["id"], json!(41), "answered on the request's own id");
    // A deny is a *decision*, not an abort: `selected` with the offered
    // one-shot rejection, never `cancelled` (which invites a retry).
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("selected"));
    assert_eq!(selected_option_id(&reply), &json!("reject-token"));
    assert_ne!(
        reply["result"],
        burin_tui_protocol::permission_cancelled_outcome(),
        "a user denial must not read as a cancelled request"
    );
    // The decision is a rejection, not merely "something was sent": it must
    // not be either grant the request also offered.
    assert_ne!(selected_option_id(&reply), &json!("allow-once-token"));
    assert_ne!(selected_option_id(&reply), &json!("allow-session-token"));
    // The modal picks the same option the host picks for a policy denial
    // (bc#6524), so the interactive and automatic paths agree on the wire.
    let fields = match burin_tui_protocol::decode_permission_request(&params) {
        burin_tui_protocol::DecodedPermissionRequest::Valid(fields) => fields,
        invalid => panic!("expected valid permission request, got {invalid:?}"),
    };
    assert_eq!(
        selected_option_id(&reply).as_str(),
        fields.preferred_reject_option_id(),
        "modal deny and host policy denial select the same rejection"
    );
    assert!(
        req_rx.try_recv().is_err(),
        "exactly one reply per permission request"
    );
}

#[test]
fn approve_keypress_sends_the_one_shot_grant_outcome_on_the_wire() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let options = wire_options(false);
    let params = wire_params(42, "hitl_approve", &options);
    let mut app = App::new();
    deliver_request(&mut app, &transport, &params, 42);
    assert!(app.approval.is_some(), "the request must park the modal");

    press_accelerator(&mut app, &transport, 'y');

    assert!(app.approval.is_none());
    let reply = req_rx.try_recv().expect("approve must answer the wire");
    assert_eq!(reply["id"], json!(42));
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("selected"));
    assert_eq!(selected_option_id(&reply), &json!("allow-once-token"));
    assert_ne!(
        selected_option_id(&reply),
        &json!("reject-token"),
        "approve and deny must not collapse into the same wire decision"
    );
    // Approve *once* grants this call only; it writes no session-wide rule.
    assert!(app.session_allowed_tools.is_empty());
    assert!(app.session_denied_tools.is_empty());
    assert!(req_rx.try_recv().is_err());
}

#[test]
fn deny_once_writes_no_standing_decision_so_the_next_request_still_asks() {
    // Deny-once answers this call and nothing more. The proof is behavioral:
    // an identical follow-up request must park the modal again rather than be
    // auto-rejected from session memory the user never asked for.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let options = wire_options(false);
    let mut app = App::new();
    deliver_request(
        &mut app,
        &transport,
        &wire_params(43, "hitl_deny_1", &options),
        43,
    );
    press_accelerator(&mut app, &transport, 'n');
    assert_eq!(
        selected_option_id(&req_rx.try_recv().expect("first reply")),
        &json!("reject-token")
    );
    assert!(!app.is_tool_session_denied("run"));

    deliver_request(
        &mut app,
        &transport,
        &wire_params(44, "hitl_deny_2", &options),
        44,
    );

    assert!(
        app.approval.is_some(),
        "a one-shot denial must not silently answer the next request"
    );
    assert_eq!(app.runtime.status(), AgentStatus::AwaitingApproval);
    assert!(
        req_rx.try_recv().is_err(),
        "no reply is sent while the second request awaits the user"
    );
}

#[test]
fn deny_always_keypress_selects_the_persistent_rejection_and_answers_the_next_request() {
    // Deny-always is a different product decision from deny-once, and the
    // difference is observable twice: the option id selected on the wire, and
    // the fact that the *next* request is answered without prompting.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let options = wire_options(true);
    let mut app = App::new();
    deliver_request(
        &mut app,
        &transport,
        &wire_params(45, "hitl_always_1", &options),
        45,
    );
    assert!(app.approval.is_some());

    press_accelerator(&mut app, &transport, 'd');

    let reply = req_rx.try_recv().expect("deny-always must answer the wire");
    assert_eq!(reply["id"], json!(45));
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("selected"));
    assert_eq!(
        selected_option_id(&reply),
        &json!("reject-always-token"),
        "deny-always must not be sent as the one-shot rejection"
    );
    assert!(
        app.is_tool_session_denied("run"),
        "deny-always records the standing decision the user did make"
    );
    assert!(!app.is_tool_session_allowed("run"));

    deliver_request(
        &mut app,
        &transport,
        &wire_params(46, "hitl_always_2", &options),
        46,
    );

    assert!(
        app.approval.is_none(),
        "the standing denial answers the next request without re-prompting"
    );
    let second = req_rx.try_recv().expect("standing denial answers the wire");
    assert_eq!(second["id"], json!(46));
    // The standing decision still replies with the *one-shot* rejection: an
    // automatic answer must not write a fresh persistent rule of its own.
    assert_eq!(selected_option_id(&second), &json!("reject-token"));
}

/// The card's footer advertises "↑/↓ select · Enter confirm", so those keys
/// have to do it. A founder dogfood session on 2026-09-01 found them inert:
/// only `Ctrl+Y` answered the card, and the arrows the card itself named did
/// nothing.
///
/// The falsifier is the pair, not either key alone: ↑ has to move the highlight
/// off the read-only default *and* Enter has to confirm what the highlight now
/// says, so a grant recorded in the ledger is the only way this passes. Wiring
/// Enter alone would confirm the default and record nothing.
#[test]
fn an_arrow_and_enter_answer_the_trust_card() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let root = dir.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(root.clone());
    // The production mount, not `park_approval`'s index 0: the card opens on
    // the read-only option, which is the whole reason an arrow has to work.
    app.approval = Some(crate::core::app::PendingApproval {
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
        request: burin_tui_render::workspace_trust_request(&root),
        state: burin_tui_render::ApprovalState::with_selected(
            burin_tui_render::WORKSPACE_TRUST_DEFAULT_OPTION,
        ),
        wire_id: Value::Null,
        reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
        program_reply: None,
    });

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let up = resolve_key(&app, &mut resolver, press(KeyCode::Up));
    assert_eq!(up, Action::ModalUp, "the card owns the arrow it advertises");
    apply_action(&mut app, &transport, up).expect("move the highlight");
    let pending = app.approval.as_ref().expect("card still mounted");
    let highlighted = pending
        .state
        .selected_option(&pending.request)
        .expect("an option is highlighted");
    assert_eq!(
        highlighted.id,
        burin_tui_render::WORKSPACE_TRUST_GRANT,
        "↑ moves off the read-only default onto the grant"
    );

    let enter = resolve_key(&app, &mut resolver, press(KeyCode::Enter));
    assert_eq!(
        enter,
        Action::ModalConfirm,
        "Enter confirms the highlighted option, not the composer's empty draft"
    );
    apply_action(&mut app, &transport, enter).expect("confirm the highlighted option");

    assert!(app.approval.is_none(), "answering clears the card");
    assert!(
        !burin_tui_permissions::workspace_is_untrusted_read_only(&root),
        "arrow + Enter granted trust for real, through the owning ledger"
    );
}

/// A draft in the composer outranks the card: the founder's Enter sends the
/// prompt they typed. Granting trust is never a side effect of pressing send,
/// and the first prompt is never swallowed by a question the user is entitled
/// to ignore (the invariant #7680 protected by refusing the keyboard outright).
#[test]
fn a_typed_prompt_keeps_enter_while_the_trust_card_is_up() {
    let mut app = App::new_with_project_root("/tmp/example".to_string());
    park_approval(
        &mut app,
        burin_tui_render::workspace_trust_request("/tmp/example"),
        Value::Null,
    );
    app.composer.insert_str("fix the build");

    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Enter)),
        Action::Submit,
        "Enter sends the draft"
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Up)),
        Action::HistoryRecallPrev,
        "↑ still routes to the composer, not the card"
    );
    // The accelerators are unconditional: they answer the card either way.
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('y'))),
        Action::ApprovalAccelerator('y')
    );

    // Shift+Enter is how a multiline draft starts, so the card leaves it alone
    // even from an empty composer — otherwise the second line of a first prompt
    // would answer the trust question instead.
    let mut empty = App::new_with_project_root("/tmp/example".to_string());
    park_approval(
        &mut empty,
        burin_tui_render::workspace_trust_request("/tmp/example"),
        Value::Null,
    );
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(
            &empty,
            &mut resolver,
            KeyEvent::new(KeyCode::Enter, KeyModifiers::SHIFT)
        ),
        Action::Edit(super::super::actions::EditOp::Newline)
    );
}

/// The session-open trust card answers to the keys it advertises, but does not
/// take the keyboard wholesale. CI's interactive TUI smoke caught the wholesale
/// version: with the card mounted, `Ctrl+W` was swallowed as an unclaimed
/// accelerator and composer editing stopped working before the user had done
/// anything.
///
/// A real tool approval is the control — it owns only the keys it advertises,
/// while the remaining editing keys still reach the composer.
#[test]
fn the_trust_card_leaves_unadvertised_keys_to_the_composer() {
    let map = KeyMap::defaults();
    let trust_card = burin_tui_render::workspace_trust_request("/tmp/example");

    let mut app = App::new();
    park_approval(&mut app, trust_card, Value::Null);
    let mut resolver = ChordResolver::new(&map);

    // Its own accelerators answer it.
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('y'))),
        Action::ApprovalAccelerator('y')
    );
    assert_eq!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('n'))),
        Action::ApprovalAccelerator('n')
    );
    // Every key it does not advertise routes as if no card were mounted.
    assert_eq!(
        resolve_key(&app, &mut resolver, press(KeyCode::Char('a'))),
        Action::Insert('a')
    );
    assert_ne!(
        resolve_key(&app, &mut resolver, ctrl(KeyCode::Char('w'))),
        Action::Ignore,
        "Ctrl+W must still reach composer editing"
    );

    let mut approving = App::new();
    park_approval(
        &mut approving,
        ApprovalRequest::with_local_decision_options("req-1", "write", "write src/lib.rs"),
        json!(1),
    );
    let mut resolver = ChordResolver::new(&map);
    assert_eq!(
        resolve_key(&approving, &mut resolver, press(KeyCode::Enter)),
        Action::ModalConfirm,
        "a real approval still owns Enter"
    );
    assert_eq!(
        resolve_key(&approving, &mut resolver, ctrl(KeyCode::Char('w'))),
        Action::Edit(super::super::actions::EditOp::DeleteWordBefore),
        "an unclaimed modified key still edits the composer"
    );
    assert_eq!(
        resolve_key(&approving, &mut resolver, ctrl(KeyCode::Char('y'))),
        Action::ApprovalAccelerator('y'),
        "a real approval still owns its advertised accelerator"
    );
}

/// Starting work with the card still up is the read-only answer, and must not
/// leave a stale card for the turn's first tool approval to overwrite.
#[test]
fn submitting_a_prompt_resolves_a_lingering_trust_card() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

    let (transport, _req_rx) = ChannelTransport::for_test();
    let root = dir.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(root.clone());
    app.session_id = Some("sess-trust-linger".to_string());
    park_approval(
        &mut app,
        burin_tui_render::workspace_trust_request(&root),
        Value::Null,
    );

    app.submit_prompt_blocks(
        &transport,
        "do the thing",
        vec![json!({"type": "text", "text": "do the thing"})],
    )
    .expect("submit");

    assert!(app.approval.is_none(), "the card is resolved, not stranded");
    assert!(!ledger.exists(), "ignoring the question records nothing");
    // The status line belongs to the turn the user just started; the read-only
    // state is recorded on the transcript, which is where it stays readable.
    let recorded = app.timeline.iter().any(|item| {
        matches!(&item.kind, burin_tui_state::TimelineKind::Notice(notice)
            if notice.text.contains("is read-only"))
    });
    assert!(
        recorded,
        "the read-only answer is written to the transcript"
    );
}

/// Opening an overlay while the trust card is up resolves the card.
///
/// The approval modal outranks overlays in the view, so a card left mounted
/// paints over the surface the user just opened and the overlay is invisible.
/// CI's interactive smoke caught exactly that: the model picker opened and
/// nothing appeared.
#[test]
fn opening_an_overlay_resolves_a_lingering_trust_card() {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let ledger = dir.path().join("workspace-trust.json");
    let _env = EnvGuard::new(&["BURIN_TESTING", "BURIN_WORKSPACE_TRUST_PATH"]);
    std::env::set_var("BURIN_TESTING", "1");
    std::env::set_var("BURIN_WORKSPACE_TRUST_PATH", &ledger);

    let root = dir.path().to_string_lossy().into_owned();
    let mut app = App::new_with_project_root(root.clone());
    park_approval(
        &mut app,
        burin_tui_render::workspace_trust_request(&root),
        Value::Null,
    );

    app.open_overlay(burin_tui_state::Overlay::Stats);

    assert!(
        app.approval.is_none(),
        "the card must not paint over the overlay"
    );
    assert_eq!(app.ui.overlay(), burin_tui_state::Overlay::Stats);
    assert!(!ledger.exists(), "moving on records nothing");
}

/// A card taller than the screen stops above the status bar, so the quit hint
/// stays on screen on a small terminal (the TUI smoke's 60x20).
#[test]
fn a_tall_approval_card_leaves_the_status_bar_visible() {
    let bottom_row = |app: &App| {
        let model = app.view();
        let config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false);
        let mut terminal = Terminal::new(TestBackend::new(60, 20)).expect("test terminal");
        terminal
            .draw(|frame| {
                let _ = crate::view::draw(frame, &model, &config);
            })
            .expect("draw");
        let buffer = terminal.backend().buffer();
        (0..60)
            .map(|x| buffer[(x, 19)].symbol().to_string())
            .collect::<String>()
    };
    let mut app = App::new();
    let status = bottom_row(&app);
    assert!(status.contains("quit"), "{status:?}");
    let detail = (1..=30)
        .map(|n| format!("+line {n}"))
        .collect::<Vec<_>>()
        .join("\n");
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_s", "write", "write big.rs")
            .with_detail(detail),
        json!(1),
    );
    assert_eq!(bottom_row(&app), status);
}
