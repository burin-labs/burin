//! Approval asks a headless run forwards to the controller on its control socket.
//!
//! # The gap this closes
//!
//! A headless run has no person to ask. When the user's rules say `ask`, the
//! only honest answer used to be [`burin_tui_host::PermissionPolicy::DenyAll`]
//! (`approval_unavailable`). A run started with `--control-socket` does have
//! someone who can answer: the process that launched it and is already
//! steering and stopping it. This module parks the ask, lists it in the
//! socket's `session/list` status, and waits for that controller's answer.
//!
//! # Fail closed
//!
//! Only an explicit allow from the controller grants, and it grants exactly the
//! one call it names (allow once, never a standing rule). Everything else
//! refuses:
//!
//! - no answer within the ask timeout (`--ask-timeout`);
//! - a stop, from the socket or from an operator signal;
//! - an error frame, or a result whose outcome is not exactly `allow`.
//!
//! Controllers connect per call (see `session_control::socket_call`), so a
//! closed connection is not a refusal: it is how every status poll ends.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{sync_channel, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use burin_tui_host::{AskForwarder, ForwardedAsk, ForwardedDecision};
use serde::Serialize;
use serde_json::Value;

/// How long a forwarded ask waits for the controller when `--ask-timeout` is
/// not given. Long enough for a coordinator to re-ask a person.
pub const DEFAULT_ASK_TIMEOUT: Duration = Duration::from_secs(300);

/// How often a parked ask checks for an operator stop while it waits.
const STOP_POLL: Duration = Duration::from_millis(100);

/// One ask waiting for the controller, as `session/list` reports it.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PendingAsk {
    /// The id the controller answers with, as the `id` of a JSON-RPC response.
    pub request_id: String,
    /// `tool` for a call the user's rules sent to `ask`, `command` for a
    /// command-policy consent request.
    pub kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input: Option<Value>,
    /// Set when only a person may answer, with the rule's sentence. A
    /// controller that answers by itself has to refuse or pass it on.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub person_only: Option<String>,
    pub age_ms: u64,
    /// Time left before the ask is refused unanswered.
    pub expires_in_ms: u64,
}

struct Parked {
    id: String,
    ask: ForwardedAsk,
    raised: Instant,
    answer: SyncSender<ForwardedDecision>,
}

/// Parks forwarded asks until the controller answers, a stop arrives, or the
/// timeout refuses them. Shared by the permission policy (which waits) and the
/// control socket (which lists and answers).
pub struct AskBroker {
    timeout: Duration,
    next_id: AtomicU64,
    pending: Mutex<Vec<Parked>>,
    /// Set by an operator signal. Checked while an ask waits, because the
    /// drain that would otherwise react to the signal is the thread waiting.
    operator_stop: Mutex<Option<Arc<AtomicBool>>>,
    pending_observer: Mutex<Option<PendingAskObserver>>,
}

/// Presents an approval after it is parked, without answering it.
pub type PendingAskObserver = Arc<dyn Fn(&str) + Send + Sync>;

impl std::fmt::Debug for AskBroker {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AskBroker")
            .field("timeout", &self.timeout)
            .finish_non_exhaustive()
    }
}

impl AskBroker {
    pub fn new(timeout: Duration) -> Arc<Self> {
        Arc::new(Self {
            timeout,
            next_id: AtomicU64::new(1),
            pending: Mutex::new(Vec::new()),
            operator_stop: Mutex::new(None),
            pending_observer: Mutex::new(None),
        })
    }

    /// Refuse any parked or future wait once this flag is set.
    pub fn observe_operator_stop(&self, flag: Arc<AtomicBool>) {
        *self.operator_stop.lock().expect("ask stop lock") = Some(flag);
    }

    pub fn set_pending_observer(&self, observer: Option<PendingAskObserver>) {
        *self.pending_observer.lock().expect("pending observer lock") = observer;
    }

    /// The asks waiting right now, oldest first.
    pub fn pending(&self) -> Vec<PendingAsk> {
        let now = Instant::now();
        self.pending
            .lock()
            .expect("pending asks lock")
            .iter()
            .map(|parked| {
                let age = now.saturating_duration_since(parked.raised);
                PendingAsk {
                    request_id: parked.id.clone(),
                    kind: parked.ask.kind,
                    tool: parked.ask.tool.clone(),
                    tool_call_id: parked.ask.tool_call_id.clone(),
                    input: parked.ask.raw_input.clone(),
                    person_only: parked.ask.person_only.clone(),
                    age_ms: age.as_millis() as u64,
                    expires_in_ms: self.timeout.saturating_sub(age).as_millis() as u64,
                }
            })
            .collect()
    }

