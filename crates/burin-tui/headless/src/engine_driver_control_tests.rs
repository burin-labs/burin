//! Driver-level proof that a declared mid-run control event is actually sent,
//! at the declared point, on the live transport.
//!
//! These drive [`drain_prompt_turn`] over a synthetic frame stream — the same
//! helper the rest of the driver suite uses — so the placement is deterministic
//! and needs no model. What they assert is the half Burin owns: *when* the
//! control goes out and *which ACP frame* it is. What happens next (the turn
//! ending at a safe boundary, `user_cancelled` in the terminal, the steer being
//! spliced before the next model call) is Harn's, and is covered end to end by
//! `crates/burin-tui/app/tests/control_events_e2e.rs`.

use super::test_frames::{
    iteration_end_event_frame, prompt_response_frame, tool_call_frame, tool_call_update_frame,
};
use super::*;
use serde_json::json;

use crate::control_events::ControlPlan;
use tokio::sync::mpsc;

const PROMPT_ID: u64 = 7;
const SESSION: &str = "sess-control";

/// One control frame the dispatcher handed to the transport.
#[derive(Debug, Clone, PartialEq)]
struct SentControl {
    method: &'static str,
    params: Value,
    /// Tool calls that had settled at the moment it was sent. This is the
    /// field that makes the test non-vacuous: a control that fires at the
    /// wrong point is a different failure from one that never fires.
    at_tool_calls: u64,
}

/// Drive the drain over `frames` with `plan` armed, returning the controls that
/// were sent and the plan's own receipt.
async fn drain_with_controls(
    frames: Vec<String>,
    plan: ControlPlan,
) -> (Vec<SentControl>, Value, DrainedPromptTurn) {
    let (tx, mut rx) = mpsc::unbounded_channel();
    for frame in frames {
        tx.send(frame).expect("queue frame");
    }
    let mut plan = plan;
    let sent = std::cell::RefCell::new(Vec::new());
    let deliveries = SharedDeliveries::default();
    let record = |method: &'static str, params: Value| {
        sent.borrow_mut().push(SentControl {
            method,
            params,
            at_tool_calls: 0,
        });
    };
    let drained = {
        let mut controls = ControlDispatch::new(&mut plan, &deliveries, |event| {
            let mut ledger = deliveries.lock().expect("ledger");
            match event.kind.delivery() {
                None => {
                    ledger.withdraw_all(None, |method, params| {
                        record(method, params);
                        Ok::<(), anyhow::Error>(())
                    })?;
                    record(
                        burin_tui_protocol::method::SESSION_CANCEL,
                        burin_tui_protocol::session_cancel_params(SESSION),
                    );
                    Ok(None)
                }
                Some(delivery) => {
                    let pending = ledger.send(
                        |method, params| {
                            record(method, params);
                            Ok::<u64, anyhow::Error>(STEER_REQUEST_ID)
                        },
                        SESSION,
                        delivery,
                        ControlPlan::message_blocks(event),
                        None,
                        event.goal.as_ref().map(|goal| goal.objective.as_str()),
                    )?;
                    Ok(Some(pending.message_id))
                }
            }
        });
        drop(tx);
        drain_prompt_turn(
            &mut rx,
            PROMPT_ID,
            DrainWindow {
                prompt_turn_timeout: Duration::from_secs(30),
                ..DrainWindow::default()
            },
            &mut controls,
            // No operator signals in a scripted control-events test: the two
            // stop paths are independent, and installing a real handler here
            // would fight whatever the test binary already has.
            &mut StopWatch::disabled(),
            |_id, _method, _params| Ok(None),
        )
        .await
        .expect("drain")
    };
    plan.record_unanswered(deliveries.lock().expect("ledger").iter());
    // Re-read the fired counts from the plan receipt, which records the real
    // observed count rather than the placeholder above. A withdrawal rides on
    // the stop that sent it, so only the controls themselves are matched.
    let receipt = plan.into_receipt();
    let mut sent = sent.into_inner();
    let mut fired = receipt["fired"].as_array().expect("fired array").iter();
    for control in sent
        .iter_mut()
        .filter(|control| control.method != burin_tui_protocol::method::CANCEL_REQUEST)
    {
        let fired = fired.next().expect("a receipt per control");
        control.at_tool_calls = fired["fired_at_tool_calls"].as_u64().expect("count");
    }
    (sent, receipt, drained)
}

/// The request id the fake transport hands the steer's delivery prompt.
const STEER_REQUEST_ID: u64 = 100;

