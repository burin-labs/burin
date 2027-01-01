//! Operator interrupts for a headless turn (bc#7455).
//!
//! A headless run is a control surface too. SIGINT is the operator saying stop
//! now; SIGTERM is a supervisor asking the run to wind down. Both are answered
//! the same way the TUI answers Esc — one ACP `session/cancel` on the running
//! session — because that is the path Harn already terminates cleanly on.
//!
//! The race sits at the frame-receive point rather than around the whole drain,
//! so cancelling does not discard the frames the turn already accumulated: the
//! partial turn stays intact and still reports what it observed.
//!
//! The same await point also serves the third stop source: a control that
//! another process sent over the run's control socket
//! ([`crate::control_socket`]). A remote stop IS an operator stop arriving by a
//! different trigger, so it is answered here rather than by a second
//! cancellation path — Harn stays the one owner of what a stop means, and this
//! module stays the one place a headless run interprets one.
//!
//! This is deliberately separate from the scripted `--control-events` plan in
//! [`crate::control_events`]. That plan fires stops and steers at declared tool
//! thresholds for tests; this one answers a real signal from a real operator.
//! They compose at the same await point and neither knows about the other.
//!
//! The same signals mean the same thing to `serve`, whose work is a child
//! process rather than a turn. [`ChildSupervisor`] answers them there by
//! forwarding the stop to the child and reaping it (bc#6480), so this module
//! stays the one place a headless operator signal is interpreted.

use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::Duration;

use anyhow::{Context, Result};
use burin_tui_engine::{AgentTerminalKind, AgentTerminalOutcome};
use serde_json::{json, Value};
use tokio::time::{timeout, Instant};

use burin_tui_session_core::{DeliveryOutcome, PendingDelivery};
use burin_tui_util::started_programs;
use burin_tui_util::workspace_trust::{trust_taken_away_notice, TrustWatch, TRUST_POLL};

use crate::control_events::{stamp_delivery, SOURCE_REMOTE};
use crate::control_socket::{ControlHandle, RemoteControl, RemoteControlKind};

/// How long a run keeps draining after an interrupt before it stops waiting for
/// Harn's terminal frame.
///
/// An accepted cancel unwinds the agent loop and answers the prompt well inside
/// this, so the normal path still writes a result carrying a terminal. The bound
/// exists only so a wedged engine cannot hold the process open after the
/// operator already said stop. A second signal skips the wait entirely.
const POST_CANCEL_DRAIN_GRACE: Duration = Duration::from_secs(10);

/// What a frame-receive produced once operator signals are in the race.
pub(crate) enum StopRecv {
    /// A frame arrived.
    Frame(String),
    /// The engine's frame stream closed.
    Closed,
    /// Nothing arrived inside the window; carries the reason to record.
    TimedOut(&'static str),
    /// A second signal arrived. The operator asked twice; stop waiting.
    Forced,
}

/// Signal sources, installed once per turn.
struct SignalSources {
    #[cfg(windows)]
    ctrl_c: tokio::signal::windows::CtrlC,
    #[cfg(unix)]
    sigint: tokio::signal::unix::Signal,
    #[cfg(unix)]
    sigterm: tokio::signal::unix::Signal,
    /// Only a long-lived child supervisor listens for hangup: a turn that
    /// loses its terminal dies with it, but a server whose launching shell
    /// exits must still take its child and its discovery handle down.
    #[cfg(unix)]
    sighup: Option<tokio::signal::unix::Signal>,
}

impl SignalSources {
    fn install() -> Result<Self> {
        Self::install_with_hangup(false)
    }

    fn install_with_hangup(hangup: bool) -> Result<Self> {
        #[cfg(unix)]
        {
            use tokio::signal::unix::{signal, SignalKind};
            Ok(Self {
                sigint: signal(SignalKind::interrupt())
                    .context("install SIGINT handler for the headless turn")?,
                sigterm: signal(SignalKind::terminate())
                    .context("install SIGTERM handler for the headless turn")?,
                sighup: hangup
                    .then(|| signal(SignalKind::hangup()).context("install SIGHUP handler"))
                    .transpose()?,
            })
        }
        #[cfg(windows)]
        {
            let _ = hangup;
            Ok(Self {
                ctrl_c: tokio::signal::windows::ctrl_c()
                    .context("install Ctrl-C handler for the headless turn")?,
            })
        }
        #[cfg(not(any(unix, windows)))]
        {
            let _ = hangup;
            Ok(Self {})
        }
    }

