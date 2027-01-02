//! Which mode the app sends with a turn that didn't start the moment the
//! person pressed Enter, or that follows a change of chat.

use super::super::actions::{
    deliver_pending_checkpoint_submission, submit_prompt_without_checkpoint,
};
use super::super::*;
use super::run_command;
use burin_tui_engine::{ChannelTransport, RenderEvent};
use burin_tui_protocol::{HarnTurnState, HostResponder, HostResponse};
use burin_tui_state::AgentMode;
use serde_json::{json, Value};
use tokio::sync::mpsc::UnboundedReceiver;

struct Fixture {
    app: App,
    host: burin_tui_host::BurinHostResponder,
    transport: ChannelTransport,
    requests: UnboundedReceiver<Value>,
}

impl Fixture {
    fn new() -> Self {
        let root = "/burin-test/nonexistent-worktree";
        let (transport, requests) = ChannelTransport::for_test();
        let host = burin_tui_host::BurinHostResponder::new(root);
        let mut app = App::new_with_project_root(root);
        app.host_session_controls = host.session_controls();
        app.session_id = Some("sess-1".into());
        Fixture {
            app,
            host,
            transport,
            requests,
        }
    }

    fn send(&mut self, line: &str) {
        line.chars()
            .for_each(|ch| self.app.composer.insert_char(ch));
        submit_prompt_without_checkpoint(&mut self.app, &self.transport).expect("submit");
    }

    fn choose(&mut self, mode: &str) -> Option<String> {
        run_command(&mut self.app, &self.transport, &format!("/mode {mode}")).expect("mode")
    }

    /// The task and mode the pipeline gets when it asks for its input.
    fn turn(&self) -> (Value, Value) {
        let params = json!({"name": "runtime.pipeline_input", "args": {}});
        match self.host.respond("host/call", &params) {
            HostResponse::Ok(input) => (input["task"].clone(), input["chat_mode"].clone()),
            other => panic!("no pipeline input: {other:?}"),
        }
    }

    fn event(&mut self, state: HarnTurnState) {
        let session_id = "sess-1".to_string();
        apply_render_event(&mut self.app, &RenderEvent::TurnState { session_id, state });
    }

    /// The first turn ends and Harn opens one for the message it holds.
    fn next_turn(&mut self) {
        let id = json!(self.app.active_prompt_id.expect("a turn"));
        let result = json!({"stopReason": "end_turn"});
        apply_render_event(&mut self.app, &RenderEvent::Response { id, result });
        self.event(HarnTurnState::Running);
    }

    /// Harn gives back the message it held.
    fn withdrawn(&mut self, request_id: u64) {
        let answer = RenderEvent::Error {
            id: json!(request_id),
            code: -32800,
            message: "request cancelled".into(),
            data: Some(json!({"reason": "request_cancelled"})),
        };
        apply_render_event(&mut self.app, &answer);
    }

    fn methods(&mut self) -> Vec<Value> {
        std::iter::from_fn(|| self.requests.try_recv().ok())
            .map(|frame| frame["method"].clone())
            .collect()
    }
}

/// A stop makes the message unsent again, so sent once more it takes the mode
/// shown then, even a looser one.
#[test]
fn a_queued_message_keeps_its_mode_unless_a_stricter_one_or_a_stop_follows() {
    for (sent_in, then, expected) in [
        ("plan", "agent", "plan"),
        ("agent", "ask", "ask"),
        ("plan", "architect", "architect"),
        ("ask", "plan", "ask"),
        ("agent", "agent", "agent"),
    ] {
        for (stop, expected) in [(false, expected), (true, then)] {
            let mut chat = Fixture::new();
            chat.app.mid_turn_delivery = burin_tui_util::session_config::MidTurnDelivery::Queue;
            chat.send("first");
            chat.choose(sent_in);
            chat.send("second");
            chat.choose(then);
            assert_eq!(chat.turn(), (json!("first"), json!("agent")));
            if stop {
                let held = chat.app.pending_steering[0].request_id;
                super::super::events::cancel_turn(&mut chat.app, &chat.transport).expect("stop");
                chat.withdrawn(held);
                assert_eq!(chat.app.composer.text(), "second");
                chat.send("");
            } else {
                chat.next_turn();
            }
            let case = format!("sent in {sent_in}, then {then}, stopped: {stop}");
            assert_eq!(chat.turn(), (json!("second"), json!(expected)), "{case}");
        }
    }
}