fn response_frame(id: u64, result: Value) -> String {
    json!({ "jsonrpc": "2.0", "id": id, "result": result }).to_string()
}

fn state_frame(update: Value) -> String {
    let mut update = update;
    update["sessionUpdate"] = json!("state_update");
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": { "sessionId": SESSION, "update": update },
    })
    .to_string()
}

/// Two settled tool calls, then a third the agent would have run.
fn three_tool_call_frames() -> Vec<String> {
    vec![
        tool_call_frame(SESSION, "tc_1", "read_file"),
        tool_call_update_frame(SESSION, "tc_1", Some("read_file"), "completed"),
        tool_call_frame(SESSION, "tc_2", "edit_file"),
        tool_call_update_frame(SESSION, "tc_2", Some("edit_file"), "completed"),
        tool_call_frame(SESSION, "tc_3", "run_command"),
        tool_call_update_frame(SESSION, "tc_3", Some("run_command"), "completed"),
        prompt_response_frame(PROMPT_ID),
    ]
}

#[tokio::test]
async fn a_stop_is_sent_as_session_cancel_after_exactly_the_declared_tool_calls() {
    let plan =
        ControlPlan::parse(r#"[{"afterToolCalls": 2, "kind": "stop"}]"#).expect("plan parses");
    let (sent, receipt, _) = drain_with_controls(three_tool_call_frames(), plan).await;

    assert_eq!(sent.len(), 1, "exactly one control went out");
    assert_eq!(sent[0].method, "session/cancel");
    assert_eq!(sent[0].params, json!({ "sessionId": SESSION }));
    assert_eq!(
        sent[0].at_tool_calls, 2,
        "the stop fired on the SECOND settled tool call, not the first or third"
    );
    assert_eq!(
        receipt["unfired"],
        json!([]),
        "nothing was left armed and undelivered"
    );
}

#[tokio::test]
async fn the_stop_goes_out_before_the_next_tool_call_settles() {
    // The driver-owned half of "an accepted stop ends the turn at the next safe
    // boundary and no stale tool work continues": the cancel must be on the
    // wire while the agent still had work queued, not after the stream drained.
    //
    // This harness deliberately does NOT model the engine honoring the cancel.
    // Every frame is pre-queued, so a fake "engine" here could only replay the
    // test author's own choice to stop emitting, and the assertion would be
    // circular. Whether Harn actually halts dispatch is asserted end to end in
    // `crates/burin-tui/app/tests/control_events_e2e.rs`, against the real
    // agent loop.
    let plan =
        ControlPlan::parse(r#"[{"afterToolCalls": 2, "kind": "stop"}]"#).expect("plan parses");
    let (sent, receipt, drained) = drain_with_controls(three_tool_call_frames(), plan).await;

    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].method, "session/cancel");
    assert_eq!(
        sent[0].at_tool_calls, 2,
        "the cancel was sent while a third tool call was still to come, not after all three settled"
    );
    assert_eq!(receipt["fired"][0]["fired_at_tool_calls"], json!(2));
    assert_eq!(
        drained.acc.settled_tool_call_count(),
        3,
        "this harness keeps streaming after the cancel on purpose: the driver \
         cannot and does not suppress engine frames, so a passing run here \
         proves delivery timing only"
    );
}

#[tokio::test]
async fn a_steer_is_sent_as_a_steer_delivery_and_the_turn_keeps_running() {
    // A steer is a redirect, not a termination: the agent must keep going.
    let plan = ControlPlan::parse(
        r#"[{"afterToolCalls": 1, "kind": "steer", "text": "switch to auth_v2.go"}]"#,
    )
    .expect("plan parses");
    let mut frames = three_tool_call_frames();
    // Harn inserts it at the next checkpoint, before the turn ends.
    frames.insert(
        3,
        response_frame(STEER_REQUEST_ID, json!({ "messageId": "m" })),
    );
    let (sent, receipt, drained) = drain_with_controls(frames, plan).await;

    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].method, "session/prompt");
    assert_eq!(sent[0].params["delivery"], json!("steer"));
    assert_eq!(
        sent[0].params["prompt"][0]["text"],
        json!("switch to auth_v2.go")
    );
    assert_eq!(sent[0].at_tool_calls, 1);
    assert_eq!(receipt["unfired"], json!([]));
    assert_eq!(receipt["fired"][0]["delivery"], json!("inserted"));
    assert_eq!(
        receipt["fired"][0]["message_id"], sent[0].params["messageId"],
        "the receipt names the message Harn was asked to insert"
    );
    assert_eq!(
        drained.acc.settled_tool_call_count(),
        3,
        "a steer does NOT end the turn: the agent ran its remaining tool calls"
    );
}

