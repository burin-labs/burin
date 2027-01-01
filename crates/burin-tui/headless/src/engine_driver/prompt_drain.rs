//! Draining one prompt turn's frame stream.
//!
//! Moved out of `engine_driver.rs` verbatim to keep that file under the
//! Rust file-length cap. The loop is where the two stop controls meet: the
//! scripted `--control-events` plan ([`super::ControlDispatch`])
//! and a real operator signal ([`crate::interrupt::StopWatch`]) both act at
//! the same frame-receive await, and neither knows about the other.

use std::time::Duration;

use anyhow::Result;
use burin_tui_protocol::{HarnTurnState, HostCheckProgress};
use serde_json::Value;
use tokio::time::timeout;

use crate::control_events::ControlEvent;
#[cfg(test)]
use crate::control_events::ControlPlan;
use crate::interrupt::{DrainProgress, StopRecv, StopWatch, REARM_AFTER_CONTROL};

use super::prompt_terminal::DrainedPromptTurn;
use super::{ControlDispatch, FrameStep};
use burin_tui_util::usage_store::{spend_figure, UsageCheckpoint};

/// [`drain_prompt_turn`] for a run that declared no control events.
///
/// Every pre-existing driver test exercises the uncontrolled path; this keeps
/// them asserting the same thing without threading an always-empty dispatcher
/// through each one.
#[cfg(test)]
pub(super) async fn drain_prompt_turn_uncontrolled(
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    prompt_id: u64,
    prompt_turn_timeout: Duration,
    wall_clock_deadline: Option<tokio::time::Instant>,
    turn_start: Option<tokio::time::Instant>,
    mut pump_host_request: impl FnMut(Value, &str, &Value) -> Result<()>,
) -> Result<DrainedPromptTurn> {
    let mut plan = ControlPlan::default();
    let deliveries = super::SharedDeliveries::default();
    let mut controls = ControlDispatch::new(&mut plan, &deliveries, |_| {
        unreachable!("an empty control plan never yields a due event")
    });
    drain_prompt_turn(
        frames,
        prompt_id,
        DrainWindow {
            prompt_turn_timeout,
            wall_clock_deadline,
            turn_start,
            spend_cap_usd: None,
            continuous: false,
        },
        &mut controls,
        &mut StopWatch::disabled(),
        |id, method, params| pump_host_request(id, method, params).map(|()| None),
    )
    .await
}

/// How long to keep reading after a `budget_exhausted` event for the typed
/// terminal and the `session/prompt` response that follow it. The engine is
/// in-process, so this is paperwork latency, not model latency; the window only
/// has to be long enough that a healthy engine never loses the race, and short
/// enough that an engine which dies mid-seal does not stall the runner.
const BUDGET_TERMINAL_GRACE: Duration = Duration::from_secs(5);

/// Named so the timeout arm can tell "we were waiting for the budget terminal"
/// from a real inactivity or wall-clock timeout, and report neither.
const BUDGET_TERMINAL_GRACE_REASON: &str = "budget_terminal_grace";

/// The quiet-stretch timeout. Named because the arm below has to tell a quiet
/// stretch with nothing running from one spent inside a tool call the agent
/// asked for, and only the first of those is a lost engine.
const INACTIVITY_TIMEOUT_REASON: &str = "inactivity_timeout";

/// The three clocks a drain runs against, carried together because they are
/// read together on every frame: how long a quiet stretch may last, when the
/// whole turn runs out of wall time, and when it started.
#[derive(Clone, Copy, Default)]
pub(super) struct DrainWindow {
    pub prompt_turn_timeout: Duration,
    pub wall_clock_deadline: Option<tokio::time::Instant>,
    pub turn_start: Option<tokio::time::Instant>,
    /// The USD cap the live spend line on stderr is read against. Harn
    /// enforces it; the drain only reports progress toward it.
    pub spend_cap_usd: Option<f64>,
    /// The session idles between requests instead of ending (the assistant
    /// coordinating workers). A quiet stretch is then its normal state, so only
    /// the wall clock, a stop or the end of the stream ends the drain.
    pub continuous: bool,
}

