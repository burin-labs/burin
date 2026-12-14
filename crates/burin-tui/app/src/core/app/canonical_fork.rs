//! Fork only the exact history prefix acknowledged by the active Harn session.

use burin_tui_engine::AcpClientTransport;
use burin_tui_protocol::{HarnCanonicalHistoryBoundaries, HarnCanonicalSessionBoundary};
use burin_tui_util::workspace_anchor::WorkspaceAnchorCommand;
use serde_json::{json, Value};

use super::rewind::{RewindTarget, REWIND_IN_FLIGHT};
use super::{App, PendingCommandResponse, QueuedForkToNewSessionLoad};

pub(super) enum ForkHandoff {
    Rewind(String),
    Reanchor(WorkspaceAnchorCommand),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CanonicalForkRequest {
    session_id: String,
    beginning: bool,
    title: String,
    reanchor: Option<WorkspaceAnchorCommand>,
    pub(super) rewind: Option<RewindTarget>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QueuedCanonicalFork {
    request: CanonicalForkRequest,
    boundary: HarnCanonicalSessionBoundary,
}

impl QueuedCanonicalFork {
    pub(super) fn carries_rewind(&self) -> bool {
        self.request.rewind.is_some()
    }
}

impl App {
    pub fn request_canonical_fork(
        &mut self,
        transport: &dyn AcpClientTransport,
        beginning: bool,
        title: String,
        reanchor: Option<WorkspaceAnchorCommand>,
    ) -> Result<(), String> {
        if self.refuse_while_rewinding() {
            return Err(REWIND_IN_FLIGHT.to_string());
        }
        self.request_fork(transport, beginning, title, reanchor, None)
    }

    /// Fork just before `target`'s prompt and switch to the fork.
    pub(super) fn request_rewind_fork(
        &mut self,
        transport: &dyn AcpClientTransport,
        target: RewindTarget,
    ) -> Result<(), String> {
        self.request_fork(transport, false, "rewind".to_string(), None, Some(target))
    }

    fn request_fork(
        &mut self,
        transport: &dyn AcpClientTransport,
        beginning: bool,
        title: String,
        reanchor: Option<WorkspaceAnchorCommand>,
        rewind: Option<RewindTarget>,
    ) -> Result<(), String> {
        let session_id = self
            .session_id
            .clone()
            .ok_or("No active session yet - engine still starting.")?;
        if self.queued_canonical_fork.is_some()
            || self.pending_command_responses.values().any(|pending| {
                matches!(
                    pending,
                    PendingCommandResponse::CanonicalForkHistory(_)
                        | PendingCommandResponse::ForkSession
                        | PendingCommandResponse::ForkToNewSession { .. }
                        | PendingCommandResponse::RewindFork { .. }
                )
            })
        {
            return Err(burin_tui_util::localization::translate(
                "A conversation fork is already in progress.",
            )
            .to_string());
        }
        let id = transport
            .request(
                burin_tui_protocol::method::SESSION_HISTORY_BOUNDARIES,
                json!({"sessionId": session_id}),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not read conversation history: {error}",
                    error = error
                )
            })?;
        self.track_command_response(
            id,
            PendingCommandResponse::CanonicalForkHistory(CanonicalForkRequest {
                session_id,
                beginning,
                title,
                reanchor,
                rewind,
            }),
        );
        Ok(())
    }

    pub(super) fn accept_canonical_fork_history(
        &mut self,
        request: CanonicalForkRequest,
        result: &Value,
    ) {
        let selected = acknowledged_boundary(&request, result);
        match selected {
            Ok(boundary) if self.session_id.as_deref() == Some(request.session_id.as_str()) => {
                self.queued_canonical_fork = Some(QueuedCanonicalFork { request, boundary });
            }
            Ok(_) => self.rewind_fork_failed(
                "Ignored fork history because the active conversation changed.",
            ),
            Err(error) => self.rewind_fork_failed(&error),
        }
    }

