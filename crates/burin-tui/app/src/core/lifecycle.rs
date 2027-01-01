//! Shared lifecycle teardown for cancel, clear, and quit entry points.

use std::future::Future;
use std::time::Duration;

use anyhow::Result;
use burin_tui_engine::{AcpClientTransport, HostResponse};
use burin_tui_state::{AgentStatus, StatusNotice, ToolStatus};
use ratatui::crossterm::event::{KeyCode, KeyEventKind, KeyModifiers};
use serde_json::{json, Value};
use tokio::sync::mpsc::UnboundedReceiver;

use super::app::{App, ApprovalReplyKind, PendingApproval, WaitingApproval};
use super::runtime::AppInput;

/// Status-bar text drawn the moment a quit is accepted, while the exit path
/// stops background commands and removes private inputs.
pub const QUITTING_NOTICE: &str = "Quitting… (Ctrl+C again to force)";

/// How long quitting may spend on its exit work (discarding an unused launch
/// seed, removing private inputs) before the terminal is handed back.
pub const QUIT_EXIT_BUDGET: Duration = Duration::from_millis(1500);

/// Store work a quit defers until "Quitting…" is on screen.
///
/// Discarding a launch seed that never wrote an event is a SQLite write, and a
/// locked store holds it for the store's busy timeout. Run inside
/// [`request_quit`](App::request_quit), that wait kept the keypress from
/// drawing anything; the exit path now runs it under [`QUIT_EXIT_BUDGET`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QuitStoreCleanup {
    project_root: String,
    session_id: String,
}

impl QuitStoreCleanup {
    /// Blocking: call it off the UI thread.
    pub fn run(self) -> Result<()> {
        burin_tui_util::conversation_store::close_unused_interactive_session(
            &self.project_root,
            &self.session_id,
        )
    }
}

/// How the bounded exit work ended.
#[derive(Debug, PartialEq, Eq)]
pub enum QuitExit<T> {
    Finished(T),
    /// The budget ran out first; whatever was still running is abandoned.
    OverBudget,
    /// A second Ctrl+C ended the wait.
    Forced,
}

/// Run the exit-time `work` under `budget` while still reading keys, so
/// neither a slow store nor a slow private-input acknowledgement holds the terminal, and a
/// second Ctrl+C ends the wait at once.
pub async fn run_quit_exit<F: Future>(
    keys: &mut UnboundedReceiver<AppInput>,
    budget: Duration,
    work: F,
) -> QuitExit<F::Output> {
    match run_until_force_quit(keys, tokio::time::timeout(budget, work)).await {
        None => QuitExit::Forced,
        Some(Err(_elapsed)) => QuitExit::OverBudget,
        Some(Ok(output)) => QuitExit::Finished(output),
    }
}

/// Drive the exit-time `work` while still reading keys, so a second Ctrl+C
/// ends a slow exit instead of leaving the terminal unresponsive.
///
/// Returns `None` when the person forced the exit before `work` finished.
pub async fn run_until_force_quit<F: Future>(
    keys: &mut UnboundedReceiver<AppInput>,
    work: F,
) -> Option<F::Output> {
    tokio::pin!(work);
    let mut keys_open = true;
    loop {
        tokio::select! {
            output = &mut work => return Some(output),
            input = keys.recv(), if keys_open => match input {
                Some(AppInput::Key(key))
                    if key.kind != KeyEventKind::Release
                        && key.code == KeyCode::Char('c')
                        && key.modifiers.contains(KeyModifiers::CONTROL) =>
                {
                    return None;
                }
                Some(_) => {}
                None => keys_open = false,
            },
        }
    }
}