pub(super) async fn drain_prompt_turn(
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    prompt_id: u64,
    window: DrainWindow,
    controls: &mut ControlDispatch<'_, impl FnMut(&ControlEvent) -> Result<Option<String>>>,
    stop: &mut StopWatch<'_>,
    mut pump_host_request: impl FnMut(Value, &str, &Value) -> Result<Option<Value>>,
) -> Result<DrainedPromptTurn> {
    let DrainWindow {
        prompt_turn_timeout,
        wall_clock_deadline,
        turn_start,
        spend_cap_usd,
        continuous,
    } = window;
    let mut out = DrainedPromptTurn::default();
    let mut reported_provider_usage_events = 0;
    let mut reported_host_checks = out.acc.host_check_progress.len();
    // Set when a `budget_exhausted` event lands. The event is a STREAMING
    // signal, not the end of the turn: Harn goes on to seal a typed terminal
    // and answer `session/prompt`, and both carry facts the event does not —
    // the terminal kind, and the iteration and limit that produced the stop.
    // Breaking here is what left `prompt_result`, `terminal`, `final_status`
    // and `stop_reason` all null on a `max_iterations` trial while the outcome
    // read `completed`. So keep draining for a bounded grace, and seal from the
    // event alone only if the response never comes.
    let mut budget_grace: Option<tokio::time::Instant> = None;
    let mut stop_grace: Option<tokio::time::Instant> = None;
    // Our prompt was answered, and the drain is still open only because Harn
    // owes an answer to a delivery or runs a turn it opened for one.
    let mut answered = false;
    // The inactivity limit runs from here. A frame that shows no work leaves it.
    let mut last_progress = tokio::time::Instant::now();
    // A control declared at threshold 0 fires before the agent runs a single
    // tool, so poll once before the first frame rather than only after one.
    controls.poll(0)?;
    loop {
        if stop_grace.is_none()
            && budget_grace.is_none()
            && wall_clock_deadline.is_some_and(|deadline| deadline <= tokio::time::Instant::now())
            && (controls.stop_was_sent() || stop.incomplete_reason().is_some())
        {
            stop_grace = Some(tokio::time::Instant::now() + super::POST_TIMEOUT_DRAIN_GRACE);
        }
        let quiet_left = prompt_turn_timeout.saturating_sub(last_progress.elapsed());
        let (recv_timeout, timeout_reason) = if let Some(grace) = stop_grace {
            let remaining = grace.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                out.incomplete_reason = Some("wall_clock_timeout".to_string());
                break;
            }
            (remaining, "wall_clock_timeout")
        } else if let Some(grace) = budget_grace {
            // The turn is already over; we are only waiting for its paperwork.
            // This window overrides the inactivity and wall clocks, both of
            // which would otherwise report a timeout for a turn that ended.
            let remaining = grace.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                out.seal_budget_without_response();
                break;
            }
            (remaining, BUDGET_TERMINAL_GRACE_REASON)
        } else if let Some(deadline) = wall_clock_deadline {
            let remaining_wall = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining_wall.is_zero() {
                out.incomplete_reason = Some("wall_clock_timeout".to_string());
                break;
            }
            if remaining_wall <= quiet_left {
                (remaining_wall, "wall_clock_timeout")
            } else {
                (quiet_left, INACTIVITY_TIMEOUT_REASON)
            }
        } else {
            (quiet_left, INACTIVITY_TIMEOUT_REASON)
        };
        let progress = DrainProgress {
            settled_tool_calls: out.acc.settled_tool_call_count(),
            declared_controls_pending: controls.pending_count(),
            spend: out.acc.live_spend_checkpoint().map(|checkpoint| {
                crate::control_socket::SpendStatus {
                    known_cost_usd: checkpoint.totals.cost_usd,
                    complete: !checkpoint.totals.cost_is_floor,
                    model_calls: checkpoint.provider_calls,
                }
            }),
        };
        if let Some(spend) = progress.spend {
            controls.publish_run_spend(spend.known_cost_usd);
        }
        let raw = match stop
            .recv(frames, recv_timeout, timeout_reason, progress)
            .await
        {
            StopRecv::Frame(raw) => raw,
            // Our turn is settled; nothing more is coming for what Harn owed.
            StopRecv::Closed if answered && !controls.harn_turn_running() => break,
            StopRecv::Closed => {
                // A stream that ends during the grace window ends a turn that
                // was already over: seal it from the budget event rather than
                // reporting a lost stream.
                if stop_grace.is_some() {
                    out.incomplete_reason = Some("wall_clock_timeout".to_string());
                } else if budget_grace.is_some() {
                    out.seal_budget_without_response();
                } else {
                    out.incomplete_reason = Some("frame_stream_closed".to_string());
                }
                break;
            }
            // A cancel was just sent; recompute the (now shorter) window and
            // keep draining so the cancelled terminal can still land.
            StopRecv::TimedOut(REARM_AFTER_CONTROL) => {
                last_progress = tokio::time::Instant::now();
                continue;
            }
            StopRecv::TimedOut(BUDGET_TERMINAL_GRACE_REASON) => {
                out.seal_budget_without_response();
                break;
            }
            StopRecv::TimedOut(_) if answered && !controls.harn_turn_running() => {
                // Our turn is settled and no turn of Harn's started for what
                // it still owes. The receipt names each unanswered delivery.
                break;
            }
            StopRecv::TimedOut(reason) => {
                if reason == "wall_clock_timeout"
                    && stop_grace.is_none()
                    && (controls.stop_was_sent() || stop.incomplete_reason().is_some())
                {
                    // Re-enter the same control-aware receive loop for bounded
                    // terminal paperwork. A second operator stop still forces
                    // this wait to end through StopWatch.
                    continue;
                }
                // A quiet stretch means the engine stopped talking to us. It
                // does not mean that when a tool call the agent issued has not
                // settled: the engine is executing that request and owes us its
                // terminal update, and a tool call emits no frames while it
                // runs. Sealing here reported a working agent as one that "went
                // idle without producing a response" — and because the model
                // picks `wait_command`'s own `timeout_ms` with no cap, any wait
                // at or past the window killed the turn every time.
                //
                // So the window is spent, not the turn: keep draining and let
                // the wall clock end it. The wall clock is the real backstop and
                // it is checked at the top of every pass, so a tool that never
                // returns still terminates — under `wall_clock_timeout`, with
                // its abandoned call named in `tool_call_events`. With no wall
                // clock configured there is no backstop to fall back on, so the
                // old behavior stands rather than waiting forever. A
                // continuous session is quiet whenever it idles, so it gets
                // the same extension.
                // So does a model on this computer that is still reading its
                // prompt, which takes minutes on a slow one and sends nothing.
                if reason == INACTIVITY_TIMEOUT_REASON && wall_clock_deadline.is_some() {
                    let tool_call = continuous || out.acc.has_outstanding_tool_call();
                    if tool_call {
                        out.tool_call_inactivity_extensions =
                            out.tool_call_inactivity_extensions.saturating_add(1);
                    }
                    if tool_call || !out.local_calls_reading.is_empty() {
                        last_progress = tokio::time::Instant::now();
                        continue;
                    }
                }
                out.incomplete_reason = Some(reason.to_string());
                break;
            }
            StopRecv::Forced => {
                if budget_grace.is_some() {
                    out.seal_budget_without_response();
                } else {
                    out.incomplete_reason = Some("interrupted_forced".to_string());
                }
                break;
            }
        };
        let step = out.handle_frame(&raw, prompt_id, turn_start, &mut pump_host_request)?;
        // Read after the frame is handled: answering a host request can take a while.
        if out.last_frame_was_progress {
            last_progress = tokio::time::Instant::now();
        }
        match step {
            FrameStep::Continue => {
                if out.acc.provider_usage_events > reported_provider_usage_events {
                    if let Some(checkpoint) = out.acc.live_spend_checkpoint() {
                        eprintln!("{}", live_spend_line(&checkpoint, spend_cap_usd));
                    } else {
                        let unavailable = burin_tui_util::localization::translate("unavailable");
                        eprintln!(
                            "{}",
                            live_spend_fields(unavailable, unavailable, spend_cap_usd)
                        );
                    }
                    reported_provider_usage_events = out.acc.provider_usage_events;
                }
                for progress in &out.acc.host_check_progress[reported_host_checks..] {
                    eprintln!("{}", host_check_line(progress));
                }
                reported_host_checks = out.acc.host_check_progress.len();
                // Poll after every folded frame, not only after tool frames:
                // the accumulator is the one place that knows a call settled,
                // and reading its count here keeps the trigger in the owner
                // instead of re-deriving tool lifecycle in the driver.
                controls.poll(out.acc.settled_tool_call_count())?;
            }
            FrameStep::Completed => {
                if stop_grace.is_some() {
                    out.completed = false;
                    if out
                        .prompt_result
                        .as_ref()
                        .and_then(|value| value.get("stopReason"))
                        .and_then(Value::as_str)
                        != Some("cancelled")
                        || out.incomplete_reason.is_none()
                    {
                        out.incomplete_reason = Some("wall_clock_timeout".to_string());
                    }
                    break;
                }
                answered = true;
                if !controls.holds_run_open() {
                    break;
                }
            }
            FrameStep::BudgetExhausted(status) => {
                out.record_budget_exhausted(status);
                budget_grace = Some(tokio::time::Instant::now() + BUDGET_TERMINAL_GRACE);
                controls.poll(out.acc.settled_tool_call_count())?;
            }
            frame => {
                let ended = settle_followup_frame(frame, &mut out, controls, stop)?;
                if (answered || ended) && !controls.holds_run_open() {
                    break;
                }
            }
        }
    }
    Ok(out)
}

