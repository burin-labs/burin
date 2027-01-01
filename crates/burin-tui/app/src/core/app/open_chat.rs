//! The chat this window shows, as far as its saved copy is concerned: nothing
//! else may delete it meanwhile, and if it is gone all the same, say so.

use burin_tui_util::open_chats::{OpenChat, OpenIn};
use burin_tui_util::session_catalog::describe_project_session;

use super::App;

/// What this window knows of the saved copy of its chat.
pub(super) struct ShownChat {
    session_id: String,
    /// `None` where it could not be recorded; see [`OpenChat::claim`].
    _claim: Option<OpenChat>,
    was_saved: bool,
}

impl App {
    /// Protect the chat this window shows now, and let go of the one before.
    pub(super) fn hold_shown_chat(&mut self) {
        let shown = self.shown_chat.as_ref().map(|chat| &chat.session_id);
        if shown == self.session_id.as_ref() {
            return;
        }
        self.shown_chat = self.session_id.clone().map(|session_id| ShownChat {
            _claim: OpenChat::claim(&self.project_root, &session_id, OpenIn::Terminal),
            session_id,
            was_saved: false,
        });
    }

    /// The chat was opened from its saved copy.
    pub(super) fn shown_chat_came_from_disk(&mut self) {
        if let Some(chat) = &mut self.shown_chat {
            chat.was_saved = true;
        }
    }

    /// Look whether the chat is saved, until it is.
    pub(in crate::core) fn note_shown_chat_is_saved(&mut self) {
        let Some(chat) = self.shown_chat.as_mut().filter(|chat| !chat.was_saved) else {
            return;
        };
        chat.was_saved = matches!(
            describe_project_session(&self.project_root, &chat.session_id),
            Ok(Some(_))
        );
    }

    /// Say once that the saved copy of this chat is gone. An older Burin or a
    /// person can still delete it; Harn then saves only what comes after.
    pub(in crate::core) fn warn_if_shown_chat_was_deleted(&mut self) {
        let Some(chat) = self.shown_chat.as_mut().filter(|chat| chat.was_saved) else {
            return;
        };
        if !matches!(
            describe_project_session(&self.project_root, &chat.session_id),
            Ok(None)
        ) {
            return;
        }
        chat.was_saved = false;
        self.set_ui_notice_sticky(Some(
            burin_tui_util::localization::translate(
                "The saved copy of this conversation was deleted outside this window. It continues here, but only new messages are saved. After you close it, the earlier ones are gone.",
            )
            .to_string(),
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_engine::ChannelTransport;
    use burin_tui_util::open_chats::Deletion;
    use burin_tui_util::session_catalog::{canonical_session_store_path, open_canonical_store};
    use harn_session_store::SessionStore;

    fn send(app: &mut App) {
        let (transport, _requests) = ChannelTransport::for_test();
        app.submit_text(&transport, "hello").expect("send");
    }

    fn reply_ends(app: &mut App) {
        crate::core::events::finish_turn(app, crate::core::events::TurnOutcome::Completed);
    }

    fn says_deleted(app: &App) -> bool {
        app.notice_text()
            .is_some_and(|notice| notice.contains("was deleted outside this window"))
    }

    #[test]
    fn a_chat_deleted_under_its_window_is_noticed_once() {
        let mut app = App::new();
        let database = canonical_session_store_path(&app.project_root);
        std::fs::create_dir_all(database.parent().expect("folder")).expect("folder");
        let store = open_canonical_store(database).expect("store");
        let runtime = tokio::runtime::Runtime::new().expect("runtime");
        let delete = |app: &App| {
            let id = app.session_id.as_deref().expect("chat");
            runtime.block_on(store.hard_delete(id)).expect("delete");
        };
        app.session_id = Some("new".to_string());
        app.active_session_changed();
        send(&mut app);
        assert!(!says_deleted(&app), "nothing is saved yet");
        reply_ends(&mut app);
        assert!(!says_deleted(&app), "the first reply saves it");

        delete(&app);
        send(&mut app);
        assert!(says_deleted(&app), "deleted between two messages");
        reply_ends(&mut app);
        send(&mut app);
        assert!(!says_deleted(&app), "said once");

        delete(&app);
        reply_ends(&mut app);
        assert!(says_deleted(&app), "deleted during a reply");
        send(&mut app);
        assert!(!says_deleted(&app), "said once");
    }

    #[test]
    fn a_window_protects_only_the_chat_it_shows() {
        let mut app = App::new();
        let root = app.project_root.clone();
        let can_go = |id: &str| Deletion::claim(&root, [id]).is_ok();
        app.session_id = Some("first".to_string());
        app.active_session_changed();
        assert!(!can_go("first"));
        app.session_id = Some("second".to_string());
        app.active_session_changed();
        assert!(can_go("first"));
        assert!(!can_go("second"));
        drop(app);
        assert!(can_go("second"));
    }
}