    /// Resolve when the next operator signal arrives, naming it.
    async fn next(&mut self) -> &'static str {
        #[cfg(unix)]
        {
            let Self {
                sigint,
                sigterm,
                sighup,
            } = self;
            let hangup = async {
                match sighup.as_mut() {
                    Some(sighup) => {
                        sighup.recv().await;
                    }
                    None => std::future::pending::<()>().await,
                }
            };
            tokio::select! {
                _ = sigint.recv() => "SIGINT",
                _ = sigterm.recv() => "SIGTERM",
                _ = hangup => "SIGHUP",
            }
        }
        #[cfg(windows)]
        {
            self.ctrl_c.recv().await;
            "SIGINT"
        }
        #[cfg(not(any(unix, windows)))]
        {
            let _ = tokio::signal::ctrl_c().await;
            "SIGINT"
        }
    }
}

/// One signal subscription from preparation through the prompt. The driver
/// runtime keeps polling it while synchronous preparation owns probe children.
pub(crate) struct OperatorSignals {
    inbox: tokio::sync::mpsc::UnboundedReceiver<&'static str>,
    cancelled: Arc<AtomicBool>,
    watcher: tokio::task::JoinHandle<()>,
    trust_watcher: Option<tokio::task::JoinHandle<()>>,
}

impl OperatorSignals {
    /// `controller_lifeline`: the process that launched this run holds its
    /// standard input open for as long as it lives, so standard input closing
    /// means the launcher is gone (it exited, or was killed and the kernel
    /// closed its end). That is answered as a stop from the controller, the
    /// same stop its socket would have sent: a worker never outlives the
    /// coordinator that could answer it.
    ///
    /// `trust`: the folder whose trust this run depends on. Losing it stops the
    /// run like a signal would.
    pub(crate) fn install(
        runtime: &tokio::runtime::Runtime,
        controller_lifeline: bool,
        trust: Option<TrustWatch>,
    ) -> Result<Self> {
        let mut sources = {
            let _entered = runtime.enter();
            SignalSources::install()?
        };
        let (sender, inbox) = tokio::sync::mpsc::unbounded_channel();
        let cancelled = Arc::new(AtomicBool::new(false));
        if controller_lifeline {
            let lifeline = sender.clone();
            let token = cancelled.clone();
            // A detached OS thread, not tokio's stdin: tokio reads stdin on its
            // blocking pool, and dropping the runtime waits for that read, so a
            // finished run would never exit while its launcher lives.
            std::thread::Builder::new()
                .name("burin-controller-lifeline".into())
                .spawn(move || {
                    use std::io::Read;
                    let mut stdin = std::io::stdin().lock();
                    let mut buf = [0u8; 256];
                    // Anything the launcher writes is ignored; only the close counts.
                    loop {
                        match stdin.read(&mut buf) {
                            Ok(n) if n > 0 => {}
                            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                            _ => break,
                        }
                    }
                    token.store(true, Ordering::Release);
                    let _ = lifeline.send(CONTROLLER_EXIT);
                })?;
        }
        let trust_watcher = trust.map(|mut trust| {
            started_programs::follow();
            let (sender, token) = (sender.clone(), cancelled.clone());
            runtime.spawn(async move {
                let mut tick = tokio::time::interval(TRUST_POLL);
                loop {
                    tick.tick().await;
                    if !trust.taken_away() {
                        continue;
                    }
                    token.store(true, Ordering::Release);
                    let _ = sender.send(TRUST_TAKEN_AWAY);
                    started_programs::end_all();
                    let notice = trust_taken_away_notice(trust.project_root().as_ref());
                    eprintln!("{notice}");
                    // What was about to start when the stop arrived.
                    loop {
                        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                        started_programs::end_all();
                    }
                }
            })
        });
        let token = cancelled.clone();
        let watcher = runtime.spawn(async move {
            loop {
                let signal = sources.next().await;
                if sender.send(signal).is_err() {
                    return;
                }
                token.store(true, Ordering::Release);
            }
        });
        Ok(Self {
            inbox,
            cancelled,
            watcher,
            trust_watcher,
        })
    }