fn settle_followup_frame(
    frame: FrameStep,
    out: &mut DrainedPromptTurn,
    controls: &mut ControlDispatch<'_, impl FnMut(&ControlEvent) -> Result<Option<String>>>,
    stop: &mut StopWatch<'_>,
) -> Result<bool> {
    match frame {
        FrameStep::Response { id, result } => {
            if controls.settle_response(&id, &result, stop) == Some(true) {
                out.adopt_turn_result(result);
                return Ok(true);
            }
        }
        FrameStep::ErrorResponse {
            id,
            code,
            message,
            data,
        } => {
            if controls.settle_error(&id, code, &message, data.as_ref(), stop) == Some(true) {
                return Err(out.prompt_error(code, message, data));
            }
        }
        FrameStep::TurnState(HarnTurnState::Running) => {
            if controls.harn_turn_started() {
                out.acc.begin_next_run();
                out.completed = false;
            }
        }
        FrameStep::TurnState(HarnTurnState::Idle { result }) => {
            if controls.harn_turn_ended() {
                out.adopt_turn_result(result);
                return Ok(true);
            }
        }
        FrameStep::TurnState(HarnTurnState::Failed {
            code,
            message,
            data,
        }) => {
            if controls.harn_turn_ended() {
                return Err(out.prompt_error(code, message, data));
            }
        }
        FrameStep::Continue | FrameStep::Completed | FrameStep::BudgetExhausted(_) => {
            unreachable!("only delivery responses and turn states reach the follow-up reducer")
        }
    }
    Ok(false)
}

