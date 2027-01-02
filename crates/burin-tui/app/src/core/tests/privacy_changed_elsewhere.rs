//! The saved privacy setting changes in another window or the Mac app while a
//! chat is open here.

use super::*;
use burin_tui_state::AgentStatus;
use burin_tui_util::privacy_profile::{
    InferenceReach::{self, AnyHosted, LocalOnly},
    PrivacyProfile, PrivacyProfileEdit,
};
use burin_tui_util::session_config::MidTurnDelivery;

const WHY: &str = "Burin stopped this reply because your privacy settings changed.";

struct Chat {
    app: App,
    transport: ChannelTransport,
    requests: tokio::sync::mpsc::UnboundedReceiver<Value>,
    home: tempfile::TempDir,
    _env: EnvGuard,
}

fn limit(inference_reach: InferenceReach) -> PrivacyProfile {
    PrivacyProfile {
        inference_reach,
        allow_training_discounts: false,
    }
}

impl Chat {
    fn open(reach: InferenceReach) -> Self {
        let home = crate::core::tests::canonical_tempdir().unwrap();
        let env = EnvGuard::new(&["BURIN_HOME"]);
        env.set("BURIN_HOME", home.path());
        let (transport, requests) = ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("chat".into());
        app.engine_privacy = Some(limit(reach));
        let chat = Self {
            app,
            transport,
            requests,
            home,
            _env: env,
        };
        chat.save(reach);
        chat
    }

    fn save(&self, reach: InferenceReach) {
        let config = json!({ "privacy": limit(reach) }).to_string();
        std::fs::write(self.home.path().join("config.json"), config).unwrap();
    }

    fn start_reply(&mut self) {
        self.app.active_prompt_id = Some(1);
        self.app.runtime.set_status(AgentStatus::Running);
    }

    fn end_reply(&mut self) {
        self.app.active_prompt_id = None;
        self.app.runtime.set_status(AgentStatus::Idle);
    }

    fn send(&mut self, text: &str) {
        self.app.submit_text(&self.transport, text).unwrap();
    }

    fn sent(&mut self) -> Vec<Value> {
        std::iter::from_fn(|| self.requests.try_recv().ok()).collect()
    }

    fn prompts(&mut self) -> Vec<Value> {
        let mut sent = self.sent();
        sent.retain(|frame| frame["method"] == "session/prompt");
        sent
    }

    fn look(&mut self) -> bool {
        self.app.check_workspace_trust(&self.transport)
    }

    fn is_restarting(&self) -> bool {
        self.app.restart_harn_requested
            && self.app.pending_privacy_edit == Some(PrivacyProfileEdit::AlreadySaved)
    }

    /// What the outer loop does once the new engine is up.
    fn restarted(&mut self, reach: InferenceReach) {
        assert!(self.is_restarting());
        self.app.forget_prompt_deliveries();
        self.app.pending_privacy_edit = None;
        self.app.restart_harn_requested = false;
        self.app.engine_privacy = Some(limit(reach));
        self.app.trust_watch = None;
        self.app.tell_why_reply_was_stopped();
        self.drain();
    }

    fn drain(&mut self) {
        self.app
            .request_queued_prompt_delivery(&self.transport)
            .unwrap();
    }

    fn queued(&self) -> Vec<&str> {
        self.app
            .queued_prompts
            .iter()
            .map(|prompt| prompt.text.as_str())
            .collect()
    }
}

#[test]
fn a_tighter_limit_stops_the_reply_and_keeps_what_waits() {
    let mut chat = Chat::open(AnyHosted);
    chat.start_reply();
    chat.app.mid_turn_delivery = MidTurnDelivery::Queue;
    let blocks = vec![
        json!({"type": "text", "text": "look at this"}),
        json!({"type": "image", "mimeType": "image/png", "data": "AAAA"}),
    ];
    chat.app
        .submit_prompt_blocks(&chat.transport, "look at this", blocks)
        .unwrap();
    assert_eq!(chat.prompts().len(), 1, "Harn holds the message");
    assert!(!chat.look(), "the same limit stops nothing");

    chat.save(LocalOnly);
    assert!(chat.look());
    let sent = chat.sent();
    assert!(
        sent.iter().any(|frame| frame["method"] == "session/cancel"),
        "{sent:?}"
    );
    assert!(!chat.app.turn_in_flight());
    assert!(chat.is_restarting());

    chat.restarted(LocalOnly);
    assert_eq!(chat.app.notice_text(), Some(WHY));
    assert!(!chat.look(), "and it restarts once");
    assert!(chat.prompts().is_empty(), "nothing goes out by itself");
    assert_eq!(chat.app.composer.text(), "look at this");
    assert_eq!(chat.app.composer.images()[0].data_base64, "AAAA");
}

