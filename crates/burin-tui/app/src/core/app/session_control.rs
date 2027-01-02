//! Stop and steer arriving from a second process on this machine.
//!
//! The controls themselves are not defined here and neither is their meaning.
//! A stop takes the path the Escape key takes and a steer takes the path a
//! typed mid-turn message takes, so the only thing that differs between a
//! person at the keyboard and a person at another terminal is the trigger.
//!
//! That matters for more than tidiness. The keyboard stop also answers a
//! pending approval, marks in-flight tool calls cancelled, and discards the
//! host-side queue — and a stop that leaves queued work to run afterwards has
//! deferred rather than stopped. A parallel implementation would have to
//! re-earn all three and would lose them quietly.

use std::path::{Path, PathBuf};

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_headless::control_socket::{ControlHandle, RemoteControl, RemoteControlKind};
use burin_tui_host::session_control_endpoint::{self, EndpointGuard};
use burin_tui_protocol::method;
use serde_json::{json, Value};

use super::App;

/// The bound control endpoint and the address record that advertises it.
///
/// One owner, because the two have to move together. The record is keyed by
/// session id, and the endpoint reports a session id in its status that the
/// shipped client matches the caller's argument against. Let those drift and a
/// controller naming the live session is refused for naming it, while the
/// wildcard is accepted and answered with the previous session's identity —
/// the control lands on the right session and reports the wrong one, which is
/// the worse of the two failures because it reads as success.
pub struct SessionControlBinding {
    handle: ControlHandle,
    project_root: PathBuf,
    socket_path: PathBuf,
    /// Dropping this removes the record. `None` once withdrawn.
    record: Option<EndpointGuard>,
    published_id: Option<String>,
}

impl SessionControlBinding {
    pub fn new(project_root: &Path, socket_path: &Path, handle: ControlHandle) -> Self {
        Self {
            handle,
            project_root: project_root.to_path_buf(),
            socket_path: socket_path.to_path_buf(),
            record: None,
            published_id: None,
        }
    }

    pub fn handle(&self) -> &ControlHandle {
        &self.handle
    }

    /// Report whether a turn is in flight.
    ///
    /// Called from the app loop rather than from each place a turn starts or
    /// ends. Turn state changes on several paths — submit, cancel, a terminal
    /// frame, a session load — and a publisher hung off each of them is one
    /// missed path away from a status that says there is live work to stop
    /// when there is none.
    pub fn publish_turn_state(&self, turn_active: bool) {
        if turn_active {
            self.handle.publish_running();
        } else {
            self.handle.publish_idle();
        }
    }

    /// The session can no longer be controlled.
    pub fn publish_finished(&self) {
        self.handle.publish_finished();
    }

    /// The session this endpoint currently advertises, if any.
    pub fn published_id(&self) -> Option<&str> {
        self.published_id.as_deref()
    }

    /// Advertise `session_id` as the session on this socket.
    ///
    /// Called both at bind and every time the app adopts a different session,
    /// which is the same operation: the socket does not move, only the
    /// identity it answers for. Publishing the new record before dropping the
    /// old guard would be wrong if the paths collided, so an unchanged id is
    /// returned early rather than republished.
    ///
    /// On failure the endpoint is withdrawn instead of left as it was. A record
    /// naming a session this process is no longer running points a controller
    /// at a live socket under a stale identity, and the next thing that
    /// controller does is send a stop.
    pub fn adopt(&mut self, session_id: &str) -> Result<(), String> {
        if self.published_id.as_deref() == Some(session_id) {
            return Ok(());
        }
        self.handle.publish_session(session_id);
        match session_control_endpoint::publish(
            &self.project_root,
            session_id,
            &self.socket_path,
            session_control_endpoint::SURFACE_TUI,
        ) {
            Ok(record) => {
                // Assigning drops the previous guard, which unlinks the old
                // record. Ordered after the successful publish so a failure
                // cannot leave the session unreachable by every name at once.
                self.record = Some(record);
                self.published_id = Some(session_id.to_string());
                Ok(())
            }
            Err(error) => {
                self.record = None;
                self.published_id = None;
                Err(error.to_string())
            }
        }
    }
}

impl App {
    /// Apply one control from the local control socket and answer its sender.
    ///
    /// Always answers. A control that is dropped without an answer closes the
    /// controller's read with no response, which it reports as undelivered —
    /// indistinguishable from a control this process never received.
    pub fn apply_session_control(
        &mut self,
        transport: &dyn AcpClientTransport,
        mut control: RemoteControl,
    ) -> Result<()> {
        let outcome = match control.kind {
            RemoteControlKind::Stop => self.apply_session_control_stop(transport),
            // Only a pool worker's ceiling is moved from outside; an
            // interactive session's is the person's own setting.
            RemoteControlKind::SetBudget => Err(burin_tui_util::localization::translate(
                "this session's spend ceiling is set in the session; it is not moved over the control socket",
            )
            .to_string()),
            RemoteControlKind::Steer => {
                match self.apply_session_control_steer(
                    transport,
                    control.text.clone(),
                    control.message_id.clone(),
                    control.goal.as_ref().map(|goal| goal.objective.as_str()),
                ) {
                    // Answered when Harn inserts the steer, with its id.
                    Ok(request_id) => {
                        if let Some(binding) = &self.session_control {
                            binding.handle().record_accepted();
                        }
                        self.pending_session_control_steers
                            .insert(request_id, control);
                        return Ok(());
                    }
                    Err(error) => Err(error),
                }
            }
        };
        // Counted here rather than at the socket, because the socket only
        // knows a frame parsed; whether the session could act on it is decided
        // above. A controller reading the count after a refusal would
        // otherwise be told the refusal was an accepted control.
        if outcome.is_ok() {
            if let Some(binding) = &self.session_control {
                binding.handle().record_accepted();
            }
        }
        control.ack(outcome);
        Ok(())
    }