/// What [`App::interrupt_in_flight`] actually stood down, so a lifecycle
/// command can craft a precise notice without re-inspecting app state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InterruptOutcome {
    /// True iff anything was in flight (a turn, a parked prompt, and/or a
    /// pending approval).
    pub interrupted: bool,
    /// True iff a turn's prompt was on the wire, so `session/cancel` was sent.
    /// A prompt withdrawn while parked on its checkpoint counts toward
    /// `interrupted` only: nothing reached Harn to cancel.
    pub turn_was_active: bool,
    /// True iff the `session/cancel` notification reached Harn. `false` means
    /// the turn was finalized locally but the engine may still be finishing,
    /// or, with `parked_prompt_withdrawn`, that no cancel was sent because the
    /// prompt never reached Harn.
    pub cancel_delivered: bool,
    /// True iff a prompt parked on its pre-turn checkpoint was withdrawn
    /// locally before it was sent.
    pub parked_prompt_withdrawn: bool,
    /// Name of a deferred conversation command discarded with a parked prompt.
    pub discarded_deferred_command: Option<String>,
}

impl WaitingApproval {
    pub(in crate::core) fn refuse(self, transport: &dyn AcpClientTransport) -> Result<()> {
        match self {
            Self::Card(card) => {
                if let Some(reply) = card.program_reply {
                    let _ = reply
                        .send(crate::commands::run_program::ProgramApprovalDecision::Cancelled);
                }
            }
            Self::Request {
                id, method, params, ..
            } => {
                if let Some(reply) = super::runtime::stopped_turn_consent_reply(&method, &params) {
                    transport.respond_to_host(id, HostResponse::Ok(reply))?;
                }
            }
        }
        Ok(())
    }
}

impl App {
    /// An idle turn may still own background commands from an earlier turn.
    pub fn stop_idle_background_commands(&self, transport: &dyn AcpClientTransport) -> Result<()> {
        if !self.background_commands.any_running() {
            return Ok(());
        }
        let session_id = self.session_id.as_deref().ok_or_else(|| {
            anyhow::anyhow!("Cannot stop background commands without an active session")
        })?;
        transport.notify(
            burin_tui_protocol::method::SESSION_CANCEL,
            burin_tui_protocol::session_cancel_params(session_id),
        )?;
        Ok(())
    }

    /// Preserve the stopped prompt's receipt before either teardown owner
    /// clears its identity. A parked prompt has no response to await.
    pub(in crate::core) fn remember_active_stop_receipt(&mut self) {
        if let Some(id) = self.active_prompt_id.filter(|_| self.session_id.is_some()) {
            self.cancelled_prompt_receipts.remember(id, &self.turn_acc);
        }
    }

    /// Take the pending approval for answering. This is the one place a card
    /// leaves the modal with a decision, so it also closes the tool row's
    /// approval-wait clock: the time the user spent on the card is folded out
    /// of the row's action duration (dogfood #7). Client-originated cards
    /// (stop, workspace trust) never opened a wait, so the close is a no-op.
    pub(in crate::core) fn take_pending_approval(&mut self) -> Option<PendingApproval> {
        let pending = self.approval.take()?;
        self.restore_draft_behind_question();
        self.timeline.end_tool_approval_waits();
        Some(pending)
    }

    /// Whether a new card waits: for the open one, which would never get its
    /// answer, or for a key or secret being entered, whose Enter would answer
    /// the card and whose text a question would show and send.
    pub fn card_must_wait(&self) -> bool {
        self.approval.is_some() || self.pending_credential_entry.is_some()
    }

    /// Open a card now or keep it in line.
    pub(in crate::core) fn show_or_queue_approval(&mut self, card: PendingApproval) {
        if self.card_must_wait() {
            self.queue_approval(WaitingApproval::Card(Box::new(card)));
            return;
        }
        self.open_card(card);
    }

    /// Put a request on the screen. Keys typed until now were not meant for it.
    pub(in crate::core) fn open_card(&mut self, card: PendingApproval) {
        self.keys_ignored_since = Some(tokio::time::Instant::now());
        self.approval = Some(card);
        self.runtime.set_status(AgentStatus::AwaitingApproval);
    }

    /// Queue a host request if its card must wait. Returns whether it waits.
    pub(in crate::core) fn request_waits(
        &mut self,
        id: &Value,
        method: &str,
        params: &Value,
    ) -> bool {
        let waits = self.card_must_wait();
        if waits {
            self.queue_approval(WaitingApproval::Request {
                session: self.session_id.clone(),
                prompt: self.active_prompt_id,
                id: id.clone(),
                method: method.to_string(),
                params: params.clone(),
            });
        }
        waits
    }