/// After the inactivity timer fires, keep reading `frames` for a short, bounded
/// grace window in case the engine flushed a terminal status (a `session/prompt`
/// response, or a `budget_exhausted` event) right as the timer expired.
///
/// This is the fix for the headless eval driver discarding terminal/budget
/// frames when the inactivity timer fires mid-LLM-call: dense local models
/// routinely exceed the inactivity window with no intermediate frames, so a
/// valid completion (or a budget-exhausted turn) would otherwise be mis-scored
/// as a timeout. The engine is in-process and `frames` is still live here, so
/// the only thing standing between us and the terminal frame was the original
/// loop breaking without draining.
///
/// Mutates `out` in place: on success it sets `prompt_result`/`completed` (for a
/// terminal response) and distinguishes a captured natural terminal
/// (`inactivity_timeout_with_terminal_status`) from a genuine loss of contact
/// (`inactivity_timeout_no_response`). Typed non-natural terminal reasons remain
/// authoritative.
#[allow(clippy::too_many_arguments)]
pub(super) async fn drain_after_inactivity_timeout(
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    prompt_id: u64,
    grace: Duration,
    turn_start: Option<tokio::time::Instant>,
    out: &mut DrainedPromptTurn,
    controls: &mut ControlDispatch<'_, impl FnMut(&ControlEvent) -> Result<Option<String>>>,
    stop: &mut StopWatch<'_>,
    mut pump_host_request: impl FnMut(Value, &str, &Value) -> Result<Option<Value>>,
) -> Result<()> {
    let deadline = tokio::time::Instant::now() + grace;
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            break;
        }
        let raw = match timeout(remaining, frames.recv()).await {
            Ok(Some(raw)) => raw,
            // Channel closed or grace elapsed with no terminal frame: genuine
            // loss of contact. Leave `completed = false`.
            Ok(None) | Err(_) => break,
        };
        match out.handle_frame(&raw, prompt_id, turn_start, &mut pump_host_request)? {
            FrameStep::Continue => {}
            FrameStep::Completed => {
                // A terminal response arrived after the timer fired — the turn
                // was slow, not stalled. For a natural terminal, re-stamp the
                // reason so the runner can see it was captured past the
                // window. A typed non-natural terminal is still incomplete;
                // preserve the more specific reason set by `handle_frame`.
                if out.completed {
                    out.incomplete_reason =
                        Some("inactivity_timeout_with_terminal_status".to_string());
                }
                if !controls.holds_run_open() {
                    return Ok(());
                }
            }
            FrameStep::BudgetExhausted(status) => {
                // A hard budget ceiling fired around the timeout boundary. This
                // is a real terminal status, not a loss of contact — capture it
                // so the runner scores it as budget_exhausted, not a timeout.
                out.finish_budget_exhausted(status);
                out.incomplete_reason = Some("inactivity_timeout_with_terminal_status".to_string());
                return Ok(());
            }
            frame => {
                if settle_followup_frame(frame, out, controls, stop)? && !controls.holds_run_open()
                {
                    if out.completed {
                        out.incomplete_reason =
                            Some("inactivity_timeout_with_terminal_status".into());
                    }
                    return Ok(());
                }
            }
        }
    }
    out.completed = false;
    out.incomplete_reason = Some("inactivity_timeout_no_response".to_string());
    Ok(())
}