    /// Settle one ask by id. `Err` when no ask with that id is waiting: it was
    /// already answered, timed out, or never existed.
    pub fn answer(&self, request_id: &str, decision: ForwardedDecision) -> Result<(), String> {
        let parked = {
            let mut pending = self.pending.lock().expect("pending asks lock");
            let index = pending
                .iter()
                .position(|parked| parked.id == request_id)
                .ok_or_else(|| {
                    format!(
                        "no ask {request_id:?} is waiting; it was already answered, \
                         refused at its timeout, or never raised"
                    )
                })?;
            pending.remove(index)
        };
        // The waiter holds the receiver until it returns, and it only returns
        // after removing its own entry, so a send here always lands.
        let _ = parked.answer.send(decision);
        Ok(())
    }

    /// Refuse every waiting ask with `reason`. Used when the run is stopped.
    pub fn deny_all(&self, reason: &str) {
        let drained: Vec<Parked> =
            std::mem::take(&mut *self.pending.lock().expect("pending asks lock"));
        for parked in drained {
            let _ = parked
                .answer
                .send(ForwardedDecision::Deny(reason.to_string()));
        }
    }

    fn operator_stopped(&self) -> bool {
        self.operator_stop
            .lock()
            .expect("ask stop lock")
            .as_ref()
            .is_some_and(|flag| flag.load(Ordering::Acquire))
    }

    /// Remove `id` if it is still parked. `false` means an answerer already
    /// took it, and its decision is on the channel.
    fn withdraw(&self, id: &str) -> bool {
        let mut pending = self.pending.lock().expect("pending asks lock");
        match pending.iter().position(|parked| parked.id == id) {
            Some(index) => {
                pending.remove(index);
                true
            }
            None => false,
        }
    }
}

impl AskForwarder for AskBroker {
    fn forward(&self, ask: ForwardedAsk) -> ForwardedDecision {
        if self.operator_stopped() {
            return ForwardedDecision::Deny(STOPPED.to_string());
        }
        let id = format!("ask-{}", self.next_id.fetch_add(1, Ordering::Relaxed));
        let (sender, receiver) = sync_channel(1);
        let label = ask.tool.clone().unwrap_or_else(|| ask.kind.to_string());
        let raised = Instant::now();
        let deadline = raised + self.timeout;
        self.pending
            .lock()
            .expect("pending asks lock")
            .push(Parked {
                id: id.clone(),
                ask,
                raised,
                answer: sender,
            });
        eprintln!(
            "burin: approval {id} for {label} is waiting for the controller on the control socket \
             (refused after {}s without an answer)",
            self.timeout.as_secs()
        );
        let observer = self
            .pending_observer
            .lock()
            .expect("pending observer lock")
            .clone();
        if let Some(observer) = observer {
            observer(&label);
        }
        let decision = loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            match receiver.recv_timeout(remaining.min(STOP_POLL)) {
                Ok(decision) => break decision,
                Err(RecvTimeoutError::Disconnected) => {
                    break ForwardedDecision::Deny(STOPPED.to_string())
                }
                Err(RecvTimeoutError::Timeout) => {
                    let refusal = if self.operator_stopped() {
                        STOPPED.to_string()
                    } else if Instant::now() >= deadline {
                        format!(
                            "approval_unavailable: the run's controller did not answer {id} \
                             within {}s",
                            self.timeout.as_secs()
                        )
                    } else {
                        continue;
                    };
                    if self.withdraw(&id) {
                        break ForwardedDecision::Deny(refusal);
                    }
                    // An answer won the race to the entry; it is already sent.
                    break receiver
                        .recv()
                        .unwrap_or(ForwardedDecision::Deny(STOPPED.to_string()));
                }
            }
        };
        match &decision {
            ForwardedDecision::AllowOnce => {
                eprintln!("burin: approval {id} allowed once by the controller")
            }
            ForwardedDecision::Deny(reason) => eprintln!("burin: approval {id} refused: {reason}"),
        }
        decision
    }
}

/// The refusal for an ask the run's stop overtook.
pub const STOPPED: &str = "approval_unavailable: the run was stopped while this approval waited";

/// Read a controller's JSON-RPC response into a decision. Only a result whose
/// `outcome` is exactly `"allow"` grants; anything else refuses, so a
/// malformed answer can never read as a yes.
pub fn decision_from_response(frame: &Value) -> ForwardedDecision {
    if let Some(error) = frame.get("error") {
        let message = error
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("the controller answered with an error");
        return ForwardedDecision::Deny(format!("denied by the run's controller: {message}"));
    }
    let result = frame.get("result").unwrap_or(&Value::Null);
    let reason = result.get("reason").and_then(Value::as_str);
    match result.get("outcome").and_then(Value::as_str) {
        Some("allow") => ForwardedDecision::AllowOnce,
        Some("deny") => ForwardedDecision::Deny(format!(
            "denied by the run's controller{}",
            reason.map(|text| format!(": {text}")).unwrap_or_default()
        )),
        other => ForwardedDecision::Deny(format!(
            "denied: the controller's answer had outcome {other:?}; only \"allow\" grants"
        )),
    }
}

#[cfg(test)]
#[path = "control_asks_tests.rs"]
mod tests;
