//! Mid-run controls for one headless turn, in one place.
//!
//! Moved out of `engine_driver.rs` for the same reason `prompt_drain.rs` was:
//! that file has a length cap, and this is a self-contained topic. What lives
//! here is everything that decides *when* a control is sent on the live ACP
//! transport, from either of the two sources a headless run has:
//!
//! - a **declared** plan (`--control-events`), fired by settled tool-call
//!   threshold, owned by [`ControlDispatch`];
//! - a **remote** controller on the run's control socket, attached by
//!   [`attach_remote_controls`].
//!
//! Neither decides what a stop or a steer *means*. Both send the same ACP
//! frames the TUI sends for Esc and for a composer submit during a live turn,
//! built by the same `burin_tui_protocol` helpers, so Harn stays the single
//! semantic owner.
//!
//! A steer is a delivery prompt whose request stays open until Harn inserts
//! it, so both sources send it through one [`PromptDeliveries`] ledger the
//! drain settles. That ledger is also what keeps the run alive past its own
//! prompt's answer: a steer the turn ended before taking opens the next turn,
//! and the run is not over until that turn is.

use std::sync::Mutex;

use anyhow::{Context, Result};
use burin_tui_engine::AcpClientTransport;
use burin_tui_host::HostSessionControls;
use burin_tui_protocol::PromptDelivery;
use burin_tui_session_core::{DeliveryOutcome, PendingDelivery, PromptDeliveries};

use crate::control_events::{ControlEvent, ControlPlan};
use crate::control_socket::ControlHandle;
use crate::interrupt::StopWatch;

/// The run's delivery prompts, shared by every sender and the drain.
pub(crate) type SharedDeliveries = Mutex<PromptDeliveries>;

/// Send one delivery prompt through the run's ledger.
pub(crate) fn send_delivery<T>(
    deliveries: &SharedDeliveries,
    transport: &T,
    session_id: &str,
    delivery: PromptDelivery,
    blocks: Vec<serde_json::Value>,
    message_id: Option<String>,
    objective: Option<&str>,
) -> Result<PendingDelivery>
where
    T: AcpClientTransport + ?Sized,
{
    deliveries
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .send(
            |method, params| transport.request(method, params),
            session_id,
            delivery,
            blocks,
            message_id,
            objective,
        )
}

/// Withdraw every pending delivery, then cancel the running turn. A pending
/// steer survives `session/cancel` and would open the next turn, which is not
/// what a stop asked for.
pub(crate) fn withdraw_then_cancel<T>(
    deliveries: &SharedDeliveries,
    transport: &T,
    session_id: &str,
) -> Result<()>
where
    T: AcpClientTransport + ?Sized,
{
    deliveries
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .withdraw_all(None, |method, params| transport.notify(method, params))?;
    transport.notify(
        burin_tui_protocol::method::SESSION_CANCEL,
        burin_tui_protocol::session_cancel_params(session_id),
    )
}

/// Sends declared control events on the live ACP transport as the turn's
/// settled tool-call count crosses their thresholds.
///
/// The dispatcher owns only *when*; the frames it sends are the same ACP frames
/// the TUI sends for Esc and for a composer submit during a live turn, so Harn
/// stays the single semantic owner of what a stop and a steer mean.
pub(crate) struct ControlDispatch<'a, F> {
    plan: &'a mut ControlPlan,
    send: F,
    deliveries: &'a SharedDeliveries,
    /// Where a turn Harn opens writes its opener's text, so the pipeline reads
    /// that turn's task rather than the previous one's (bc#9204).
    turn_task: Option<HostSessionControls>,
    /// A turn Harn opened is running, with its opener's request id when this
    /// run sent it.
    harn_turn: Option<Option<u64>>,
}