/// One stderr line per completed model call: the run's spend so far, read
/// against the cap when one is armed. Stdout stays the JSON envelope.
pub(crate) fn live_spend_line(checkpoint: &UsageCheckpoint, cap_usd: Option<f64>) -> String {
    let totals = checkpoint.totals;
    live_spend_fields(
        &spend_figure(totals.cost_usd, totals.cost_is_floor),
        &checkpoint.provider_calls.to_string(),
        cap_usd,
    )
}

/// One stderr line per sample of a project check Burin runs on its own, so a
/// person watching a long suite sees it working rather than a silent run.
pub(crate) fn host_check_line(progress: &HostCheckProgress) -> String {
    let command = progress.command.as_str();
    let seconds = progress.elapsed_ms / 1000;
    match progress.phase.as_str() {
        "finished" => burin_tui_util::localized_format!(
            "burin: project check finished after {seconds}s: {command}",
            seconds = seconds,
            command = command
        ),
        "timed_out" => burin_tui_util::localized_format!(
            "burin: project check stopped at its {seconds}s limit: {command}",
            seconds = progress.limit_ms / 1000,
            command = command
        ),
        _ => burin_tui_util::localized_format!(
            "burin: project check running for {seconds}s: {command}",
            seconds = seconds,
            command = command
        ),
    }
}

fn live_spend_fields(spend: &str, calls: &str, cap_usd: Option<f64>) -> String {
    let cap = cap_usd
        .map(|cap| burin_tui_util::localized_format!(" of the ${cap:.4} cap", cap = cap))
        .unwrap_or_default();
    burin_tui_util::localized_format!(
        "burin: cost: {spend}{cap}; model calls: {calls}",
        spend = spend,
        cap = cap,
        calls = calls
    )
}