    pub(crate) fn cancellation(&self) -> Arc<AtomicBool> {
        self.cancelled.clone()
    }

    #[cfg(test)]
    pub(crate) fn inbox_for_test(
        runtime: &tokio::runtime::Runtime,
    ) -> (Self, tokio::sync::mpsc::UnboundedSender<&'static str>) {
        let (sender, inbox) = tokio::sync::mpsc::unbounded_channel();
        (
            Self {
                inbox,
                cancelled: Arc::new(AtomicBool::new(false)),
                watcher: runtime.spawn(std::future::pending()),
                trust_watcher: None,
            },
            sender,
        )
    }

    pub(crate) fn preparation_stop(&mut self) -> Option<AgentTerminalOutcome> {
        if !self.cancelled.load(Ordering::Acquire) {
            return None;
        }
        self.inbox.try_recv().ok().map(|signal| {
            AgentTerminalOutcome::new(
                AgentTerminalKind::UserCancelled,
                operator_stop_reason(signal),
            )
        })
    }

    async fn next(&mut self) -> &'static str {
        match self.inbox.recv().await {
            Some(signal) => signal,
            None => std::future::pending().await,
        }
    }
}

impl Drop for OperatorSignals {
    fn drop(&mut self) {
        self.watcher.abort();
        if let Some(watcher) = &self.trust_watcher {
            watcher.abort();
        }
    }
}

/// Watches one turn for an operator stop and answers the first one by cancelling.
///
/// Construct with [`StopWatch::from_signals`] for a real run, or
/// [`StopWatch::disabled`] where no signal handling is wanted (the in-process
/// helper paths, and anywhere a second handler would fight the first).
pub(crate) struct StopWatch<'a> {
    sources: Option<OperatorSignals>,
    /// Sends the ACP `session/cancel`. Kept as a callback so this module never
    /// needs to know about transports or session ids. `Send` because the drain
    /// this sits inside is spawned onto the runtime by the driver tests.
    cancel: Box<dyn FnMut() -> Result<()> + Send + 'a>,
    observed: Option<&'static str>,
    cancel_deadline: Option<Instant>,
    /// Controls arriving from another process, when the run bound a control
    /// socket. `None` for a run that did not.
    remote: Option<RemoteChannel<'a>>,
}

/// Sends a steer as a `session/prompt` delivery under the controller's message
/// id, when it named one. A callback for the same reason [`StopWatch::cancel`]
/// is one: this module never learns about transports or session ids.
type SteerSender<'a> =
    Box<dyn FnMut(&str, Option<String>, Option<&str>) -> Result<PendingDelivery> + Send + 'a>;

/// The remote half of the race: the inbox, the steer sender, and the receipts
/// for whatever arrived.
struct RemoteChannel<'a> {
    inbox: tokio::sync::mpsc::UnboundedReceiver<RemoteControl>,
    handle: ControlHandle,
    steer: SteerSender<'a>,
    set_budget: Box<dyn FnMut(f64) -> Result<()> + Send + 'a>,
    fired: Vec<Value>,
    /// Steers Harn has not answered, by request id. Their controllers wait
    /// for the insertion receipt, which is the only proof a steer landed.
    awaiting: Vec<(u64, RemoteControl, u64)>,
}

impl<'a> StopWatch<'a> {
    pub(crate) fn disabled() -> Self {
        Self {
            sources: None,
            cancel: Box::new(|| Ok(())),
            observed: None,
            cancel_deadline: None,
            remote: None,
        }
    }