#[tokio::test]
async fn a_steer_the_turn_ended_before_taking_opens_the_next_turn_and_the_run_waits_for_it() {
    // The run's own prompt is answered first. Harn then opens a turn for the
    // steer; the run is over only when that turn is, and its result is the
    // run's. Stopping at the first answer dropped an accepted steer.
    let plan = ControlPlan::parse(
        r#"[{"afterToolCalls": 1, "kind": "steer", "text": "now do the docs"}]"#,
    )
    .expect("plan parses");
    let frames = vec![
        tool_call_frame(SESSION, "tc_1", "read_file"),
        tool_call_update_frame(SESSION, "tc_1", Some("read_file"), "completed"),
        prompt_response_frame(PROMPT_ID),
        state_frame(json!({ "state": "running" })),
        response_frame(STEER_REQUEST_ID, json!({ "messageId": "m" })),
        tool_call_frame(SESSION, "tc_2", "edit_file"),
        tool_call_update_frame(SESSION, "tc_2", Some("edit_file"), "completed"),
        state_frame(json!({ "state": "idle", "stopReason": "max_tokens" })),
    ];
    let (_, receipt, drained) = drain_with_controls(frames, plan).await;

    assert_eq!(receipt["fired"][0]["delivery"], json!("inserted"));
    assert_eq!(
        drained.acc.settled_tool_call_count(),
        2,
        "the steer's turn ran its tool call inside this run"
    );
    assert_eq!(
        drained.prompt_result.as_ref().expect("a result")["stopReason"],
        json!("max_tokens"),
        "the last turn's result is the run's"
    );
    assert_eq!(
        drained.incomplete_reason, None,
        "the drain ended on the idle update, not on a closed stream or a timeout"
    );
}

#[tokio::test]
async fn a_queued_follow_up_runs_as_its_own_turn_inside_the_run() {
    let plan = ControlPlan::parse(
        r#"[{"afterToolCalls": 1, "kind": "queue", "text": "then update the changelog"}]"#,
    )
    .expect("plan parses");
    // Each Harn run reports its own ledger from zero.
    let frames = vec![
        tool_call_frame(SESSION, "tc_1", "read_file"),
        tool_call_update_frame(SESSION, "tc_1", Some("read_file"), "completed"),
        iteration_end_event_frame(SESSION, 1, 0.5, 100, 10, 0, 0),
        prompt_response_frame(PROMPT_ID),
        state_frame(json!({ "state": "running" })),
        response_frame(STEER_REQUEST_ID, json!({ "messageId": "m" })),
        tool_call_frame(SESSION, "tc_2", "edit_file"),
        tool_call_update_frame(SESSION, "tc_2", Some("edit_file"), "completed"),
        iteration_end_event_frame(SESSION, 1, 0.25, 40, 4, 0, 0),
        state_frame(json!({ "state": "idle", "stopReason": "end_turn" })),
    ];
    let (sent, receipt, drained) = drain_with_controls(frames, plan).await;

    assert_eq!(sent[0].method, "session/prompt");
    assert_eq!(sent[0].params["delivery"], json!("queue"));
    assert_eq!(receipt["fired"][0]["kind"], json!("queue"));
    assert_eq!(receipt["fired"][0]["delivery"], json!("inserted"));
    assert_eq!(drained.acc.settled_tool_call_count(), 2);
    // The run's persisted usage must not fall when the second run's ledger
    // restarts; the canonical store refuses a decreasing checkpoint.
    let totals: Vec<_> = drained
        .acc
        .usage_checkpoints
        .iter()
        .map(|checkpoint| (checkpoint.totals.input_tokens, checkpoint.provider_calls))
        .collect();
    assert_eq!(totals, vec![(100, 1), (140, 2)]);
    assert_eq!(drained.acc.usage_totals.cost_usd, 0.75);
}