#[cfg(test)]
mod spend_line_tests {
    use super::*;
    use burin_tui_util::localization::{locale, translate, Locale};
    use burin_tui_util::usage_store::UsageTotals;

    #[test]
    fn spending_progress_preserves_price_certainty_in_every_locale() {
        if std::env::var_os("BURIN_SPEND_LOCALE_CHILD").is_none() {
            for (identifier, expected) in [
                ("en", Locale::En),
                ("es", Locale::Es),
                ("fr", Locale::Fr),
                ("de", Locale::De),
                ("pt-BR", Locale::PtBr),
                ("it", Locale::It),
                ("ja", Locale::Ja),
                ("ko", Locale::Ko),
                ("zh-Hans", Locale::ZhHans),
                ("ru", Locale::Ru),
            ] {
                let output = std::process::Command::new(std::env::current_exe().unwrap())
                    .args([
                        "--exact",
                        "engine_driver::prompt_drain::spend_line_tests::spending_progress_preserves_price_certainty_in_every_locale",
                        "--nocapture",
                    ])
                    .env("BURIN_SPEND_LOCALE_CHILD", format!("{expected:?}"))
                    .env("BURIN_LOCALE", identifier)
                    .output()
                    .unwrap();
                let stdout = String::from_utf8_lossy(&output.stdout);
                assert!(
                    output.status.success(),
                    "{identifier}: {stdout}\n{}",
                    String::from_utf8_lossy(&output.stderr)
                );
                assert!(stdout.contains("SPEND_LOCALE_REACHED states=4 caps=2"));
            }
            return;
        }
        assert_eq!(
            format!("{:?}", locale()),
            std::env::var("BURIN_SPEND_LOCALE_CHILD").unwrap()
        );
        if locale() != Locale::En {
            for key in [
                " of the ${cap:.4} cap",
                "at least ${cost_usd:.4} (some calls unpriced)",
                "burin: cost: {spend}{cap}; model calls: {calls}",
                "unpriced (no call reported a price)",
            ] {
                assert_ne!(translate(key), key, "untranslated spending caption: {key}");
            }
        }
        for cap in [None, Some(0.02)] {
            for (cost_usd, cost_is_floor) in
                [(0.0, false), (0.0012, false), (0.0, true), (0.0012, true)]
            {
                let checkpoint = UsageCheckpoint {
                    totals: UsageTotals {
                        cost_usd,
                        cost_is_floor,
                        ..Default::default()
                    },
                    provider_calls: 17,
                    ..Default::default()
                };
                let line = live_spend_line(&checkpoint, cap);
                assert!(line.ends_with("17"), "{line}");
                assert_eq!(line.contains("$0.0200"), cap.is_some(), "{line}");
                assert_eq!(
                    line.contains("$0.0000"),
                    cost_usd == 0.0 && !cost_is_floor,
                    "{line}"
                );
                assert_eq!(line.contains("$0.0012"), cost_usd > 0.0, "{line}");
                if cost_is_floor && cost_usd == 0.0 {
                    assert!(
                        line.contains(translate("unpriced (no call reported a price)")),
                        "{line}"
                    );
                }
                if cost_is_floor {
                    let mut measured = checkpoint;
                    measured.totals.cost_is_floor = false;
                    assert_ne!(line, live_spend_line(&measured, cap));
                }
                if locale() != Locale::En {
                    assert!(!line.contains("burin: cost:"), "{line}");
                    assert!(!line.contains("unpriced"), "{line}");
                    assert!(!line.contains("at least"), "{line}");
                }
                if locale() == Locale::Fr && cost_usd == 0.0012 && !cost_is_floor && cap.is_some() {
                    assert_eq!(
                        line,
                        "burin : coût : $0.0012 sur un plafond de $0.0200 ; appels au modèle : 17"
                    );
                }
            }
        }
        println!("SPEND_LOCALE_REACHED states=4 caps=2");
    }
}