    pub(crate) fn from_signals(
        sources: OperatorSignals,
        cancel: impl FnMut() -> Result<()> + Send + 'a,
    ) -> Self {
        Self {
            sources: Some(sources),
            cancel: Box::new(cancel),
            observed: None,
            cancel_deadline: None,
            remote: None,
        }
    }

    /// Race controls from the run's control socket alongside operator signals.
    ///
    /// Called only when `--control-socket` bound one. A run without a socket
    /// keeps exactly the select it had before this existed.
    pub(crate) fn with_remote(
        mut self,
        handle: ControlHandle,
        inbox: tokio::sync::mpsc::UnboundedReceiver<RemoteControl>,
        steer: impl FnMut(&str, Option<String>, Option<&str>) -> Result<PendingDelivery> + Send + 'a,
        set_budget: impl FnMut(f64) -> Result<()> + Send + 'a,
    ) -> Self {
        self.remote = Some(RemoteChannel {
            inbox,
            handle,
            steer: Box::new(steer),
            set_budget: Box::new(set_budget),
            fired: Vec::new(),
            awaiting: Vec::new(),
        });
        self
    }

    /// Harn answered a delivery prompt. Answers its controller when it was a
    /// remote steer; `false` when it was not one.
    pub(crate) fn settle_remote_steer(
        &mut self,
        pending: &PendingDelivery,
        outcome: &DeliveryOutcome,
    ) -> bool {
        let Some(remote) = self.remote.as_mut() else {
            return false;
        };
        let Some(index) = remote
            .awaiting
            .iter()
            .position(|(request_id, ..)| *request_id == pending.request_id)
        else {
            return false;
        };
        let (_, mut control, settled_tool_calls) = remote.awaiting.remove(index);
        stamp_delivery(&mut remote.fired, &pending.message_id, outcome);
        control.ack(match outcome {
            DeliveryOutcome::Inserted => Ok(json!({
                "delivery": "inserted",
                "method": RemoteControlKind::Steer.method(),
                "messageId": pending.message_id,
                "firedAtToolCalls": settled_tool_calls,
            })),
            DeliveryOutcome::NotInserted => {
                Err("the turn ended before Harn inserted the steer".to_string())
            }
            DeliveryOutcome::Withdrawn { reason } => Err(format!(
                "the steer was withdrawn before Harn inserted it ({})",
                reason.as_deref().unwrap_or("request_cancelled")
            )),
            DeliveryOutcome::Refused { message } => {
                Err(format!("Harn refused the steer: {message}"))
            }
        });
        true
    }

    /// Receipts for the remote controls this turn accepted, in arrival order.
    ///
    /// Folded into the run's `control_events` receipt by the driver, so a
    /// remotely triggered stop is reported the same way a declared one is. A
    /// steer Harn never answered fails its controller here: the run is over,
    /// and silence would read as delivery.
    pub(crate) fn take_remote_receipts(&mut self) -> Vec<Value> {
        let Some(remote) = self.remote.as_mut() else {
            return Vec::new();
        };
        for (_, mut control, _) in remote.awaiting.drain(..) {
            control.ack(Err(
                "the run ended before Harn inserted the steer; it was not delivered".to_string(),
            ));
        }
        std::mem::take(&mut remote.fired)
    }

    /// The `incomplete_reason` for a run an operator stopped.
    pub(crate) fn incomplete_reason(&self) -> Option<String> {
        self.observed
            .map(|signal| operator_stop_reason(signal).to_string())
    }