    fn apply_session_control_stop(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<Value, String> {
        if self.session_id.is_none() {
            return Err(burin_tui_util::localization::translate(
                "this session is not addressable yet; no stop was sent",
            )
            .to_string());
        }
        if self.turn_waiting_for_checkpoint() {
            return Err(
                burin_tui_util::localization::translate("the turn has not started; its safety checkpoint is still being taken, so no stop can be sent yet")
                    .to_string(),
            );
        }
        // Refused by name rather than answered with a cheerful nothing. The
        // keyboard path returns early when idle, while a parked prompt is only
        // withdrawn locally; neither case delivered `session/cancel` to Harn.
        if !self.is_turn_active() {
            return Err(burin_tui_util::localization::translate(
                "no turn is running; nothing was stopped",
            )
            .to_string());
        }
        // Counted before the cancel, because cancelling marks every in-flight
        // row terminal and would inflate the position the control fired at.
        let settled = self.settled_tool_calls();
        // Published before the cancel, because the cancel settles the turn
        // synchronously here: after it, the honest state is idle, and a
        // controller polling across the stop would never see that its stop was
        // in progress.
        if let Some(binding) = &self.session_control {
            binding.handle().publish_stopping();
        }
        super::super::events::cancel_turn(self, transport).map_err(|error| error.to_string())?;
        self.set_ui_notice(Some("Stopped by a local controller.".to_string()));
        // The shape the shipped controller reads. "accepted", not "sent": the
        // cancel frame is out and this session has already left the turn, so
        // this is a delivery fact. A different shape here would read to that
        // controller as a stop it could not confirm.
        Ok(json!({
            "delivery": "accepted",
            "method": method::SESSION_CANCEL,
            "firedAtToolCalls": settled,
        }))
    }

    fn apply_session_control_steer(
        &mut self,
        transport: &dyn AcpClientTransport,
        text: Option<String>,
        message_id: Option<String>,
        objective: Option<&str>,
    ) -> Result<u64, String> {
        let Some(text) = text else {
            return Err("steer carried no text".to_string());
        };
        if self.session_id.is_none() {
            return Err(burin_tui_util::localization::translate(
                "this session is not addressable yet; no steer was sent",
            )
            .to_string());
        }
        // A steer redirects a turn that is running. With no turn there is
        // nothing to redirect, and submitting the text would silently start a
        // new one instead — which is a different capability, and the one this
        // transport refuses by name. Say so rather than doing it.
        if self.turn_waiting_for_checkpoint() {
            return Err(
                burin_tui_util::localization::translate("the turn has not started; its safety checkpoint is still being taken, so there is nothing to steer yet")
                    .to_string(),
            );
        }
        if !self.is_turn_active() {
            return Err(burin_tui_util::localization::translate(
                "no turn is running; a steer redirects a running turn and starts none",
            )
            .to_string());
        }
        // The same path a typed mid-turn message takes, so the steer is
        // visible to the person at the terminal rather than arriving
        // invisibly. Deliberately not the composer submit action: that one
        // sends whatever is in the composer, so it would destroy a half-typed
        // message belonging to the person sitting there. And a steer whatever
        // the composer's mid-turn setting: the controller already named it.
        let request_id = self
            .submit_text_as_steer(transport, &text, message_id, objective)
            .map_err(|error| error.to_string())?;
        self.set_ui_notice(Some("Steered by a local controller.".to_string()));
        Ok(request_id)
    }

    /// Hold the chat now active, and re-advertise the control endpoint for it.
    ///
    /// Loading or continuing a session replaces `session_id` while the endpoint
    /// keeps answering for its predecessor. The record is filed under the old
    /// name, so the session a person is looking at cannot be discovered, and
    /// the status the client matches against still names the old session, so
    /// naming the live one is refused. Called from the one place that adopts a
    /// session, for the same reason lineage is re-hydrated there.
    pub fn active_session_changed(&mut self) {
        self.hold_shown_chat();
        let Some(session_id) = self.session_id.clone() else {
            return;
        };
        let Some(binding) = &mut self.session_control else {
            return;
        };
        if let Err(error) = binding.adopt(&session_id) {
            self.session_control = None;
            self.set_ui_notice(Some(format!(
                "This session is no longer reachable from another process: {error}"
            )));
        }
    }

    /// Bring the control endpoint's reported state in line with this session.
    ///
    /// Cheap enough to call every iteration: it takes one lock and writes a
    /// `&'static str`. Doing it on a schedule rather than on an event is the
    /// point, because the schedule cannot miss a transition.
    pub fn sync_session_control_state(&mut self) {
        if self.session_id.is_none() {
            return;
        }
        let turn_active = self.turn_in_flight();
        if let Some(binding) = &self.session_control {
            binding.publish_turn_state(turn_active);
        }
    }

    /// Say the session is gone, on the way out.
    pub fn finish_session_control(&mut self) {
        if let Some(binding) = &self.session_control {
            binding.publish_finished();
        }
    }

    /// Tool calls in this session that have reached a terminal status.
    ///
    /// Counted rather than omitted because the controller renders the position
    /// a control fired at, and a missing count renders as zero — a position
    /// nothing measured, reported as though it had been.
    fn settled_tool_calls(&self) -> u64 {
        self.timeline
            .tool_calls()
            .filter(|entry| entry.status.is_terminal())
            .count() as u64
    }
}