    pub fn request_queued_canonical_fork(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        let Some(queued) = self.queued_canonical_fork.take() else {
            return Ok(());
        };
        if self.session_id.as_deref() != Some(queued.request.session_id.as_str()) {
            self.rewind_fork_failed(burin_tui_util::localization::translate(
                "Ignored fork history because the active conversation changed.",
            ));
            return Ok(());
        }
        // The fork keeps its own copy of the file history, so a later rewind
        // inside it can still restore files.
        let mut params = json!({
            "sessionId": queued.request.session_id,
            "canonicalBoundary": queued.boundary,
            "inheritWorkspaceCheckpoint": true,
        });
        if !queued.request.title.is_empty() {
            params["branch_name"] = json!(queued.request.title);
        }
        let id = match transport.request(burin_tui_protocol::method::SESSION_FORK, params) {
            Ok(id) => id,
            Err(error) => {
                self.rewind_fork_failed(&burin_tui_util::localized_format!(
                    "Could not fork the conversation: {error}",
                    error = error
                ));
                return Ok(());
            }
        };
        let source_session_id = queued.request.session_id;
        let pending = match (queued.request.rewind, queued.request.reanchor) {
            (Some(target), _) => PendingCommandResponse::RewindFork {
                source_session_id,
                prompt: target.prompt,
            },
            (None, Some(reanchor)) => PendingCommandResponse::ForkToNewSession {
                source_session_id,
                reanchor,
            },
            (None, None) => PendingCommandResponse::ForkSession,
        };
        self.track_command_response(id, pending);
        self.set_ui_notice(Some(
            "Forking acknowledged conversation history.".to_string(),
        ));
        Ok(())
    }

    pub(super) fn fork_source_is_current(&self, source_session_id: &str) -> bool {
        self.session_id.as_deref() == Some(source_session_id)
            && !self.turn_in_flight()
            && self.pending_session_load.is_none()
            && self.pending_session_recap_restore.is_none()
    }

    pub(super) fn handle_switching_fork_result(
        &mut self,
        result: &Value,
        source_session_id: String,
        handoff: ForkHandoff,
    ) {
        let Some(session_id) = distinct_fork_session_id(result, &source_session_id) else {
            self.rewind_fork_failed("Could not confirm a distinct forked conversation.");
            return;
        };
        if !self.fork_source_is_current(&source_session_id)
            || (matches!(handoff, ForkHandoff::Rewind(_)) && !self.composer.is_empty())
        {
            self.rewind_fork_failed("The fork was created, but your current conversation or draft changed. Find the fork in /sessions.");
            return;
        }
        let (reanchor, rewind_prompt) = match handoff {
            ForkHandoff::Rewind(prompt) => (None, Some(prompt)),
            ForkHandoff::Reanchor(anchor) => (Some(anchor), None),
        };
        self.queued_fork_to_new_session_load = Some(QueuedForkToNewSessionLoad {
            session_id: session_id.clone(),
            parent_session_id: Some(source_session_id),
            reanchor,
            rewind_prompt,
        });
        self.set_ui_notice(Some(format!(
            "Forked session {session_id}; loading the fork."
        )));
    }
}

pub(super) fn distinct_fork_session_id(result: &Value, source_session_id: &str) -> Option<String> {
    super::super::restore::session_id_from_restore_result(result)
        .filter(|id| !id.trim().is_empty() && id != source_session_id)
}

fn acknowledged_boundary(
    request: &CanonicalForkRequest,
    result: &Value,
) -> Result<HarnCanonicalSessionBoundary, String> {
    let history: HarnCanonicalHistoryBoundaries =
        serde_json::from_value(result.clone()).map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not decode acknowledged conversation history: {error}",
                error = error
            )
        })?;
    let mut boundary = history.tip;
    if boundary.session_id != request.session_id
        || boundary.schema != "harn.canonical_session_boundary.v1"
        || boundary.event_id.is_some() != boundary.record_hash.is_some()
        || boundary
            .record_hash
            .as_ref()
            .is_some_and(|hash| hash.is_empty())
    {
        return Err(burin_tui_util::localization::translate(
            "The runtime returned an invalid or foreign conversation boundary.",
        )
        .to_string());
    }
    if let Some(target) = &request.rewind {
        let position = history
            .positions
            .iter()
            .find(|position| target.anchor.names(position))
            .ok_or("That message is no longer in this conversation's history.")?;
        boundary = position.before_boundary.clone();
        if boundary.session_id != request.session_id
            || boundary.event_id.is_some() != boundary.record_hash.is_some()
        {
            return Err(burin_tui_util::localization::translate(
                "The runtime returned an invalid boundary for that message.",
            )
            .to_string());
        }
    } else if request.beginning {
        boundary.event_id = None;
        boundary.record_hash = None;
    }
    Ok(boundary)
}