    /// Receive the next frame, racing operator signals and remote controls
    /// against it.
    ///
    /// The first stop sends `session/cancel` and shortens the remaining window
    /// so Harn's cancelled terminal can still land; a second abandons the wait.
    /// `progress` is what the drain knows right now. It is both published to
    /// any connected controller as this run's status and stamped onto a remote
    /// receipt, so a remote control is placed in the run the same way a
    /// declared one is.
    pub(crate) async fn recv(
        &mut self,
        frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
        recv_timeout: Duration,
        timeout_reason: &'static str,
        progress: DrainProgress,
    ) -> StopRecv {
        let settled_tool_calls = progress.settled_tool_calls;
        if let Some(remote) = self.remote.as_ref() {
            remote.handle.publish_settled_tool_calls(settled_tool_calls);
            remote
                .handle
                .publish_declared_pending(progress.declared_controls_pending);
            if let Some(spend) = progress.spend {
                remote.handle.publish_spend(spend);
            }
        }
        if self.sources.is_none() && self.remote.is_none() {
            return match timeout(recv_timeout, frames.recv()).await {
                Ok(Some(raw)) => StopRecv::Frame(raw),
                Ok(None) => StopRecv::Closed,
                Err(_) => StopRecv::TimedOut(timeout_reason),
            };
        }

        // After a cancel the operator is waiting on us, so the shorter of the
        // two windows wins and its expiry is reported as the interrupt, not as
        // an inactivity stall the run never actually had.
        let (recv_timeout, timeout_reason) = match self.cancel_deadline {
            Some(deadline) => {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining <= recv_timeout {
                    (remaining, "interrupted_no_terminal")
                } else {
                    (recv_timeout, timeout_reason)
                }
            }
            None => (recv_timeout, timeout_reason),
        };

        let Self {
            sources,
            cancel,
            observed,
            cancel_deadline,
            remote,
        } = self;
        // A run that installed neither source still needs a future to select
        // on; `pending` never resolves, so the frame arm decides alone.
        let signal = async {
            match sources.as_mut() {
                Some(sources) => sources.next().await,
                None => std::future::pending::<&'static str>().await,
            }
        };
        let remote_control = async {
            match remote.as_mut() {
                Some(remote) => remote.inbox.recv().await,
                None => std::future::pending::<Option<RemoteControl>>().await,
            }
        };

        // `biased` so a stop that arrives in the same poll as a frame is
        // answered first: the operator asked to stop, and one more frame of
        // progress is not what they asked for.
        //
        // The select only *names* which source woke us. Acting on it happens
        // below, after the branch futures are dropped, because the signal and
        // remote futures each hold a mutable borrow the handlers also need.
        let woke = tokio::select! {
            biased;
            signal = signal => Woke::Signal(signal),
            control = remote_control => Woke::Remote(control),
            received = timeout(recv_timeout, frames.recv()) => Woke::Frame(received),
        };

        match woke {
            Woke::Frame(Ok(Some(raw))) => StopRecv::Frame(raw),
            Woke::Frame(Ok(None)) => StopRecv::Closed,
            Woke::Frame(Err(_)) => StopRecv::TimedOut(timeout_reason),
            Woke::Signal(signal) => {
                if cancel_deadline.is_some() {
                    return StopRecv::Forced;
                }
                *observed = Some(signal);
                // Best-effort: a transport that has already gone away still
                // leaves the bounded drain rather than a hang.
                let _ = cancel();
                *cancel_deadline = Some(Instant::now() + POST_CANCEL_DRAIN_GRACE);
                if let Some(remote) = remote.as_ref() {
                    remote.handle.publish_stopping();
                }
                // The caller re-enters with a freshly computed window, so the
                // shortened deadline takes effect on the next wait rather than
                // one frame later.
                StopRecv::TimedOut(REARM_AFTER_CONTROL)
            }
            Woke::Remote(None) => {
                // The endpoint closed. Nothing further can arrive, but the turn
                // is untouched: keep draining frames.
                remote.take();
                StopRecv::TimedOut(REARM_AFTER_CONTROL)
            }
            Woke::Remote(Some(mut control)) => {
                let remote = remote
                    .as_mut()
                    .expect("a control arrived on an installed inbox");
                remote.handle.record_accepted();
                match control.kind {
                    RemoteControlKind::Stop if cancel_deadline.is_some() => {
                        control.ack(Err(
                            "this run is already stopping; the first stop was accepted".to_string(),
                        ));
                    }
                    RemoteControlKind::Stop => match cancel() {
                        Ok(()) => {
                            *observed = Some(REMOTE_STOP);
                            *cancel_deadline = Some(Instant::now() + POST_CANCEL_DRAIN_GRACE);
                            remote.handle.publish_stopping();
                            remote
                                .fired
                                .push(remote_receipt(&control, settled_tool_calls));
                            control.ack(Ok(json!({
                                "delivery": "accepted",
                                "method": RemoteControlKind::Stop.method(),
                                "firedAtToolCalls": settled_tool_calls,
                            })));
                        }
                        // Never report a stop the transport refused. A
                        // controller that read "accepted" here would stop
                        // watching a run that is still going.
                        Err(error) => control.ack(Err(format!(
                            "the run could not send session/cancel: {error}"
                        ))),
                    },
                    RemoteControlKind::SetBudget => {
                        let usd = control.budget_usd.unwrap_or_default();
                        match (remote.set_budget)(usd) {
                            Ok(()) => control.ack(Ok(json!({
                                "delivery": "accepted",
                                "method": RemoteControlKind::SetBudget.method(),
                                "llm_cost_usd": usd,
                            }))),
                            Err(error) => control.ack(Err(format!(
                                "the run could not send session/set_budget: {error}"
                            ))),
                        }
                    }
                    RemoteControlKind::Steer => {
                        let text = control.text.clone().unwrap_or_default();
                        match (remote.steer)(
                            &text,
                            control.message_id.clone(),
                            control.goal.as_ref().map(|goal| goal.objective.as_str()),
                        ) {
                            Ok(pending) => {
                                let mut receipt = remote_receipt(&control, settled_tool_calls);
                                receipt["message_id"] = json!(pending.message_id);
                                remote.fired.push(receipt);
                                // Answered when Harn inserts the message (or
                                // says why it never will), not now: "sent" is
                                // not "delivered".
                                remote.awaiting.push((
                                    pending.request_id,
                                    control,
                                    settled_tool_calls,
                                ));
                            }
                            Err(error) => control
                                .ack(Err(format!("the run could not send the steer: {error}"))),
                        }
                    }
                }
                StopRecv::TimedOut(REARM_AFTER_CONTROL)
            }
        }
    }
}