impl<'a, F> ControlDispatch<'a, F>
where
    F: FnMut(&ControlEvent) -> Result<Option<String>>,
{
    /// `send` returns the message id of a steer it sent.
    pub(crate) fn new(
        plan: &'a mut ControlPlan,
        deliveries: &'a SharedDeliveries,
        send: F,
    ) -> Self {
        Self {
            plan,
            send,
            deliveries,
            turn_task: None,
            harn_turn: None,
        }
    }

    pub(crate) fn with_turn_task(mut self, controls: HostSessionControls) -> Self {
        self.turn_task = Some(controls);
        self
    }

    /// Hand the run's priced spend to the host session, where the worker pool
    /// charges it against the ceiling its workers share.
    pub(crate) fn publish_run_spend(&self, usd: f64) {
        if let Some(controls) = &self.turn_task {
            controls.publish_run_spend(usd);
        }
    }

    fn ledger(&self) -> std::sync::MutexGuard<'_, PromptDeliveries> {
        self.deliveries
            .lock()
            .unwrap_or_else(|error| error.into_inner())
    }

    /// Whether the run must keep draining after its own prompt is answered:
    /// Harn still owes an answer to a delivery, or runs a turn it opened.
    pub(super) fn holds_run_open(&self) -> bool {
        self.harn_turn.is_some() || !self.ledger().is_empty()
    }

    /// Record Harn's answer to a delivery prompt. Returns whether it also
    /// ended the turn Harn opened for it: that turn's message never got in, so
    /// the answer carries the turn's result and no idle update follows.
    fn settle(
        &mut self,
        (pending, outcome): (PendingDelivery, DeliveryOutcome),
        stop: &mut StopWatch<'_>,
    ) -> bool {
        if !stop.settle_remote_steer(&pending, &outcome) {
            self.plan.record_delivery(&pending, &outcome);
        }
        let ends_turn = match &outcome {
            DeliveryOutcome::NotInserted => self.harn_turn.is_some(),
            DeliveryOutcome::Refused { .. } => self.harn_turn == Some(Some(pending.request_id)),
            _ => false,
        };
        if ends_turn {
            self.harn_turn = None;
        }
        ends_turn
    }

    /// `None` when `id` answers no delivery prompt; otherwise whether the
    /// answer ended the turn Harn opened for it.
    pub(super) fn settle_response(
        &mut self,
        id: &serde_json::Value,
        result: &serde_json::Value,
        stop: &mut StopWatch<'_>,
    ) -> Option<bool> {
        let settled = self.ledger().settle_response(id, result)?;
        Some(self.settle(settled, stop))
    }

    pub(super) fn settle_error(
        &mut self,
        id: &serde_json::Value,
        code: i64,
        message: &str,
        data: Option<&serde_json::Value>,
        stop: &mut StopWatch<'_>,
    ) -> Option<bool> {
        let settled = self.ledger().settle_error(id, code, message, data)?;
        Some(self.settle(settled, stop))
    }

    /// Harn opened a turn for a pending delivery. Returns `false` when one is
    /// already running.
    pub(super) fn harn_turn_started(&mut self) -> bool {
        if self.harn_turn.is_some() {
            return false;
        }
        let opener = self
            .ledger()
            .next_turn_opener()
            .map(|opener| (opener.request_id, opener.text.clone()));
        let (request_id, task) = opener.unzip();
        if let (Some(controls), Some(task)) = (self.turn_task.as_ref(), task) {
            controls.set_turn_task(task);
        }
        self.harn_turn = Some(request_id);
        true
    }

    pub(super) fn harn_turn_running(&self) -> bool {
        self.harn_turn.is_some()
    }

    /// The turn Harn opened ended. `false` when none was running.
    pub(super) fn harn_turn_ended(&mut self) -> bool {
        self.harn_turn.take().is_some()
    }

    /// Declared events still waiting for their threshold. Published as run
    /// status so a controller can see a declared control is still armed rather
    /// than inferring it from silence.
    pub(crate) fn pending_count(&self) -> u64 {
        self.plan.pending_count()
    }

    pub(super) fn stop_was_sent(&self) -> bool {
        self.plan.stop_was_sent()
    }

    /// Fire every event whose threshold `settled` has now reached.
    ///
    /// A send failure aborts the turn. A control that could not be delivered
    /// must not leave the run looking like a clean pass: the whole point of the
    /// instrument is that a dropped stop is visible.
    pub(super) fn poll(&mut self, settled: u64) -> Result<()> {
        if !self.plan.has_pending() {
            return Ok(());
        }
        for event in self.plan.take_due(settled) {
            let message_id = (self.send)(&event)
                .with_context(|| format!("send {} control event", event.kind.method()))?;
            self.plan
                .record_fired(&event, settled, message_id.as_deref());
        }
        Ok(())
    }
}

/// Bind this run's control socket, if one was requested.
///
/// Bound on `runtime` because the accept loop is spawned onto it, and before
/// the prompt so a controller that connects during bring-up reads
/// `state: "starting"` rather than a connection refusal it cannot tell from a
/// finished run.
pub(super) fn bind_control_endpoint(
    runtime: &tokio::runtime::Runtime,
    socket: Option<&super::ControlSocketSpec>,
) -> Result<Option<ControlHandle>> {
    let Some(spec) = socket else {
        return Ok(None);
    };
    let _guard = runtime.enter();
    Ok(Some(crate::control_socket::bind_with_asks(
        &spec.path,
        Some(spec.asks.clone()),
    )?))
}