#[cfg(test)]
#[path = "canonical_fork_runtime_tests.rs"]
mod runtime_tests;

#[cfg(test)]
mod tests {
    use super::super::rewind::RewindAnchor;
    use super::*;
    use burin_tui_engine::ChannelTransport;

    fn boundary(event_id: Option<u64>) -> Value {
        json!({"schema":"harn.canonical_session_boundary.v1", "session_id":"parent",
            "event_id":event_id, "record_hash":event_id.map(|id| format!("hash-{id}"))})
    }

    fn history() -> Value {
        // Durable metadata and tool rows make visible positions non-contiguous.
        json!({"tip":boundary(Some(29)), "positions":[
            {"source_event_id":"user-opaque", "origin_session_id":"origin",
                "before_boundary":boundary(None), "boundary":boundary(Some(7))},
            {"source_event_id":"assistant-opaque", "origin_session_id":"origin",
                "before_boundary":boundary(Some(22)), "boundary":boundary(Some(24))}
        ]})
    }

    #[test]
    fn canonical_fork_sends_acknowledged_tip_and_beginning_not_display_counts() {
        for (beginning, expected) in [(false, boundary(Some(29))), (true, boundary(None))] {
            let (transport, mut requests) = ChannelTransport::for_test();
            let mut app = App::new();
            app.session_id = Some("parent".to_string());
            app.request_canonical_fork(&transport, beginning, "branch".to_string(), None)
                .unwrap();
            let query = requests.try_recv().unwrap();
            assert_eq!(query["method"], "harn.session_history.boundaries");
            assert_eq!(query["params"], json!({"sessionId":"parent"}));
            assert!(
                requests.try_recv().is_err(),
                "fork must wait for acknowledgement"
            );
            assert!(app.handle_command_response(&query["id"], &history()));
            app.request_queued_canonical_fork(&transport).unwrap();
            let fork = requests.try_recv().unwrap();
            assert_eq!(fork["method"], "session/fork");
            assert_eq!(
                fork["params"]["canonicalBoundary"],
                serde_json::to_value(
                    serde_json::from_value::<HarnCanonicalSessionBoundary>(expected).unwrap()
                )
                .unwrap()
            );
            assert_eq!(fork["params"]["branch_name"], "branch");
            assert!(fork["params"].get("title").is_none());
            assert!(fork["params"].get("keepFirst").is_none());
        }
    }

    #[test]
    fn rewind_forks_before_the_chosen_prompt_then_loads_the_fork_with_the_prompt_back() {
        let (transport, mut requests) = ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("parent".to_string());
        app.session_load_supported = true;
        let target = RewindTarget {
            anchor: RewindAnchor::HistoryId("assistant-opaque".to_string()),
            checkpoint_boundary_id: None,
            prompt: "add a subtract function".to_string(),
        };
        app.request_rewind_fork(&transport, target).unwrap();
        let query = requests.try_recv().unwrap();
        assert!(app.handle_command_response(&query["id"], &history()));
        app.request_queued_canonical_fork(&transport).unwrap();
        let fork = requests.try_recv().unwrap();
        assert_eq!(fork["params"]["canonicalBoundary"]["event_id"], 22);
        assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
        assert!(app.composer.is_empty());
        let queued = app
            .queued_fork_to_new_session_load
            .as_ref()
            .expect("fork load queued");
        assert_eq!(queued.session_id, "child");
        assert!(queued.reanchor.is_none());
        app.request_queued_fork_to_new_session_load(&transport)
            .unwrap();
        assert_eq!(requests.try_recv().unwrap()["method"], "session/load");
        assert!(app.composer.is_empty());
        app.announce_rewind_after_load("child");
        assert_eq!(app.composer.text(), "add a subtract function");
    }