/// Harn still holds a queued message after the reply it waited for has ended.
#[test]
fn a_message_harn_holds_between_replies_comes_back() {
    let mut chat = Chat::open(AnyHosted);
    chat.start_reply();
    chat.app.mid_turn_delivery = MidTurnDelivery::Queue;
    chat.send("for later");
    assert_eq!(chat.prompts().len(), 1);
    chat.end_reply();
    assert!(chat.app.prompt_deliveries.has_live());
    assert!(!chat.app.turn_in_flight());

    chat.save(LocalOnly);
    assert!(chat.look());
    assert!(!chat.app.prompt_deliveries.has_live(), "Harn is told");
    assert!(!chat.sent().is_empty());
    chat.restarted(LocalOnly);
    assert!(chat.prompts().is_empty());
    assert_eq!(chat.app.composer.text(), "for later");
    assert_ne!(chat.app.notice_text(), Some(WHY), "no reply was stopped");
}

/// Messages nobody typed have no message box to return to.
#[test]
fn a_dropped_message_from_burin_is_counted() {
    for reply_runs in [true, false] {
        let mut chat = Chat::open(AnyHosted);
        chat.app.session_id = None;
        let transport = &chat.transport;
        chat.app
            .send_as_burin(|app| app.submit_text(transport, "from Burin"))
            .unwrap();
        assert_eq!(chat.queued(), ["from Burin"]);
        chat.app.session_id = Some("chat".into());
        if reply_runs {
            chat.start_reply();
        }

        chat.save(LocalOnly);
        assert!(chat.look());
        chat.restarted(LocalOnly);
        assert!(chat.prompts().is_empty());
        assert!(chat.app.composer.text().is_empty());
        let counted = "Queued messages discarded: 1.";
        let expected = if reply_runs {
            format!("{WHY} {counted}")
        } else {
            counted.to_string()
        };
        assert_eq!(chat.app.notice_text(), Some(expected.as_str()));
    }
}

/// The watch looks once a second. A message must not depend on that.
#[test]
fn every_message_compares_first() {
    for (from, to) in [(AnyHosted, LocalOnly), (LocalOnly, AnyHosted)] {
        let mut chat = Chat::open(from);
        chat.send("before");
        assert_eq!(chat.prompts().len(), 1, "the control: the same limit");
        chat.end_reply();

        chat.save(to);
        chat.app.composer.set_text("after");
        super::super::actions::submit_prompt(&mut chat.app, &chat.transport).unwrap();
        assert!(
            chat.sent().is_empty(),
            "nothing may reach the old engine from {from:?} to {to:?}"
        );
        assert!(chat.is_restarting());
        assert_eq!(chat.queued(), ["after"]);

        chat.restarted(to);
        let prompts = chat.prompts();
        assert_eq!(prompts.len(), 1);
        assert!(prompts[0].to_string().contains("after"));
        assert!(chat.queued().is_empty());
    }
}

#[test]
fn a_message_sent_into_a_reply_compares_too() {
    let mut chat = Chat::open(AnyHosted);
    chat.start_reply();
    chat.save(LocalOnly);
    chat.send("and this");
    assert!(chat.prompts().is_empty());
    assert!(!chat.app.turn_in_flight(), "the reply is stopped");
    assert!(chat.is_restarting());
    assert_eq!(chat.queued(), ["and this"]);
}

/// Only the message whose Enter found the new limit goes out by itself.
#[test]
fn older_queued_messages_come_back_instead_of_going_out() {
    let mut chat = Chat::open(AnyHosted);
    chat.app.session_id = None;
    chat.send("typed while starting");
    assert_eq!(chat.queued(), ["typed while starting"]);
    chat.app.session_id = Some("chat".into());

    chat.save(LocalOnly);
    chat.send("typed now");
    assert_eq!(chat.queued(), ["typed now"]);
    assert_eq!(chat.app.composer.text(), "typed while starting");

    chat.restarted(LocalOnly);
    let prompts = chat.prompts();
    assert_eq!(prompts.len(), 1);
    assert!(prompts[0].to_string().contains("typed now"));
}

#[test]
fn a_looser_limit_lets_the_reply_finish() {
    let mut chat = Chat::open(LocalOnly);
    chat.start_reply();
    chat.save(AnyHosted);
    assert!(!chat.look());
    assert!(chat.sent().is_empty());

    chat.send("a hint for this reply");
    assert_eq!(chat.prompts().len(), 1, "a steer joins the running reply");
    chat.app.forget_prompt_deliveries();
    assert!(chat.app.turn_in_flight());
    assert!(!chat.app.restart_harn_requested);

    chat.end_reply();
    chat.send("the next one");
    assert!(chat.prompts().is_empty(), "the restart comes first");
    chat.restarted(AnyHosted);
    assert_ne!(chat.app.notice_text(), Some(WHY), "nothing was stopped");
    assert_eq!(chat.prompts().len(), 1);
}

#[test]
fn nothing_is_sent_while_the_setting_cannot_be_read() {
    let mut chat = Chat::open(AnyHosted);
    let config = chat.home.path().join("config.json");
    std::fs::write(&config, "{").unwrap();
    chat.send("wait for it");
    chat.look();
    chat.drain();
    assert!(chat.prompts().is_empty());
    assert!(!chat.app.restart_harn_requested, "no engine could start");
    assert_eq!(chat.queued(), ["wait for it"]);

    chat.save(AnyHosted);
    chat.drain();
    assert_eq!(chat.prompts().len(), 1);
}
