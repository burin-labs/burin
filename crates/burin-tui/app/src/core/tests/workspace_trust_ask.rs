//! bc#8953: what a mid-turn workspace-trust question does with each answer.
//!
//! These drive the real `session/request_permission` path against an isolated
//! trust ledger, so the ledger delta is read from the file the product wrote
//! rather than inferred from the decision.

use super::super::actions::{apply_action, resolve_key, Action};
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_input::{ChordResolver, KeyMap};
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use serde_json::{json, Value};

/// A mutating call, announced with Harn's own policy decision so it reaches the
/// untrusted-workspace rule rather than stopping at a tool-name match.
fn mutating_params(wire_id: u64, request_id: &str, root: &str) -> Value {
    let path = format!("{root}/NOTES.md");
    json!({
        "sessionId": "s1",
        "requestId": request_id,
        "toolCall": {
            "toolCallId": format!("tc-{wire_id}"),
            "title": "write",
            "rawInput": { "path": path, "content": "hello" },
            "_meta": { "harn": { "policyDecision": {
                "action": "ask",
                "context": { "side_effect": "workspace_write", "paths": [path] }
            } } }
        },
        "options": [
            { "optionId": "allow-once-token", "name": "Allow", "kind": "allow_once" },
            { "optionId": "reject-token", "name": "Reject", "kind": "reject_once" },
            { "optionId": "reject-always-token", "name": "Always reject", "kind": "reject_always" }
        ]
    })
}

fn deliver(app: &mut App, transport: &ChannelTransport, params: &Value, wire_id: u64) {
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

fn press(app: &mut App, transport: &ChannelTransport, key: char) {
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);
    let event = KeyEvent::new(KeyCode::Char(key), KeyModifiers::CONTROL);
    let action = resolve_key(app, &mut resolver, event);
    assert_eq!(action, Action::ApprovalAccelerator(key));
    apply_action(app, transport, action).expect("apply accelerator");
}

fn ledger_entries(path: &std::path::Path) -> Vec<Value> {
    let Ok(text) = std::fs::read_to_string(path) else {
        return Vec::new();
    };
    let parsed: Value = serde_json::from_str(&text).expect("trust ledger is json");
    match parsed {
        Value::Array(items) => items,
        Value::Object(map) => map
            .values()
            .find_map(|value| value.as_array().cloned())
            .unwrap_or_default(),
        _ => Vec::new(),
    }
}

/// A test `App` reads policy through `PolicyFilePaths::isolated_empty()`, which
/// deliberately ignores the environment so one test cannot read a sibling's
/// override. The product's trust writer resolves the live environment instead,
/// so a test that leaves the two apart records the grant in one file and
/// evaluates the next call against another — and the turn looks like it never
/// continued. Production builds both from the same host resolver; these tests
/// say so explicitly.
fn app_reading(ws: &Untrusted) -> App {
    let mut app = App::new_with_project_root(ws.root.clone());
    app.policy_files = burin_tui_permissions::permission_policy::PolicyFilePaths {
        user_policy: ws.user_policy.clone(),
        workspace_trust: ws.ledger.clone(),
    };
    app
}

struct Untrusted {
    _dir: tempfile::TempDir,
    _env: burin_tui_util::test_env::EnvGuard,
    ledger: std::path::PathBuf,
    user_policy: std::path::PathBuf,
    root: String,
}

fn untrusted_workspace() -> Untrusted {
    let dir = crate::core::tests::canonical_tempdir().expect("isolated policy root");
    let ledger = dir.path().join("workspace-trust.json");
    let user_policy = dir.path().join("user-permission-policy.json");
    let env = burin_tui_util::test_env::permission_policy(&user_policy, &ledger);
    let root = dir.path().to_string_lossy().into_owned();
    Untrusted {
        _dir: dir,
        _env: env,
        ledger,
        user_policy,
        root,
    }
}

/// The card must be the trust question, not an ordinary approval: the note is
/// what tells the person that yes decides the folder. Without this assertion
/// every case below could be satisfied by a plain tool prompt.
#[test]
fn a_mutating_call_in_an_untrusted_workspace_asks_and_says_what_yes_decides() {
    let ws = untrusted_workspace();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = app_reading(&ws);
    deliver(
        &mut app,
        &transport,
        &mutating_params(60, "trust_1", &ws.root),
        60,
    );

    let pending = app
        .approval
        .as_ref()
        .expect("the refusal became a question");
    assert!(pending.grants_workspace_trust);
    let note = pending
        .request
        .workspace_trust_note
        .as_deref()
        .expect("the card says what a yes decides");
    assert!(note.contains(&ws.root), "the note names the folder: {note}");
    assert!(
        req_rx.try_recv().is_err(),
        "nothing is answered while the person is being asked"
    );
    assert!(
        ledger_entries(&ws.ledger).is_empty(),
        "asking records nothing"
    );
}