/// Which source woke [`StopWatch::recv`]. Naming it keeps the select branches
/// borrow-free so the handlers can touch the same state the futures borrowed.
enum Woke {
    Signal(&'static str),
    Remote(Option<RemoteControl>),
    Frame(Result<Option<String>, tokio::time::error::Elapsed>),
}

/// What the drain knows about its own progress at a frame-receive point.
///
/// Carried as one value because both fields are read together, and because a
/// controller asking for status while the turn is quiet must get the live
/// numbers rather than the ones from whenever the last frame landed.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct DrainProgress {
    pub settled_tool_calls: u64,
    /// Declared control events that have not reached their threshold yet.
    pub declared_controls_pending: u64,
    /// The run's spend after its latest completed model call; `None` before
    /// the first one reports.
    pub spend: Option<crate::control_socket::SpendStatus>,
}

/// The `observed` marker for a stop that came in over the control socket.
const REMOTE_STOP: &str = "REMOTE_STOP";
/// The signal name for a launcher that closed this run's standard input.
const CONTROLLER_EXIT: &str = "CONTROLLER_EXIT";
/// The signal name for a folder that stopped being trusted during the run.
const TRUST_TAKEN_AWAY: &str = "TRUST_TAKEN_AWAY";

fn operator_stop_reason(signal: &str) -> &'static str {
    match signal {
        "SIGTERM" => "interrupted_sigterm",
        REMOTE_STOP => "interrupted_remote_stop",
        CONTROLLER_EXIT => "interrupted_controller_exit",
        TRUST_TAKEN_AWAY => "interrupted_trust_taken_away",
        _ => "interrupted_sigint",
    }
}