    #[test]
    fn delayed_rewind_fork_does_not_replace_a_new_session_or_draft() {
        for situation in ["switched", "switching", "draft", "running"] {
            let (transport, mut requests) = ChannelTransport::for_test();
            let mut app = App::new();
            app.session_id = Some("parent".to_string());
            app.session_load_supported = true;
            let target = RewindTarget {
                anchor: RewindAnchor::HistoryId("assistant-opaque".to_string()),
                checkpoint_boundary_id: None,
                prompt: "original prompt".to_string(),
            };
            app.request_rewind_fork(&transport, target).unwrap();
            let history_request = requests.try_recv().unwrap();
            assert!(app.handle_command_response(&history_request["id"], &history()));
            app.request_queued_canonical_fork(&transport).unwrap();
            let fork = requests.try_recv().unwrap();
            match situation {
                "switched" => app.session_id = Some("other".to_string()),
                "switching" => {
                    app.request_session_load_with_anchor(&transport, "other", "other", None)
                        .unwrap();
                    assert_eq!(requests.try_recv().unwrap()["method"], "session/load");
                }
                "draft" => app.composer.set_text("new draft"),
                "running" => app.active_prompt_id = Some(123),
                _ => unreachable!(),
            }
            assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
            assert!(app.queued_fork_to_new_session_load.is_none(), "{situation}");
            if situation == "draft" {
                assert_eq!(app.composer.text(), "new draft");
            } else {
                assert!(app.composer.is_empty(), "{situation}");
            }
        }
    }

    #[test]
    fn rewind_preserves_drafts_typed_during_the_handoff() {
        for stage in ["before_load", "during_load"] {
            let (transport, mut requests) = ChannelTransport::for_test();
            let mut app = App::new();
            app.session_id = Some("parent".to_string());
            app.session_load_supported = true;
            app.request_rewind_fork(
                &transport,
                RewindTarget {
                    anchor: RewindAnchor::HistoryId("assistant-opaque".to_string()),
                    checkpoint_boundary_id: None,
                    prompt: "original prompt".to_string(),
                },
            )
            .unwrap();
            let query = requests.try_recv().unwrap();
            assert!(app.handle_command_response(&query["id"], &history()));
            app.request_queued_canonical_fork(&transport).unwrap();
            let fork = requests.try_recv().unwrap();
            assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
            if stage == "before_load" {
                app.composer.set_text("new draft");
            }
            app.request_queued_fork_to_new_session_load(&transport)
                .unwrap();
            if stage == "before_load" {
                assert!(requests.try_recv().is_err());
            } else {
                assert_eq!(requests.try_recv().unwrap()["method"], "session/load");
                app.composer.set_text("new draft");
                app.announce_rewind_after_load("child");
            }
            assert_eq!(app.composer.text(), "new draft", "{stage}");
        }
    }

    #[test]
    fn queued_rewind_fork_does_not_reparent_an_unrelated_pending_load() {
        let (transport, mut requests) = ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("parent".to_string());
        app.session_load_supported = true;
        let target = RewindTarget {
            anchor: RewindAnchor::HistoryId("assistant-opaque".to_string()),
            checkpoint_boundary_id: None,
            prompt: "original prompt".to_string(),
        };
        app.request_rewind_fork(&transport, target).unwrap();
        let query = requests.try_recv().unwrap();
        assert!(app.handle_command_response(&query["id"], &history()));
        app.request_queued_canonical_fork(&transport).unwrap();
        let fork = requests.try_recv().unwrap();
        assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
        app.request_session_load_with_anchor(&transport, "other", "other", None)
            .unwrap();
        assert_eq!(requests.try_recv().unwrap()["method"], "session/load");
        app.request_queued_fork_to_new_session_load(&transport)
            .unwrap();
        let pending = app
            .pending_session_load
            .as_ref()
            .expect("other load remains pending");
        assert_eq!(pending.session_id, "other");
        assert_eq!(pending.parent_session_id, None);
        assert!(
            requests.try_recv().is_err(),
            "must not load the obsolete child"
        );
    }

    #[test]
    fn delayed_reanchored_fork_does_not_switch_a_different_session() {
        let (transport, mut requests) = ChannelTransport::for_test();
        let mut app = App::new();
        app.session_id = Some("parent".to_string());
        app.request_canonical_fork(
            &transport,
            false,
            "branch".to_string(),
            Some(WorkspaceAnchorCommand::Roots),
        )
        .unwrap();
        let query = requests.try_recv().unwrap();
        assert!(app.handle_command_response(&query["id"], &history()));
        app.request_queued_canonical_fork(&transport).unwrap();
        let fork = requests.try_recv().unwrap();
        app.session_id = Some("other".to_string());
        assert!(app.handle_command_response(&fork["id"], &json!({"sessionId":"child"})));
        assert!(app.queued_fork_to_new_session_load.is_none());
        assert_eq!(app.session_id.as_deref(), Some("other"));
    }