#[test]
fn a_steer_in_a_stricter_mode_stops_the_running_turn() {
    for (running, sent_in, stops) in [
        ("agent", "plan", true),
        ("agent", "agent", false),
        ("plan", "ask", true),
        ("plan", "agent", false),
        ("plan", "architect", false),
    ] {
        let mut chat = Fixture::new();
        chat.choose(running);
        chat.send("first");
        chat.methods();
        chat.choose(sent_in);
        chat.send("second");
        let cancelled = chat.methods().contains(&json!("session/cancel"));
        assert_eq!(cancelled, stops, "{running} runs, sent in {sent_in}");
        let line = format!("The running answer was stopped: your message runs in {sent_in} mode.");
        let said = chat
            .app
            .timeline
            .messages()
            .any(|message| message.text == line);
        assert_eq!(said, stops, "{running} runs, sent in {sent_in}");
        assert_eq!(chat.turn(), (json!("first"), json!(running)));
    }
}

#[test]
fn a_replacement_in_a_stricter_mode_waits_for_its_own_turn() {
    let mut chat = Fixture::new();
    chat.send("first");
    chat.send("second");
    let held = chat.app.pending_steering[0].request_id;
    chat.choose("plan");
    chat.app
        .replace_pending_prompt(&chat.transport, None, "instead")
        .expect("replace");
    chat.choose("agent");
    chat.methods();
    chat.withdrawn(held);
    chat.app
        .request_queued_prompt_resends(&chat.transport)
        .expect("resend");
    let resent = chat.requests.try_recv().expect("the replacement");
    assert_eq!(resent["params"]["delivery"], "queue");
    chat.next_turn();
    assert_eq!(chat.turn(), (json!("instead"), json!("plan")));
}

#[test]
fn a_message_held_before_its_turn_keeps_the_mode_it_was_sent_in() {
    // No chat is open yet.
    let mut chat = Fixture::new();
    chat.app.session_id = None;
    chat.choose("plan");
    chat.send("early");
    chat.choose("agent");
    chat.app.session_id = Some("sess-1".into());
    assert!(chat
        .app
        .request_queued_prompt_delivery(&chat.transport)
        .expect("deliver"));
    assert_eq!(chat.turn(), (json!("early"), json!("plan")));

    // The turn waits for its safety checkpoint.
    let mut chat = Fixture::new();
    let echoed_message_id = chat
        .app
        .timeline
        .append_message(burin_tui_state::MessageRole::User, "parked".to_string());
    chat.app.pending_checkpoint_submission = Some(PendingCheckpointSubmission {
        text: "parked".into(),
        blocks: vec![json!({"type": "text", "text": "parked"})].into(),
        echoed_message_id,
        mode: AgentMode::Ask,
        ticket: 1,
        save: crate::core::PromptSave::No,
        checkpoint_started: false,
        session_id: chat.app.session_id.clone(),
        retry_of: None,
    });
    deliver_pending_checkpoint_submission(
        &mut chat.app,
        &chat.transport,
        1,
        PromptCheckpointOutcome::Unavailable,
    )
    .expect("deliver");
    assert_eq!(chat.turn(), (json!("parked"), json!("ask")));
}

/// Another chat, the same one after a restart of Harn, or one reopened at the
/// start: Harn reports its own mode, which is `code` for all of Burin's.
#[test]
fn an_opened_chat_sends_the_mode_it_shows_and_never_a_looser_one() {
    for (shown, reported, expected) in [
        ("plan", "code", "plan"),
        ("ask", "code", "ask"),
        ("agent", "code", "agent"),
        ("agent", "ask", "ask"),
        ("plan", "unheard-of", "plan"),
    ] {
        let mut chat = Fixture::new();
        chat.choose(shown);
        let result = json!({"sessionId": "sess-2", "modes": {"currentModeId": reported}});
        chat.app.adopt_loaded_session_snapshot("sess-2", &result);
        assert_eq!(chat.app.runtime.mode().as_str(), expected);
        // The new session takes its secrets and variables first.
        chat.app
            .sync_session_inputs(&chat.transport)
            .expect("sync inputs");
        chat.send("go on");
        assert_eq!(chat.turn(), (json!("go on"), json!(expected)));
    }
}

#[test]
fn a_change_during_a_turn_names_the_mode_the_turn_keeps() {
    let mut chat = Fixture::new();
    assert_eq!(chat.choose("agent").as_deref(), Some("Mode set to agent."));
    chat.send("first");
    assert_eq!(
        chat.choose("plan").as_deref(),
        Some("Mode set to plan. The running turn stays in agent.")
    );
}