/// One `fired` receipt for a control that arrived from another process. Same
/// keys a declared control writes, plus `source: "remote"`.
fn remote_receipt(control: &RemoteControl, settled_tool_calls: u64) -> Value {
    let mut record = serde_json::Map::new();
    record.insert("kind".to_string(), json!(control.kind.as_str()));
    record.insert("method".to_string(), json!(control.kind.method()));
    record.insert("source".to_string(), json!(SOURCE_REMOTE));
    record.insert("fired_at_tool_calls".to_string(), json!(settled_tool_calls));
    if let Some(text) = control.text.as_ref() {
        record.insert("text".to_string(), json!(text));
    }
    if let Some(goal) = control.goal.as_ref() {
        record.insert("goal".to_string(), json!(goal));
    }
    Value::Object(record)
}

/// Sentinel the drain loop uses to distinguish "re-enter the wait after
/// handling a control" from a real timeout. Never surfaces in a result.
pub(crate) const REARM_AFTER_CONTROL: &str = "__interrupt_rearm";

/// How long a supervised child gets to wind down after the forwarded SIGTERM
/// before it is killed outright. `harn serve api` closes its listener well
/// inside this; the bound exists so a wedged child cannot keep the port past
/// the operator's stop.
const CHILD_TERM_GRACE: Duration = Duration::from_secs(5);

/// The signal an operator sent to a process supervising a child (bc#6480).
///
/// Which signal matters for the wrapper's own exit code: a supervisor that
/// sent SIGTERM and gets 143 back knows the stop was honored, not that the
/// wrapper crashed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OperatorSignal {
    Interrupt,
    Terminate,
    /// The launching terminal or shell went away.
    Hangup,
}

impl OperatorSignal {
    fn from_name(name: &str) -> Self {
        match name {
            "SIGTERM" => Self::Terminate,
            "SIGHUP" => Self::Hangup,
            _ => Self::Interrupt,
        }
    }

    /// Conventional `128 + signo` exit code for a process that stopped because
    /// of this signal.
    pub(crate) fn exit_code(self) -> i32 {
        match self {
            Self::Interrupt => crate::exit::SIGINT,
            Self::Terminate => crate::exit::SIGTERM,
            Self::Hangup => crate::exit::SIGHUP,
        }
    }
}

/// Watches for operator signals on behalf of a child this process spawned.
///
/// The wrapper that spawns `harn serve api` used to rely on sharing a process
/// group with it: true for a terminal's Ctrl-C, false for `kill <wrapper>`,
/// which took the wrapper down and left the child on PPID 1 still holding the
/// port. Installing the handlers here, *before* the spawn, means the wrapper
/// outlives the signal long enough to forward it; the owner of the `Child`
/// then drives the escalation from [`ChildSupervisor::step`] so no other
/// thread ever signals a pid it does not own.
///
/// Signals are observed on a dedicated thread with its own runtime because the
/// serve wrapper is otherwise synchronous, and tokio's signal streams need a
/// reactor to deliver.
pub(crate) struct ChildSupervisor {
    signals: std::sync::mpsc::Receiver<OperatorSignal>,
    observed: Option<OperatorSignal>,
    signal_count: u32,
    term_deadline: Option<Instant>,
}

/// What the owner of the child should do after one supervision step.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum ChildStep {
    /// Nothing new; keep waiting.
    Wait,
    /// Ask the child to wind down (a first signal arrived).
    Terminate,
    /// The child had its grace, or the operator asked twice: kill it.
    Kill,
}

impl ChildSupervisor {
    /// Install SIGINT/SIGTERM/SIGHUP handlers now, so a signal that lands
    /// between this call and the spawn cannot take the wrapper down alone.
    pub(crate) fn install() -> Result<Self> {
        let (tx, rx) = std::sync::mpsc::channel();
        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        std::thread::Builder::new()
            .name("serve-signal-watch".into())
            .spawn(move || {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .context("build the signal watcher runtime");
                let runtime = match runtime {
                    Ok(runtime) => runtime,
                    Err(error) => {
                        let _ = ready_tx.send(Err(error));
                        return;
                    }
                };
                runtime.block_on(async move {
                    let mut sources = match SignalSources::install_with_hangup(true) {
                        Ok(sources) => sources,
                        Err(error) => {
                            let _ = ready_tx.send(Err(error));
                            return;
                        }
                    };
                    let _ = ready_tx.send(Ok(()));
                    loop {
                        let name = sources.next().await;
                        if tx.send(OperatorSignal::from_name(name)).is_err() {
                            return;
                        }
                    }
                });
            })
            .context("spawn the signal watcher thread")?;
        ready_rx
            .recv()
            .context("the signal watcher thread ended before installing handlers")??;
        Ok(Self {
            signals: rx,
            observed: None,
            signal_count: 0,
            term_deadline: None,
        })
    }