    #[test]
    fn rewind_fork_requires_a_distinct_nonempty_child_identity() {
        for result in [
            json!({}),
            json!({"sessionId":""}),
            json!({"sessionId":"parent"}),
        ] {
            let (transport, mut requests) = ChannelTransport::for_test();
            let mut app = App::new();
            app.session_id = Some("parent".to_string());
            app.request_rewind_fork(
                &transport,
                RewindTarget {
                    anchor: RewindAnchor::HistoryId("assistant-opaque".to_string()),
                    checkpoint_boundary_id: None,
                    prompt: "original prompt".to_string(),
                },
            )
            .unwrap();
            let query = requests.try_recv().unwrap();
            assert!(app.handle_command_response(&query["id"], &history()));
            app.request_queued_canonical_fork(&transport).unwrap();
            let fork = requests.try_recv().unwrap();
            assert!(app.handle_command_response(&fork["id"], &result));
            assert!(app.queued_fork_to_new_session_load.is_none(), "{result}");
            assert!(app.composer.is_empty(), "{result}");
        }
    }

    #[test]
    fn canonical_fork_refuses_unreported_foreign_and_stale_history_without_a_fork() {
        for (result, switch_session) in [
            (json!({}), false),
            (
                {
                    let mut value = history();
                    value["tip"]["session_id"] = json!("foreign");
                    value
                },
                false,
            ),
            (
                {
                    let mut value = history();
                    value["tip"]["record_hash"] = Value::Null;
                    value
                },
                false,
            ),
            (history(), true),
        ] {
            let (transport, mut requests) = ChannelTransport::for_test();
            let mut app = App::new();
            app.session_id = Some("parent".to_string());
            app.request_canonical_fork(&transport, false, String::new(), None)
                .unwrap();
            let query = requests.try_recv().unwrap();
            if switch_session {
                app.session_id = Some("other".to_string());
            }
            assert!(app.handle_command_response(&query["id"], &result));
            app.request_queued_canonical_fork(&transport).unwrap();
            assert!(
                requests.try_recv().is_err(),
                "invalid history must not trigger a fork"
            );
            assert!(app.queued_canonical_fork.is_none());
        }
    }

    #[test]
    fn canonical_fork_beginning_is_empty_even_with_metadata_before_the_first_source() {
        let request = CanonicalForkRequest {
            session_id: "parent".to_string(),
            beginning: true,
            title: String::new(),
            reanchor: None,
            rewind: None,
        };
        let mut prefixed_history = history();
        prefixed_history["positions"][0]["before_boundary"] = boundary(Some(5));
        for history in [
            json!({"tip":boundary(None),"positions":[]}),
            json!({"tip":boundary(Some(5)),"positions":[]}),
            prefixed_history,
        ] {
            assert_eq!(
                serde_json::to_value(acknowledged_boundary(&request, &history).unwrap()).unwrap(),
                serde_json::to_value(
                    serde_json::from_value::<HarnCanonicalSessionBoundary>(boundary(None)).unwrap()
                )
                .unwrap()
            );
        }
        let mut foreign = history();
        foreign["tip"]["session_id"] = json!("foreign");
        assert!(acknowledged_boundary(&request, &foreign).is_err());
    }

    #[test]
    fn canonical_fork_missing_child_identity_never_reports_success() {
        let mut app = App::new();
        app.track_command_response(42, PendingCommandResponse::ForkSession);
        assert!(app.handle_command_response(&json!(42), &json!({})));
        assert!(app
            .ui
            .notice()
            .unwrap()
            .text
            .contains("Could not confirm the fork"));
        app.track_command_response(43, PendingCommandResponse::ForkSession);
        assert!(app.handle_command_response(&json!(43), &json!({"sessionId":"child"})));
        assert_eq!(app.ui.notice().unwrap().text, "Forked conversation child.");
    }
}
