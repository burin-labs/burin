//! Waking the assistant coordinator, and stopping its workers with it.
//!
//! The coordinator's agent loop runs as a Harn daemon: a turn that calls no
//! tool idles in Harn's daemon wait instead of ending the run. That wait wakes
//! on a `session/remind`. This module sends one for each piece of news a
//! coordinator idles waiting on: a worker finished, a worker is waiting for an
//! answer, or the person sent a steer, which Harn queues for the end of a step
//! that an idle daemon is not running. Harn stays the owner of what idling and
//! waking mean; the host only says that something happened.
//!
//! A run's stop is also its workers' stop: the same accepted cancel that ends
//! the coordinator's turn stops every worker it started, before the run's own
//! paperwork rather than when the process finally exits.

use std::sync::Arc;

use anyhow::Result;
use burin_tui_engine::{AcpClientTransport, ChannelTransport, EngineNotifier};
use burin_tui_host::{BurinHostResponder, WorkerEvent, WorkerEventHook};
use burin_tui_protocol::method;
use serde_json::json;

use super::mid_run_controls::{withdraw_then_cancel, SharedDeliveries};

/// Queue `fact` for the coordinator. Harn's daemon wait takes only
/// `interrupt_immediate` injections, so that is the mode that wakes an idle
/// coordinator; a busy one reads it at its next checkpoint.
fn wake(notifier: &EngineNotifier, session_id: &str, fact: &str) {
    notifier.notify(
        method::SESSION_REMIND,
        json!({
            "sessionId": session_id,
            "body": fact,
            "mode": "interrupt_immediate",
            "tags": ["coordinator_wake"],
        }),
    );
}

/// Route the worker pool's events to the session's coordinator, and say
/// whether this run coordinates: an assistant run with project tools whose
/// host can start workers. Only such a run idles between requests, so only its
/// drain treats a quiet stretch as normal.
pub(super) fn install(
    responder: &BurinHostResponder,
    transport: &ChannelTransport,
    session_id: &str,
    coordinating: bool,
) -> bool {
    if !(coordinating && responder.runs_workers()) {
        return false;
    }
    if let Some(notifier) = transport.notifier() {
        let session_id = session_id.to_string();
        responder.set_worker_event_hook(Some(WorkerEventHook(Arc::new(
            move |event: WorkerEvent| wake(&notifier, &session_id, &event.fact()),
        ))));
    }
    true
}

/// Wake an idle coordinator for a message the person is about to send. Harn
/// queues a steer for the end of the current step and answers it only once it
/// is delivered, and an idle daemon has no step running, so the steer alone
/// would wait for the next worker event. The reminder goes first: it wakes the
/// daemon, and the step it starts takes the steer.
pub(super) fn on_message(continuous: bool, transport: &ChannelTransport, session_id: &str) {
    if let (true, Some(notifier)) = (continuous, transport.notifier()) {
        wake(&notifier, session_id, PERSON_WROTE);
    }
}

/// The reminder that wakes the coordinator for the person's own message.
const PERSON_WROTE: &str = "The person sent you a message. Read it and act on it.";

/// Cancel the running turn, then stop every worker it started.
pub(super) fn stop_run<T>(
    deliveries: &SharedDeliveries,
    transport: &T,
    session_id: &str,
    responder: &BurinHostResponder,
) -> Result<()>
where
    T: AcpClientTransport + ?Sized,
{
    let cancelled = withdraw_then_cancel(deliveries, transport, session_id);
    responder.stop_workers();
    cancelled
}