#[tokio::test]
async fn a_stop_with_a_prompt_queued_behind_it_is_accepted_by_the_stopped_turn() {
    // The person stops, then queues a question. Harn ends the turn as
    // `user_cancelled` and runs the question as its own turn, which ends
    // naturally. The stop is judged by the turn it stopped.
    let plan = ControlPlan::parse(
        r#"[{"afterToolCalls": 1, "kind": "stop"},
            {"afterToolCalls": 1, "kind": "queue", "text": "what version is in NOTES.md?"}]"#,
    )
    .expect("plan parses");
    let frames = vec![
        tool_call_frame(SESSION, "tc_1", "read_file"),
        tool_call_update_frame(SESSION, "tc_1", Some("read_file"), "completed"),
        response_frame(
            PROMPT_ID,
            json!({
                "stopReason": "cancelled",
                "_meta": {"harn": {"terminal": {"kind": "user_cancelled", "owner": "user"}}},
            }),
        ),
        state_frame(json!({ "state": "running" })),
        response_frame(STEER_REQUEST_ID, json!({ "messageId": "m" })),
        tool_call_frame(SESSION, "tc_2", "read_file"),
        tool_call_update_frame(SESSION, "tc_2", Some("read_file"), "completed"),
        state_frame(json!({ "state": "idle", "stopReason": "end_turn" })),
    ];
    let (sent, mut receipt, drained) = drain_with_controls(frames, plan).await;
    crate::control_events::mark_accepted_stop(&mut receipt, drained.stopped_turn_result());

    assert_eq!(
        sent.iter()
            .map(|control| control.method)
            .collect::<Vec<_>>(),
        vec!["session/cancel", "session/prompt"],
        "the stop goes out first and the queued prompt is not withdrawn"
    );
    assert_eq!(receipt["stop_accepted"], true);
    assert_eq!(receipt["stopped_terminal"], json!("user_cancelled"));
    assert_eq!(receipt["fired"][1]["delivery"], json!("inserted"));
    assert_eq!(
        drained.prompt_result.as_ref().unwrap()["stopReason"],
        "end_turn",
        "the queued prompt ran as its own next turn"
    );
}