    fn queue_approval(&mut self, waiting: WaitingApproval) {
        self.waiting_approvals.push_back(waiting);
        self.count_waiting_approvals();
    }

    pub(in crate::core) fn count_waiting_approvals(&mut self) {
        if let Some(open) = self.approval.as_mut() {
            open.state.waiting = self.waiting_approvals.len();
        }
    }

    /// Whether a key pressed now was meant for what was there before the card:
    /// the request just answered, or the message field.
    pub(in crate::core) fn approval_ignores_keys(&self) -> bool {
        const PAUSE: Duration = Duration::from_millis(500);
        self.approval
            .as_ref()
            .is_some_and(|open| open.program_reply.is_some() || !open.wire_id.is_null())
            && self
                .keys_ignored_since
                .is_some_and(|at| at.elapsed() < PAUSE)
    }

    /// Refuse every request the person never saw.
    pub(in crate::core) fn refuse_waiting_approvals(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<()> {
        while let Some(waiting) = self.waiting_approvals.pop_front() {
            waiting.refuse(transport)?;
        }
        Ok(())
    }

    /// Answer and clear a pending approval so teardown never strands Harn's
    /// blocked permission waiter. A spend-limit stop card has no wire waitpoint.
    pub fn answer_pending_approval_cancelled(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<bool> {
        let Some(pending) = self.take_pending_approval() else {
            return Ok(false);
        };
        if pending.request.request_id == burin_tui_render::STOP_CARD_REQUEST_ID
            || pending.request.request_id == burin_tui_render::WORKSPACE_TRUST_REQUEST_ID
            || pending.request.request_id
                == super::app::project_permissions::PROJECT_PERMISSIONS_REQUEST
            || pending.request.request_id == super::app::folder_consent::FOLDER_CONSENT_REQUEST
        {
            return Ok(true);
        }
        if let Some(reply) = pending.program_reply {
            let _ = reply.send(crate::commands::run_program::ProgramApprovalDecision::Cancelled);
        } else {
            let response = match pending.reply_kind {
                ApprovalReplyKind::CommandConsent => json!({
                    "approved": false,
                    "reason": "cancelled by user",
                }),
                ApprovalReplyKind::AcpPermission => burin_tui_render::permission_cancelled(),
                ApprovalReplyKind::Question { .. } => json!(super::question::NO_ANSWER),
            };
            transport.respond_to_host(pending.wire_id, HostResponse::Ok(response))?;
        }
        Ok(true)
    }

    /// Coherently stand down all in-flight work before a lifecycle command.
    /// Local state is always finalized even when an approval reply or cancel
    /// notification cannot reach the transport.
    pub fn interrupt_in_flight(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<InterruptOutcome> {
        let approval_was_pending = self.approval.is_some();
        let approval_result = self
            .answer_pending_approval_cancelled(transport)
            .and_then(|_| self.refuse_waiting_approvals(transport));
        // A prompt parked on its checkpoint has not reached Harn, so there is
        // nothing to cancel on the wire: withdraw it locally, or its worker
        // would send it after the session was stood down.
        let checkpoint_cancellation = super::actions::cancel_pending_checkpoint_submission(self);
        let was_parked = checkpoint_cancellation.is_some();
        let discarded_deferred_command =
            checkpoint_cancellation.and_then(|cancelled| cancelled.deferred_command);
        // Harn's pending messages go before the cancel, which they survive.
        let withdrew_messages = self.withdraw_pending_deliveries(transport) > 0;
        let was_active = self.is_turn_active();
        // Nothing went out for a parked prompt, so there is no delivery to
        // claim for it.
        let mut cancel_delivered = !was_parked;
        if was_active {
            self.remember_active_stop_receipt();
            cancel_delivered = match self.session_id.clone() {
                Some(session_id) => transport
                    .notify(
                        burin_tui_protocol::method::SESSION_CANCEL,
                        burin_tui_protocol::session_cancel_params(&session_id),
                    )
                    .is_ok(),
                None => false,
            };
            self.finish_in_flight_tool_calls_cancelled();
            self.timeline.finish_streaming();
            self.runtime.set_status(AgentStatus::Idle);
            self.take_turn_identity();
            self.ignore_late_turn_frames = true;
        }
        approval_result?;
        Ok(InterruptOutcome {
            interrupted: approval_was_pending || was_parked || was_active || withdrew_messages,
            turn_was_active: was_active,
            cancel_delivered,
            parked_prompt_withdrawn: was_parked,
            discarded_deferred_command,
        })
    }

    /// Stand down any active turn or approval before leaving the application.
    ///
    /// An idle session can still own background commands an earlier turn
    /// started, and only Harn's `session/cancel` notification reaches them.
    /// Harn stops them as soon as its request loop reads the notification,
    /// normally well before the exit path shuts the engine down. A shutdown
    /// that wins that race drops the notification; Harn's owner-death guardian
    /// then stops the commands when this process exits. An active turn was
    /// already cancelled by [`App::interrupt_in_flight`].
    pub fn request_quit(&mut self, transport: &dyn AcpClientTransport) {
        let outcome = self.interrupt_in_flight(transport);
        let _ = self.close_session_inputs(transport);
        self.discard_deferred_conversation_command();
        // Quit supersedes reconfiguration. Discard the unsaved choice so the
        // outer loop reaches bounded exit instead of retrying engine retirement.
        // This does not claim quiescence or authorize a replacement runtime.
        self.pending_privacy_edit = None;
        self.restart_harn_requested = false;
        if let Some(session_id) = self.session_id.clone() {
            if !matches!(
                outcome,
                Ok(outcome) if outcome.turn_was_active || outcome.parked_prompt_withdrawn
            ) {
                let _ = transport.notify(
                    burin_tui_protocol::method::SESSION_CANCEL,
                    burin_tui_protocol::session_cancel_params(&session_id),
                );
            }
            self.quit_store_cleanup = Some(QuitStoreCleanup {
                project_root: self.project_root.clone(),
                session_id,
            });
        }
        self.ui
            .set_notice(Some(StatusNotice::sticky(QUITTING_NOTICE.to_string())));
        self.should_quit = true;
    }

    /// Close every in-flight call as stopped, not failed, and wait for Harn's
    /// typed terminal update to say what each one did (bc#10610).
    ///
    /// A call the person stopped has not reported an outcome. Calling it failed
    /// told them an edit had not landed when its write was already on disk.
    pub(crate) fn finish_in_flight_tool_calls_cancelled(&mut self) {
        let in_flight: Vec<_> = self
            .timeline
            .tool_calls()
            .filter(|entry| !entry.status.is_terminal())
            .map(|entry| {
                let current = self
                    .timeline
                    .tool_call(&entry.id)
                    .is_some_and(|live| live.row_key == entry.row_key);
                (entry.row_key, entry.id.clone(), current)
            })
            .collect();
        for (row_key, id, current) in in_flight {
            self.timeline.set_tool_row_state(
                row_key,
                ToolStatus::Interrupted,
                Some(stopped_tool_call_preview(None).to_string()),
            );
            if current {
                self.stopped_tool_calls.insert(id);
            }
        }
    }
}

/// What a stopped call's row says it did, from Harn's typed mutation status.
/// `None` is the interrupt's own wording before Harn's update arrives.
pub(crate) fn stopped_tool_call_preview(
    mutation: Option<burin_tui_protocol::ToolMutationStatus>,
) -> &'static str {
    use burin_tui_protocol::ToolMutationStatus;
    match mutation {
        Some(ToolMutationStatus::Applied) => "stopped after its change was applied",
        Some(ToolMutationStatus::Unchanged | ToolMutationStatus::NotApplied) => {
            "stopped before it changed anything"
        }
        Some(ToolMutationStatus::Unknown) | None => {
            "stopped while running; it may already have taken effect"
        }
    }
}