    /// The first signal observed, if any. Decides the wrapper's exit code.
    pub(crate) fn observed(&self) -> Option<OperatorSignal> {
        self.observed
    }

    /// Fold in whatever arrived since the last step and say what to do.
    ///
    /// First signal: `Terminate`, and a grace clock starts. Grace expired or a
    /// second signal: `Kill`. Otherwise `Wait`. Idempotent once `Kill` has been
    /// returned; the owner reaps and stops calling.
    pub(crate) fn step(&mut self) -> ChildStep {
        while let Ok(signal) = self.signals.try_recv() {
            self.signal_count += 1;
            if self.observed.is_none() {
                self.observed = Some(signal);
            }
        }
        match (self.observed, self.term_deadline) {
            (None, _) => ChildStep::Wait,
            (Some(_), None) => {
                self.term_deadline = Some(Instant::now() + CHILD_TERM_GRACE);
                ChildStep::Terminate
            }
            (Some(_), Some(deadline)) => {
                if self.signal_count > 1 || Instant::now() >= deadline {
                    ChildStep::Kill
                } else {
                    ChildStep::Wait
                }
            }
        }
    }

    #[cfg(test)]
    fn with_signals(signals: std::sync::mpsc::Receiver<OperatorSignal>) -> Self {
        Self {
            signals,
            observed: None,
            signal_count: 0,
            term_deadline: None,
        }
    }
}

#[cfg(test)]
mod child_supervisor_tests {
    use super::*;

    #[test]
    fn no_signal_means_wait_and_no_exit_code() {
        let (_tx, rx) = std::sync::mpsc::channel();
        let mut supervisor = ChildSupervisor::with_signals(rx);
        assert_eq!(supervisor.step(), ChildStep::Wait);
        assert_eq!(supervisor.observed(), None);
    }

    #[test]
    fn the_first_signal_asks_the_child_to_terminate_then_waits_out_the_grace() {
        let (tx, rx) = std::sync::mpsc::channel();
        let mut supervisor = ChildSupervisor::with_signals(rx);
        tx.send(OperatorSignal::Terminate).unwrap();
        assert_eq!(supervisor.step(), ChildStep::Terminate);
        assert_eq!(supervisor.step(), ChildStep::Wait);
        assert_eq!(supervisor.observed(), Some(OperatorSignal::Terminate));
        assert_eq!(supervisor.observed().unwrap().exit_code(), 143);
    }

    #[test]
    fn a_second_signal_escalates_to_kill_without_waiting() {
        let (tx, rx) = std::sync::mpsc::channel();
        let mut supervisor = ChildSupervisor::with_signals(rx);
        tx.send(OperatorSignal::Interrupt).unwrap();
        assert_eq!(supervisor.step(), ChildStep::Terminate);
        tx.send(OperatorSignal::Interrupt).unwrap();
        assert_eq!(supervisor.step(), ChildStep::Kill);
        // The first signal still decides the exit code.
        assert_eq!(supervisor.observed().unwrap().exit_code(), 130);
    }

    #[test]
    fn an_expired_grace_escalates_to_kill() {
        let (tx, rx) = std::sync::mpsc::channel();
        let mut supervisor = ChildSupervisor::with_signals(rx);
        tx.send(OperatorSignal::Terminate).unwrap();
        assert_eq!(supervisor.step(), ChildStep::Terminate);
        supervisor.term_deadline = Some(Instant::now() - Duration::from_millis(1));
        assert_eq!(supervisor.step(), ChildStep::Kill);
    }
}