/// A card that decides the folder must not be granted by a reflexive Enter.
/// The startup trust card starts on "Stay read-only" for exactly this reason,
/// and a card raised mid-turn decides the same thing.
#[test]
fn a_trust_card_does_not_start_on_the_granting_option() {
    let ws = untrusted_workspace();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = app_reading(&ws);
    deliver(
        &mut app,
        &transport,
        &mutating_params(67, "trust_8", &ws.root),
        67,
    );

    let pending = app.approval.as_ref().expect("card parked");
    let selected = pending
        .state
        .selected_option(&pending.request)
        .expect("a card always has a highlighted option");
    assert!(
        !selected.grants,
        "Enter on a folder decision must not be the grant: {}",
        selected.label
    );
}

/// The claim: a grant given mid-turn is recorded once, the call it was asked
/// about is allowed, and the NEXT call is allowed outright.
#[test]
fn granting_records_the_folder_once_and_the_next_call_is_allowed_outright() {
    let ws = untrusted_workspace();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = app_reading(&ws);
    deliver(
        &mut app,
        &transport,
        &mutating_params(61, "trust_2", &ws.root),
        61,
    );
    assert!(app.approval.is_some());

    press(&mut app, &transport, 'y');

    let reply = req_rx.try_recv().expect("the grant answers the wire");
    assert_eq!(reply["id"], json!(61));
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("selected"));
    assert_eq!(
        reply["result"]["outcome"]["optionId"],
        json!("allow-once-token"),
        "the call the person was asked about is the one that is allowed"
    );
    assert_eq!(
        ledger_entries(&ws.ledger).len(),
        1,
        "exactly one folder decision is recorded"
    );

    deliver(
        &mut app,
        &transport,
        &mutating_params(62, "trust_3", &ws.root),
        62,
    );
    assert!(
        app.approval.is_none(),
        "the turn continues: a trusted folder does not ask again"
    );
    let reply = req_rx
        .try_recv()
        .expect("the next call is answered outright");
    assert_eq!(reply["id"], json!(62));
    assert_eq!(reply["result"]["outcome"]["outcome"], json!("selected"));
    assert_eq!(
        ledger_entries(&ws.ledger).len(),
        1,
        "the second call adds no second decision"
    );
}

/// The no path. An absent entry and an explicit untrusted one read the same,
/// so a no records nothing; the call is refused and the turn goes on with that
/// refusal, and the next mutating call asks again rather than being swallowed.
#[test]
fn refusing_records_nothing_and_the_next_call_asks_again() {
    let ws = untrusted_workspace();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = app_reading(&ws);
    deliver(
        &mut app,
        &transport,
        &mutating_params(63, "trust_4", &ws.root),
        63,
    );

    press(&mut app, &transport, 'n');

    let reply = req_rx.try_recv().expect("the refusal answers the wire");
    assert_eq!(
        reply["result"]["outcome"]["optionId"],
        json!("reject-token")
    );
    assert_ne!(
        reply["result"],
        burin_tui_protocol::permission_cancelled_outcome(),
        "the agent is told it was refused, not that the request was dropped"
    );
    assert!(
        ledger_entries(&ws.ledger).is_empty(),
        "no means nothing recorded"
    );
    assert!(app.approval.is_none(), "the card clears");

    deliver(
        &mut app,
        &transport,
        &mutating_params(64, "trust_5", &ws.root),
        64,
    );
    assert!(
        app.approval.is_some(),
        "one refused call is not a standing answer for the folder"
    );
}

/// `Always reject` on a trust card would otherwise write session tool memory,
/// which is read before the policy and would keep refusing the tool even after
/// the person trusts the folder. The folder's answer lives in the ledger; this
/// card records nothing else.
#[test]
fn always_reject_on_a_trust_card_does_not_outlive_the_folder_decision() {
    let ws = untrusted_workspace();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = app_reading(&ws);
    deliver(
        &mut app,
        &transport,
        &mutating_params(65, "trust_6", &ws.root),
        65,
    );

    press(&mut app, &transport, 'd');

    let reply = req_rx.try_recv().expect("the refusal answers the wire");
    assert_eq!(
        reply["result"]["outcome"]["optionId"],
        json!("reject-always-token"),
        "the person's own choice is still what goes on the wire"
    );
    assert!(
        !app.is_tool_session_denied("write"),
        "a folder question must not leave a standing tool refusal behind"
    );
    assert!(ledger_entries(&ws.ledger).is_empty());

    deliver(
        &mut app,
        &transport,
        &mutating_params(66, "trust_7", &ws.root),
        66,
    );
    assert!(
        app.approval.is_some(),
        "the next call is asked, not silently swallowed by session memory"
    );
}