/// Race the control socket's inbox alongside the operator signal.
///
/// A remote control joins the existing frame-receive race rather than opening a
/// second cancellation path; only who asked differs. Returns `stop` unchanged
/// for a run with no socket, or one whose inbox another drain already took.
/// `before_steer` runs ahead of each steer's request, which blocks until Harn
/// delivers it; the coordinator uses it to wake an idle daemon.
pub(super) fn attach_remote_controls<'a, T>(
    stop: StopWatch<'a>,
    endpoint: Option<&ControlHandle>,
    transport: &'a T,
    deliveries: &'a SharedDeliveries,
    session_id: String,
    before_steer: impl Fn() + Send + 'a,
) -> StopWatch<'a>
where
    // `Sync` because the steer callback crosses into the drain, which the
    // driver tests spawn onto the runtime. The transport is shared, never
    // mutated, so this is a bound on the concrete type rather than a change to
    // how it is used.
    T: AcpClientTransport + Sync + ?Sized,
{
    let Some(endpoint) = endpoint else {
        return stop;
    };
    let Some(inbox) = endpoint.take_inbox() else {
        return stop;
    };
    let budget_session = session_id.clone();
    stop.with_remote(
        endpoint.clone(),
        inbox,
        move |text, message_id, objective| {
            before_steer();
            send_delivery(
                deliveries,
                transport,
                &session_id,
                PromptDelivery::Steer,
                vec![serde_json::json!({ "type": "text", "text": text })],
                message_id,
                objective,
            )
        },
        // The worker pool's re-divide of its shared ceiling: the same re-arm
        // the coordinator's own ceiling takes, sent to this run's session.
        move |usd| {
            transport
                .notify(
                    burin_tui_protocol::method::SESSION_SET_BUDGET,
                    serde_json::json!({"sessionId": budget_session, "llm_cost_usd": usd}),
                )
                .context("re-arm this run's spend ceiling")
        },
    )
}

/// Keeps the coordinator's live Harn spend ceiling at the run's ceiling less
/// what its workers hold, so a run and the workers it starts share one limit.
///
/// The worker pool owns the arithmetic; this only sends the re-arm. It goes
/// out ahead of the answer to the host call that moved the ceiling, on the
/// same serial transport, so Harn lowers the coordinator's ceiling before the
/// pipeline continues past the call that reserved a worker. A reservation a
/// finished worker returns is re-armed at the next host call; until then the
/// coordinator's ceiling is lower than it needs to be, never higher.
pub(crate) struct CoordinatorCeiling {
    session_id: String,
    armed_usd: Mutex<Option<f64>>,
}

impl CoordinatorCeiling {
    /// `run_ceiling_usd` is the ceiling the session was created with.
    pub(crate) fn new(session_id: String, run_ceiling_usd: Option<f64>) -> Self {
        Self {
            session_id,
            armed_usd: Mutex::new(run_ceiling_usd),
        }
    }

    pub(crate) fn armed_spend_ceiling_usd(&self) -> Option<f64> {
        *self
            .armed_usd
            .lock()
            .unwrap_or_else(|error| error.into_inner())
    }

    /// Answer one host request, re-arming first if the answer moved the
    /// coordinator's ceiling.
    pub(crate) fn pump<T>(
        &self,
        transport: &T,
        responder: &burin_tui_host::BurinHostResponder,
        id: serde_json::Value,
        method: &str,
        params: &serde_json::Value,
    ) -> Result<()>
    where
        T: AcpClientTransport + ?Sized,
    {
        let response = burin_tui_protocol::HostResponder::respond(responder, method, params);
        self.sync(transport, responder.coordinator_spend_ceiling_usd())?;
        transport.respond_to_host(id, response)
    }

    fn sync<T>(&self, transport: &T, wanted_usd: Option<f64>) -> Result<()>
    where
        T: AcpClientTransport + ?Sized,
    {
        let Some(wanted_usd) = wanted_usd else {
            return Ok(());
        };
        let mut armed = self
            .armed_usd
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if armed.is_some_and(|armed| (armed - wanted_usd).abs() < 1e-9) {
            return Ok(());
        }
        transport
            .notify(
                burin_tui_protocol::method::SESSION_SET_BUDGET,
                serde_json::json!({"sessionId": self.session_id, "llm_cost_usd": wanted_usd}),
            )
            .context("re-arm the coordinator's spend ceiling")?;
        *armed = Some(wanted_usd);
        Ok(())
    }
}

#[cfg(test)]
#[path = "coordinator_ceiling_tests.rs"]
mod coordinator_ceiling_tests;