async fn followup_after_inactivity(state: Value) -> Result<DrainedPromptTurn> {
    let (tx, mut frames) = mpsc::unbounded_channel();
    let deliveries = SharedDeliveries::default();
    let mut plan = ControlPlan::parse(
        r#"[{"afterToolCalls": 0, "kind": "queue", "text": "finish the follow-up"}]"#,
    )?;
    let mut controls = ControlDispatch::new(&mut plan, &deliveries, |event| {
        let pending = deliveries.lock().unwrap().send(
            |_, _| Ok::<_, anyhow::Error>(STEER_REQUEST_ID),
            SESSION,
            event.kind.delivery().unwrap(),
            ControlPlan::message_blocks(event),
            None,
            event.goal.as_ref().map(|goal| goal.objective.as_str()),
        )?;
        Ok(Some(pending.message_id))
    });
    for frame in [
        prompt_response_frame(PROMPT_ID),
        state_frame(json!({ "state": "running" })),
        response_frame(STEER_REQUEST_ID, json!({ "messageId": "m" })),
    ] {
        tx.send(frame)?;
    }
    let mut stop = StopWatch::disabled();
    let mut out = drain_prompt_turn(
        &mut frames,
        PROMPT_ID,
        DrainWindow {
            prompt_turn_timeout: Duration::from_secs(1),
            ..Default::default()
        },
        &mut controls,
        &mut stop,
        |_, _, _| Ok(None),
    )
    .await?;
    assert_eq!(out.incomplete_reason.as_deref(), Some("inactivity_timeout"));
    assert!(
        controls.harn_turn_running(),
        "the queued turn actually started"
    );
    assert!(
        deliveries.lock().unwrap().is_empty(),
        "the insertion receipt was settled"
    );
    tx.send(state_frame(state))?;
    drain_after_inactivity_timeout(
        &mut frames,
        PROMPT_ID,
        Duration::from_secs(3),
        None,
        &mut out,
        &mut controls,
        &mut stop,
        |_, _, _| Ok(None),
    )
    .await?;
    assert!(
        !controls.holds_run_open(),
        "the follow-up terminal settled the run"
    );
    Ok(out)
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn followup_idle_in_inactivity_grace_keeps_the_followup_result() {
    let out = followup_after_inactivity(json!({ "state": "idle", "stopReason": "max_tokens" }))
        .await
        .unwrap();
    assert!(out.completed);
    assert_eq!(out.prompt_result.unwrap()["stopReason"], "max_tokens");
    assert_eq!(
        out.incomplete_reason.as_deref(),
        Some("inactivity_timeout_with_terminal_status")
    );
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn followup_failure_in_inactivity_grace_remains_a_prompt_error() {
    let error = followup_after_inactivity(json!({
        "state": "idle", "stopReason": "error",
        "error": { "code": -32000, "message": "follow-up failed", "data": { "detail": "kept" } }
    }))
    .await
    .expect_err("a failed follow-up must not become an inactivity timeout");
    let error = error.downcast::<PromptResponseError>().unwrap();
    assert_eq!(error.message, "follow-up failed");
    assert_eq!(error.data.unwrap()["detail"], "kept");
}

#[tokio::test]
async fn a_stop_withdraws_a_pending_steer_before_it_cancels() {
    // A pending steer survives `session/cancel` and opens the next turn, so a
    // stop that only cancelled would start new work after the person stopped.
    let plan = ControlPlan::parse(
        r#"[{"afterToolCalls": 1, "kind": "steer", "text": "go left"},
            {"afterToolCalls": 2, "kind": "stop"}]"#,
    )
    .expect("plan parses");
    let frames = vec![
        tool_call_frame(SESSION, "tc_1", "read_file"),
        tool_call_update_frame(SESSION, "tc_1", Some("read_file"), "completed"),
        tool_call_frame(SESSION, "tc_2", "edit_file"),
        tool_call_update_frame(SESSION, "tc_2", Some("edit_file"), "completed"),
        json!({
            "jsonrpc": "2.0",
            "id": STEER_REQUEST_ID,
            "error": {
                "code": -32800,
                "message": "request cancelled",
                "data": { "reason": "request_cancelled", "messageId": "m" },
            },
        })
        .to_string(),
        response_frame(PROMPT_ID, json!({ "stopReason": "cancelled" })),
    ];
    let (sent, receipt, _) = drain_with_controls(frames, plan).await;

    assert_eq!(
        sent.iter()
            .map(|control| control.method)
            .collect::<Vec<_>>(),
        vec!["session/prompt", "$/cancel_request", "session/cancel"],
        "the withdrawal goes out before the cancel"
    );
    assert_eq!(sent[1].params, json!({ "requestId": STEER_REQUEST_ID }));
    assert_eq!(receipt["fired"][0]["delivery"], json!("withdrawn"));
}

#[tokio::test]
async fn a_steer_harn_never_answers_is_reported_unanswered() {
    // The falsifier for the delivery half: without an answer the receipt must
    // not read like a delivered steer.
    let plan = ControlPlan::parse(r#"[{"afterToolCalls": 1, "kind": "steer", "text": "go left"}]"#)
        .expect("plan parses");
    let (_, receipt, _) = drain_with_controls(three_tool_call_frames(), plan).await;
    assert_eq!(receipt["fired"][0]["delivery"], json!("unanswered"));
}

#[tokio::test]
async fn an_armed_control_the_run_never_reaches_is_reported_unfired() {
    // The falsifier for the whole instrument. A run that ends before the
    // threshold must NOT look like a delivered control: without the `unfired`
    // half of the receipt, "no control was sent" and "the control was sent and
    // honored" produce the same empty `fired` list, and every control eval
    // would pass vacuously forever.
    let plan =
        ControlPlan::parse(r#"[{"afterToolCalls": 9, "kind": "stop"}]"#).expect("plan parses");
    let (sent, receipt, _) = drain_with_controls(three_tool_call_frames(), plan).await;

    assert!(sent.is_empty(), "the threshold was never reached");
    assert_eq!(receipt["fired"], json!([]));
    assert_eq!(
        receipt["unfired"],
        json!([{ "kind": "stop", "after_tool_calls": 9 }]),
        "the undelivered control is visible, so the eval verify can fail the trial"
    );
}

#[tokio::test]
async fn a_run_with_no_declared_controls_sends_nothing() {
    // The negative control for the two tests above: the same frame stream with
    // an empty plan must produce zero control frames. Without this, a
    // dispatcher that fired on every frame would still pass the assertions
    // that only check what WAS sent.
    let (sent, receipt, drained) =
        drain_with_controls(three_tool_call_frames(), ControlPlan::default()).await;

    assert!(sent.is_empty());
    assert_eq!(receipt["fired"], json!([]));
    assert_eq!(receipt["unfired"], json!([]));
    assert_eq!(drained.acc.settled_tool_call_count(), 3);
}

#[tokio::test]
async fn a_steer_and_a_later_stop_both_fire_at_their_own_thresholds() {
    let plan = ControlPlan::parse(
        r#"[{"afterToolCalls": 3, "kind": "stop"},
            {"afterToolCalls": 1, "kind": "steer", "text": "use the other file"}]"#,
    )
    .expect("plan parses");
    let (sent, receipt, _) = drain_with_controls(three_tool_call_frames(), plan).await;

    assert_eq!(
        sent.iter()
            .map(|control| (control.method, control.at_tool_calls))
            .collect::<Vec<_>>(),
        vec![
            ("session/prompt", 1),
            ("$/cancel_request", 0),
            ("session/cancel", 3)
        ],
        "steer first at 1, stop at 3"
    );
    assert_eq!(receipt["unfired"], json!([]));
}

async fn delayed_stop_response(
    response: Option<&str>,
    send_stop: bool,
) -> (Value, DrainedPromptTurn, Duration) {
    let (tx, mut rx) = mpsc::unbounded_channel();
    let response = response.map(str::to_owned);
    let sender =
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(200)).await;
            if let Some(reason) = response {
                if reason == "cancelled" {
                    tx.send(json!({"jsonrpc":"2.0","method":"_harn/agentEvent","params": {
                    "sessionId": SESSION, "kind":"typed_checkpoint", "checkpoint": {
                        "schema":"harn.agent_terminal.v1",
                        "terminal":{"kind":"user_cancelled","reason":"cancelled","owner":"user"}
                    }
                }}).to_string()).ok();
                }
                tx.send(
                    json!({"jsonrpc":"2.0","id":PROMPT_ID,"result":{"stopReason":reason}})
                        .to_string(),
                )
                .ok();
            }
            // Keep the stream open: no response must exhaust the bounded grace,
            // rather than accidentally passing because the sender disappeared.
            std::future::pending::<()>().await;
            drop(tx);
        });
    let mut plan = if send_stop {
        ControlPlan::parse(r#"[{"afterToolCalls":0,"kind":"stop"}]"#).unwrap()
    } else {
        ControlPlan::default()
    };
    let start = tokio::time::Instant::now();
    let drained = {
        let deliveries = SharedDeliveries::default();
        let mut controls = ControlDispatch::new(&mut plan, &deliveries, |_| Ok(None));
        drain_prompt_turn(
            &mut rx,
            PROMPT_ID,
            DrainWindow {
                prompt_turn_timeout: Duration::from_secs(30),
                wall_clock_deadline: Some(start + Duration::from_millis(100)),
                turn_start: Some(start),
                spend_cap_usd: None,
                continuous: false,
            },
            &mut controls,
            &mut StopWatch::disabled(),
            |_, _, _| Ok(None),
        )
        .await
        .unwrap()
    };
    sender.abort();
    let elapsed = start.elapsed();
    let mut receipt = plan.into_receipt();
    crate::control_events::mark_accepted_stop(&mut receipt, drained.prompt_result.as_ref());
    (receipt, drained, elapsed)
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_sent_stop_keeps_its_cancelled_response_past_the_wall_deadline() {
    let (receipt, drained, elapsed) = delayed_stop_response(Some("cancelled"), true).await;
    assert_eq!(receipt["fired"].as_array().unwrap().len(), 1);
    assert_eq!(receipt["stop_accepted"], true);
    assert_eq!(
        drained.prompt_result.as_ref().unwrap()["stopReason"],
        "cancelled"
    );
    assert!(!drained.completed);
    assert_eq!(elapsed, Duration::from_millis(200));
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_sent_stop_without_a_response_still_times_out_and_is_not_accepted() {
    let (receipt, drained, elapsed) = delayed_stop_response(None, true).await;
    assert_eq!(receipt["stop_accepted"], false);
    assert!(drained.prompt_result.is_none());
    assert_eq!(
        drained.incomplete_reason.as_deref(),
        Some("wall_clock_timeout")
    );
    assert_eq!(
        elapsed,
        Duration::from_millis(100) + POST_TIMEOUT_DRAIN_GRACE
    );
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_late_natural_response_does_not_accept_stop_or_complete_the_timed_out_turn() {
    let (receipt, drained, _) = delayed_stop_response(Some("end_turn"), true).await;
    assert_eq!(receipt["stop_accepted"], false);
    assert!(
        drained.prompt_result.is_some(),
        "preserve the actual late response"
    );
    assert!(!drained.completed);
    assert_eq!(
        drained.incomplete_reason.as_deref(),
        Some("wall_clock_timeout")
    );
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn no_sent_stop_does_not_extend_the_wall_deadline() {
    let (receipt, drained, elapsed) = delayed_stop_response(Some("cancelled"), false).await;
    assert_eq!(receipt["stop_accepted"], false);
    assert!(drained.prompt_result.is_none());
    assert_eq!(elapsed, Duration::from_millis(100));
}
