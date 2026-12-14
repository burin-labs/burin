//! Unit tests for [`super`], covering drain, timeout, and rollup behavior.
//!
//! Goldens live in `engine_driver_golden_tests.rs`.

use super::*;
use serde_json::json;

use burin_tui_protocol::PROVIDER_ATTEMPTS_CHECKPOINT_SCHEMA;
use tokio::sync::mpsc;

use super::test_frames::*;

#[path = "engine_driver_pipeline_input_tests.rs"]
mod pipeline_input_tests;

#[path = "engine_driver_inactivity_tests.rs"]
mod inactivity_tests;

#[path = "engine_driver_provider_attempt_tests.rs"]
mod provider_attempt_tests;

/// Acceptance for #1287: a ~30-minute turn that keeps emitting heartbeats
/// stays alive past the point a fixed-duration timer would have fired, then
/// completes cleanly. Drives virtual time — no real sleeping, zero network.
///
/// This is the Rust re-home of the deleted Node
/// `tui/test/runtime/supervisor-long-prompt.test.ts`.
fn openai_budget_status(cost_usd: f64) -> BudgetExhaustedStatus {
    BudgetExhaustedStatus {
        kind: Some("llm_cost_usd".to_string()),
        cost_usd: Some(cost_usd),
        limit: Some("llm_cost_usd".to_string()),
        limit_value: serde_json::Number::from_f64(1.25),
        projected_cost_usd: Some(0.75),
        session_cost_usd: Some(0.69),
        projected_input_tokens: Some(12000),
        projected_output_tokens: Some(4000),
        provider: Some("openai".to_string()),
        model: Some("gpt-5.6-sol".to_string()),
        ..Default::default()
    }
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn heartbeats_keep_a_thirty_minute_turn_alive_then_complete() {
    const SESSION_ID: &str = "sess-1287";
    const PROMPT_ID: u64 = 42;
    // A liveness *inactivity* window. The turn runs far longer than this in
    // total, proving the timeout is not a session-duration cap.
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // Heartbeats land every 2 minutes (a gap inside the 180s liveness
    // window) for 30 minutes total — an order of magnitude past the window,
    // proving the timeout is liveness, not a session-duration cap.
    let heartbeat_gap = Duration::from_secs(120);
    let heartbeats = 15; // 15 * 2 min = 30 minutes of virtual time.
    for i in 0..heartbeats {
        tokio::time::advance(heartbeat_gap).await;
        tx.send(heartbeat_frame(SESSION_ID, i))
            .expect("send heartbeat");
        // Let the drain task consume the frame and re-arm its timer before
        // the next advance, so we model genuine interleaving.
        tokio::task::yield_now().await;
    }

    // Total elapsed virtual time so far: 30 minutes — an order of magnitude
    // past the 180s window. With no heartbeats the timer would have fired
    // long ago. Now deliver the terminal response.
    tx.send(prompt_response_frame(PROMPT_ID))
        .expect("send terminal response");
    drop(tx);

    let turn = drain.await.expect("join drain");
    assert!(
        turn.completed,
        "a heartbeat-fed 30-minute turn must complete, not time out"
    );
    assert_eq!(
        turn.prompt_result,
        Some(json!({ "stopReason": "end_turn" })),
        "the terminal prompt result must be captured"
    );
}

/// A direct headless caller can add a wall-clock cap on top of liveness. That
/// cap must fire even while progress frames keep the inactivity timer healthy.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn wall_clock_deadline_bounds_active_heartbeat_turn() {
    const SESSION_ID: &str = "sess-wall";
    const PROMPT_ID: u64 = 44;
    let liveness = Duration::from_secs(180);
    let wall_clock = Duration::from_secs(300);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let wall_clock_deadline = tokio::time::Instant::now() + wall_clock;

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            Some(wall_clock_deadline),
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    for i in 0..2 {
        tokio::time::advance(Duration::from_secs(120)).await;
        tx.send(heartbeat_frame(SESSION_ID, i))
            .expect("send heartbeat");
        tokio::task::yield_now().await;
    }

    // Only 61 seconds have elapsed since the last heartbeat, so the 180s
    // inactivity timer is healthy. The independent 300s wall cap fires.
    tokio::time::advance(Duration::from_secs(61)).await;

    let turn = drain.await.expect("join drain");
    assert!(!turn.completed, "wall-clock expiry must not complete");
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("wall_clock_timeout")
    );
    assert!(
        turn.prompt_result.is_none(),
        "no terminal response landed before the wall deadline"
    );
}

/// The supervisor/cancel side of the contract: when heartbeats *stop* for the
/// full inactivity window, the loop breaks (does NOT complete) so the caller
/// can probe Harn / surface a stall rather than hang forever.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn heartbeat_loss_trips_the_inactivity_timeout() {
    const PROMPT_ID: u64 = 7;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    // Keep the sender alive across the gap so the channel does NOT close —
    // we are exercising the *timeout* arm, not the closed-stream arm.
    let _keepalive = tx.clone();

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // One early heartbeat, then silence past the window.
    tokio::time::advance(Duration::from_secs(10)).await;
    tx.send(heartbeat_frame("sess", 0)).expect("send heartbeat");
    tokio::task::yield_now().await;

    // Now go quiet for longer than the liveness window: the timer fires.
    tokio::time::advance(Duration::from_secs(200)).await;

    let turn = drain.await.expect("join drain");
    assert!(
        !turn.completed,
        "heartbeat loss past the window must trip the inactivity timeout, not complete"
    );
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout")
    );
    assert!(
        turn.prompt_result.is_none(),
        "no terminal response landed, so there is no prompt result"
    );
}

/// Regression for the engine.rs coupling bug (burin#headless-inactivity):
/// when the inactivity bound is STRICTLY below the wall budget, an early
/// frame followed by silence must trip the INACTIVITY timer at ~inactivity,
/// NOT the wall clock at ~wall. Before the fix the two bounds were collapsed
/// onto one value, so `remaining_wall <= prompt_turn_timeout` held from t=0
/// and every stall was mislabeled `wall_clock_timeout` — burning the full
/// budget instead of failing fast.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn inactivity_fires_before_wall_when_bounds_are_decoupled() {
    const PROMPT_ID: u64 = 71;
    // Eval-sized shape: inactivity strictly below the wall budget.
    let inactivity = Duration::from_secs(300);
    let wall_clock = Duration::from_secs(1200);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let started = tokio::time::Instant::now();
    let wall_clock_deadline = started + wall_clock;

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            inactivity,
            Some(wall_clock_deadline),
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // One early frame, then total silence (the frameless routing wedge).
    tokio::time::advance(Duration::from_secs(10)).await;
    tx.send(heartbeat_frame("sess", 0)).expect("send heartbeat");
    tokio::task::yield_now().await;

    // Advance just past the inactivity window (but far short of the wall):
    // 10s + 300s = 310s elapsed, vs a 1200s wall.
    tokio::time::advance(Duration::from_secs(300)).await;

    let turn = drain.await.expect("join drain");
    assert!(!turn.completed, "a frameless stall must not complete");
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout"),
        "the stall must be labeled inactivity, not wall_clock_timeout"
    );
    // It fired at ~inactivity (310s), nowhere near the 1200s wall.
    let elapsed = tokio::time::Instant::now().saturating_duration_since(started);
    assert!(
        elapsed < wall_clock,
        "must fire at ~inactivity ({elapsed:?}), well before the wall ({wall_clock:?})"
    );
}

/// Full two-phase contract — the no-frame case: the inactivity timer fires
/// and the bounded post-timeout drain hears nothing, so the turn is a
/// genuine loss of contact and is stamped `inactivity_timeout_no_response`
/// (which the runner maps to `agent_timeout` / timedOut, as today).
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn post_timeout_drain_with_no_frame_is_no_response() {
    const PROMPT_ID: u64 = 11;
    let liveness = Duration::from_secs(180);
    let grace = Duration::from_secs(3);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let (phase_two_tx, phase_two_rx) = tokio::sync::oneshot::channel::<()>();

    let drain = tokio::task::spawn(async move {
        drain_with_post_timeout(&mut rx, PROMPT_ID, liveness, grace, phase_two_tx).await
    });

    // One early heartbeat, then silence past the liveness window AND the
    // grace window — the engine truly went dark.
    tokio::time::advance(Duration::from_secs(10)).await;
    tx.send(heartbeat_frame("sess", 0)).expect("send heartbeat");
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(200)).await;
    phase_two_rx.await.expect("entered post-timeout drain");
    tokio::time::advance(grace + Duration::from_secs(1)).await;

    let turn = drain.await.expect("join drain");
    assert!(
        !turn.completed,
        "a true loss of contact must not be marked completed"
    );
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout_no_response"),
        "no terminal frame in the grace window is a genuine timeout"
    );
    assert!(turn.prompt_result.is_none());
    assert!(turn.budget_exhausted.is_none());
}

/// Full two-phase contract — the terminal-response case (the bug fix): a
/// slow-but-valid turn emits its terminal `session/prompt` response *after*
/// the inactivity timer fires but *within* the grace window. The driver must
/// capture it, populate `prompt_result`, mark the turn completed, and stamp
/// `inactivity_timeout_with_terminal_status` — NOT discard it as a timeout.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn post_timeout_drain_captures_terminal_response() {
    const PROMPT_ID: u64 = 13;
    let liveness = Duration::from_secs(180);
    let grace = Duration::from_secs(3);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let (phase_two_tx, phase_two_rx) = tokio::sync::oneshot::channel::<()>();

    let drain = tokio::task::spawn(async move {
        drain_with_post_timeout(&mut rx, PROMPT_ID, liveness, grace, phase_two_tx).await
    });

    // The turn streams nothing for the whole liveness window (a dense local
    // model chewing on a single long LLM call), tripping the timer...
    tokio::time::advance(Duration::from_secs(200)).await;
    // ...wait until the driver is parked in the bounded post-timeout drain...
    phase_two_rx.await.expect("entered post-timeout drain");
    // ...then flush the terminal response 1s into the grace window.
    tokio::time::advance(Duration::from_secs(1)).await;
    tx.send(prompt_response_frame(PROMPT_ID))
        .expect("send terminal response");
    tokio::task::yield_now().await;

    let turn = drain.await.expect("join drain");
    assert!(
        turn.completed,
        "a terminal response in the grace window means the turn completed"
    );
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout_with_terminal_status"),
        "the boundary capture must be distinguished from an in-window completion"
    );
    assert_eq!(
        turn.prompt_result,
        Some(json!({ "stopReason": "end_turn" })),
        "the terminal prompt result must be captured, not dropped"
    );
    assert!(turn.budget_exhausted.is_none());
}

/// Full two-phase contract — the budget-exhausted case: a hard ceiling fires
/// at the timeout boundary. The driver captures it as a real terminal
/// status (not a timeout) so the runner scores it as `budget_exhausted`.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn post_timeout_drain_captures_budget_exhausted() {
    const PROMPT_ID: u64 = 17;
    let liveness = Duration::from_secs(180);
    let grace = Duration::from_secs(3);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let (phase_two_tx, phase_two_rx) = tokio::sync::oneshot::channel::<()>();

    let drain = tokio::task::spawn(async move {
        drain_with_post_timeout(&mut rx, PROMPT_ID, liveness, grace, phase_two_tx).await
    });

    tokio::time::advance(Duration::from_secs(200)).await;
    phase_two_rx.await.expect("entered post-timeout drain");
    tokio::time::advance(Duration::from_secs(1)).await;
    tx.send(budget_exhausted_frame("sess", "llm_cost_usd", 1.05))
        .expect("send budget event");
    tokio::task::yield_now().await;

    let turn = drain.await.expect("join drain");
    // A turn cut at a ceiling did not finish. `completed` has exactly one live
    // consumer that a budget stop reaches — the single-shot helper at
    // `subcommands/engine.rs:549` — because `outcome.rs` returns on
    // `budget_exhausted` before it ever reads the flag. Reporting a cut as
    // completed is what let `max_iterations` read as a clean finish.
    assert!(
        !turn.completed,
        "a budget-exhausted turn was cut, not completed"
    );
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout_with_terminal_status")
    );
    assert_eq!(
        turn.budget_exhausted,
        Some(openai_budget_status(1.05)),
        "the budget dimension + final spend must be captured"
    );
    assert!(
        turn.prompt_result.is_none(),
        "a budget event is not a session/prompt response"
    );
}

/// A live `budget_exhausted` event is a typed terminal result, just like one
/// captured at the inactivity boundary.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn in_loop_budget_exhausted_preserves_typed_terminal_status() {
    const PROMPT_ID: u64 = 19;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
    });

    tx.send(budget_exhausted_frame("sess", "llm_cost_usd", 0.5))
        .expect("send budget event");
    drop(tx);

    let turn = drain
        .await
        .expect("join drain")
        .expect("budget exhaustion is a settled turn");
    assert!(!turn.completed, "a ceiling stop did not finish the turn");
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("budget_exhausted_llm_cost_usd"),
        "the seal names which budget ran out"
    );
    assert_eq!(turn.budget_exhausted, Some(openai_budget_status(0.5)));
    assert!(turn.prompt_result.is_none());
}

/// A `dispatch`/`sub_agent` child running out of its OWN iteration budget
/// emits `budget_exhausted` on the global agent-event stream under the
/// CHILD's `sub_agent_session_` namespace. That child failure is contained
/// by the parent tool call (`agent_fanout`) and must NOT tear down the
/// parent turn while its `dispatch` is still fanning out — only the
/// top-level session's exhaustion is terminal. Regression: the headless
/// driver used to abort the whole run on the first nested child to hit its
/// cap.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn nested_child_budget_exhaustion_does_not_terminate_the_parent_turn() {
    const PROMPT_ID: u64 = 23;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
    });

    // Two children (under the `sub_agent_session_` namespace) exhaust their
    // own iteration budgets — both must be ignored by the parent turn.
    tx.send(budget_exhausted_frame(
        "sub_agent_session_child-A",
        "max_iterations",
        0.01,
    ))
    .expect("send child budget event");
    tx.send(budget_exhausted_frame(
        "sub_agent_session_child-B",
        "max_iterations",
        0.02,
    ))
    .expect("send child budget event");
    // The top-level agent (bare session id, no child namespace) then
    // exhausts — THIS is the terminal status.
    tx.send(budget_exhausted_frame("top-agent", "llm_cost_usd", 1.5))
        .expect("send top budget event");
    drop(tx);

    let turn = drain
        .await
        .expect("join drain")
        .expect("top-level budget exhaustion must settle the turn");
    let status = turn
        .budget_exhausted
        .expect("top-level budget exhaustion must stay typed");
    // It must be the top-level exhaustion (cost 1.5), proving the two child
    // events (0.01/0.02) were skipped rather than captured as terminal.
    assert_eq!(status.kind.as_deref(), Some("llm_cost_usd"));
    assert_eq!(status.cost_usd, Some(1.5));
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn tool_lifecycle_events_are_recorded_without_double_counting_calls() {
    const SESSION_ID: &str = "sess-tools";
    const PROMPT_ID: u64 = 9;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    tx.send(tool_call_frame_with_raw_input(
        SESSION_ID,
        "look-1",
        "stop_burin_harness",
        Some(json!({ "reason": "scenario solved" })),
    ))
    .expect("send tool call");
    tx.send(tool_call_update_frame(
        SESSION_ID,
        "look-1",
        Some("stop_burin_harness"),
        "in_progress",
    ))
    .expect("send in-progress update");
    tx.send(tool_call_update_frame_with_raw_payloads(
        SESSION_ID,
        "look-1",
        None,
        "completed",
        Some(json!({ "reason": "scenario solved" })),
        Some(json!({ "stopped": true })),
    ))
    .expect("send completed update");
    tx.send(prompt_response_frame(PROMPT_ID))
        .expect("send terminal response");
    drop(tx);

    let turn = drain.await.expect("join drain");
    assert_eq!(
        turn.tool_calls,
        vec!["stop_burin_harness".to_string()],
        "one logical tool call is counted once across lifecycle updates"
    );
    assert_eq!(
        turn.tool_call_events,
        vec![
            ToolCallEvent {
                tool_call_id: "look-1".to_string(),
                tool_name: "stop_burin_harness".to_string(),
                status: "pending".to_string(),
                event: "tool_call".to_string(),
                assistant_message_index: 0,
                raw_input: Some(json!({ "reason": "scenario solved" })),
                raw_output: None,
                error_category: None,
                mutation_status: None,
            },
            ToolCallEvent {
                tool_call_id: "look-1".to_string(),
                tool_name: "stop_burin_harness".to_string(),
                status: "in_progress".to_string(),
                event: "tool_call_update".to_string(),
                assistant_message_index: 0,
                raw_input: None,
                raw_output: None,
                error_category: None,
                mutation_status: None,
            },
            ToolCallEvent {
                tool_call_id: "look-1".to_string(),
                tool_name: "stop_burin_harness".to_string(),
                status: "completed".to_string(),
                event: "tool_call_update".to_string(),
                assistant_message_index: 0,
                raw_input: Some(json!({ "reason": "scenario solved" })),
                raw_output: Some(json!({ "stopped": true })),
                error_category: None,
                mutation_status: None,
            },
        ],
        "the structured lifecycle trace preserves statuses in order"
    );
    assert_eq!(
        turn.tool_call_events[0].to_value(),
        json!({
            "tool_call_id": "look-1",
            "tool_name": "stop_burin_harness",
            "status": "pending",
            "event": "tool_call",
            "raw_input": { "reason": "scenario solved" },
        }),
        "raw input is included in headless JSON when present"
    );
    assert_eq!(
        turn.tool_call_events[1].to_value(),
        json!({
            "tool_call_id": "look-1",
            "tool_name": "stop_burin_harness",
            "status": "in_progress",
            "event": "tool_call_update",
        }),
        "raw fields are omitted from headless JSON when absent"
    );
    assert_eq!(
        turn.tool_call_events[2].to_value(),
        json!({
            "tool_call_id": "look-1",
            "tool_name": "stop_burin_harness",
            "status": "completed",
            "event": "tool_call_update",
            "raw_input": { "reason": "scenario solved" },
            "raw_output": { "stopped": true },
        }),
        "raw input and output are preserved for completed tool updates"
    );
}

/// burin#2244: the engine announces a streaming tool call under
/// `tool-call_<hex>` and then runs the executed lifecycle under the bare
/// provider id `call_<hex>` — the SAME call under two id spellings. The
/// `tool_calls` rollup must count it once; `tool_call_events` keeps a
/// normalized lifecycle view that preserves both wire spellings while
/// coalescing duplicate starts.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn dual_id_spellings_of_one_call_are_counted_once() {
    const SESSION_ID: &str = "sess-dual-ids";
    const PROMPT_ID: u64 = 11;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // Streaming announcement spelling (provider transport).
    tx.send(tool_call_frame(SESSION_ID, "tool-call_a1b2", "edit"))
        .expect("send announcement");
    // Executed lifecycle spelling (bare provider id, same hex).
    tx.send(tool_call_frame(SESSION_ID, "call_a1b2", "edit"))
        .expect("send executed pending");
    tx.send(tool_call_update_frame(
        SESSION_ID,
        "call_a1b2",
        None,
        "completed",
    ))
    .expect("send executed completed");
    // A genuinely distinct call still counts separately.
    tx.send(tool_call_frame(SESSION_ID, "call_ffee", "look"))
        .expect("send second call");
    tx.send(prompt_response_frame(PROMPT_ID))
        .expect("send terminal response");
    drop(tx);

    let turn = drain.await.expect("join drain");
    assert_eq!(
        turn.tool_calls,
        vec!["edit".to_string(), "look".to_string()],
        "one executed call under two id spellings is counted once"
    );
    let raw_ids: Vec<&str> = turn
        .tool_call_events
        .iter()
        .map(|event| event.tool_call_id.as_str())
        .collect();
    assert_eq!(
        raw_ids,
        vec!["tool-call_a1b2", "call_a1b2", "call_ffee"],
        "the normalized tool event log preserves both wire spellings once"
    );
}

#[test]
fn call_progress_visibility_controls_headless_text_and_ttft() {
    const SESSION_ID: &str = "sess-progress-visible";
    const PROMPT_ID: u64 = 31;
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);
    let turn_start = tokio::time::Instant::now();

    let hidden = call_progress_frame(
        SESSION_ID,
        json!({
            "visible_delta": "{\"verdict\":\"done\",\"reasoning\":\"internal\"}",
            "user_visible": false
        }),
    );
    drained
        .handle_frame(&hidden, PROMPT_ID, Some(turn_start), &mut pump)
        .expect("hidden frame");
    assert!(drained.assistant_text.is_empty());
    assert!(drained.ttft_ms.is_none());

    let visible = call_progress_frame(
        SESSION_ID,
        json!({
            "_meta": {
                "harn": {
                    "visible_delta": "look({ file: \"Package.swift\" })"
                }
            }
        }),
    );
    drained
        .handle_frame(&visible, PROMPT_ID, Some(turn_start), &mut pump)
        .expect("visible frame");
    drained.flush_assistant_message();

    assert_eq!(drained.assistant_text, "look({ file: \"Package.swift\" })");
    assert_eq!(
        drained.assistant_messages,
        vec!["look({ file: \"Package.swift\" })".to_string()]
    );
    assert!(drained.ttft_ms.is_some());
}

#[test]
fn stance_transition_frames_are_captured_for_headless_json() {
    const SESSION_ID: &str = "sess-stance";
    const PROMPT_ID: u64 = 33;
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);

    let frame = stance_transition_frame(
        SESSION_ID,
        "armed",
        "request_write_access",
        &["look", "run"],
        "Task classified as read-only.",
    );
    drained
        .handle_frame(&frame, PROMPT_ID, None, &mut pump)
        .expect("stance frame");

    assert_eq!(
        drained.stance_transitions,
        vec![StanceTransitionEvent {
            phase: "armed".to_string(),
            escape_tool: "request_write_access".to_string(),
            allowed_tools: vec!["look".to_string(), "run".to_string()],
            justification: None,
            consent: None,
            reason: Some("Task classified as read-only.".to_string()),
        }]
    );
    assert_eq!(
        drained.stance_transitions[0].to_value(),
        json!({
            "phase": "armed",
            "escape_tool": "request_write_access",
            "allowed_tools": ["look", "run"],
            "reason": "Task classified as read-only.",
        })
    );
}

#[test]
fn skill_lifecycle_frames_are_captured_for_headless_json() {
    const SESSION_ID: &str = "sess-skill";
    const PROMPT_ID: u64 = 34;
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);

    drained
        .handle_frame(
            &skill_activated_frame(SESSION_ID, "zsh-scripting", 2, "Detected zsh"),
            PROMPT_ID,
            None,
            &mut pump,
        )
        .expect("skill activation");
    drained
        .handle_frame(
            &skill_scope_tools_frame(SESSION_ID, "zsh-scripting", &["run", "edit"]),
            PROMPT_ID,
            None,
            &mut pump,
        )
        .expect("skill scope");

    assert_eq!(drained.skill_states.len(), 1);
    assert_eq!(drained.skill_states[0].name, "zsh-scripting");
    assert!(drained.skill_states[0].loaded);
    assert_eq!(drained.skill_states[0].state(), "loaded");
    assert_eq!(drained.skill_states[0].iteration, Some(2));
    assert_eq!(drained.skill_states[0].allowed_tools, ["run", "edit"]);
    assert_eq!(
        drained.skill_states[0].to_snake_value(),
        json!({
            "name": "zsh-scripting",
            "state": "loaded",
            "eligible": true,
            "shown": false,
            "omitted": false,
            "loaded": true,
            "reason": "Detected zsh",
            "allowed_tools": ["run", "edit"],
            "iteration": 2,
        })
    );
}

#[test]
fn skill_state_checkpoint_is_captured_for_headless_json() {
    const SESSION_ID: &str = "sess-skill-state";
    const PROMPT_ID: u64 = 35;
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);

    drained
        .handle_frame(
            &skill_state_checkpoint_frame(
                SESSION_ID,
                json!([
                    {
                        "name": "zsh-scripting",
                        "state": "shown",
                        "eligible": true,
                        "shown": true,
                        "omitted": false,
                        "loaded": false,
                        "reason": "Detected zsh"
                    },
                    {
                        "name": "python-scripting",
                        "state": "omitted",
                        "eligible": true,
                        "shown": false,
                        "omitted": true,
                        "loaded": false,
                        "omission_reason": "over card budget"
                    }
                ]),
            ),
            PROMPT_ID,
            None,
            &mut pump,
        )
        .expect("skill checkpoint");
    drained
        .handle_frame(
            &skill_activated_frame(SESSION_ID, "zsh-scripting", 2, "load_skill returned body"),
            PROMPT_ID,
            None,
            &mut pump,
        )
        .expect("skill activation");

    assert_eq!(drained.skill_states.len(), 2);
    let zsh = drained
        .skill_states
        .iter()
        .find(|state| state.name == "zsh-scripting")
        .expect("zsh");
    assert!(zsh.shown);
    assert!(zsh.loaded);
    assert_eq!(zsh.reason.as_deref(), Some("Detected zsh"));
    assert_eq!(zsh.iteration, Some(2));

    let python = drained
        .skill_states
        .iter()
        .find(|state| state.name == "python-scripting")
        .expect("python");
    assert_eq!(python.state(), "omitted");
    assert_eq!(python.omission_reason.as_deref(), Some("over card budget"));
}

#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn tool_first_turn_records_ttft_before_visible_text() {
    const SESSION_ID: &str = "sess-tool-first-ttft";
    const PROMPT_ID: u64 = 32;
    let mut drained = DrainedPromptTurn::default();
    let mut pump = |_, _: &str, _: &Value| Ok(None);
    let turn_start = tokio::time::Instant::now();

    tokio::time::advance(Duration::from_millis(175)).await;
    let tool = tool_call_frame(SESSION_ID, "look-1", "look");
    drained
        .handle_frame(&tool, PROMPT_ID, Some(turn_start), &mut pump)
        .expect("tool frame");

    assert_eq!(drained.assistant_text, "");
    assert_eq!(
        drained.ttft_ms,
        Some(175),
        "a dispatchable tool call is model output for coding-agent latency"
    );

    tokio::time::advance(Duration::from_millis(500)).await;
    let chunk = assistant_chunk_frame(SESSION_ID, "done");
    drained
        .handle_frame(&chunk, PROMPT_ID, Some(turn_start), &mut pump)
        .expect("chunk frame");

    assert_eq!(
        drained.ttft_ms,
        Some(175),
        "later visible text must not overwrite first-action latency"
    );
}

/// The usage rollup is sourced from the run's own `iteration_end` events:
/// `llm_call_count` counts the iterations, token/cache totals sum the per-call
/// events, cost uses the latest cumulative high-water mark, and TTFT is
/// recorded on the first visible chunk or dispatchable tool call.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn usage_rollup_counts_iterations_and_records_ttft() {
    const SESSION_ID: &str = "sess-usage";
    const PROMPT_ID: u64 = 21;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let turn_start = tokio::time::Instant::now();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            Some(turn_start),
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // First visible content lands 250ms into the turn -> TTFT = 250ms.
    tokio::time::advance(Duration::from_millis(250)).await;
    tx.send(assistant_chunk_frame(SESSION_ID, "thinking..."))
        .expect("send chunk");
    tokio::task::yield_now().await;
    // Two iterations, each reporting Harn's cumulative run ledger.
    tx.send(iteration_end_event_frame(
        SESSION_ID, 1, 0.01, 400, 60, 10, 5,
    ))
    .expect("send iter 1");
    tx.send(iteration_end_event_frame(
        SESSION_ID, 2, 0.03, 1300, 190, 34, 14,
    ))
    .expect("send iter 2");
    // A later chunk must NOT overwrite the already-recorded TTFT.
    tokio::time::advance(Duration::from_millis(500)).await;
    tx.send(assistant_chunk_frame(SESSION_ID, " done"))
        .expect("send chunk 2");
    tx.send(prompt_response_frame(PROMPT_ID))
        .expect("send terminal");
    drop(tx);

    let turn = drain.await.expect("join drain");
    assert_eq!(turn.llm_call_count, 2, "one count per iteration_end event");
    assert_eq!(
        turn.usage_totals,
        priced_totals(1300, 190, 34, 14, 0.03),
        "the totals are the last ledger's, never a host-side sum"
    );
    assert_eq!(
        turn.ttft_ms,
        Some(250),
        "TTFT is the first-content elapsed, not re-stamped by later content"
    );
}

/// A post-classification wedge: the loop opens an iteration (the pre-flight
/// classification provider call), emits no visible content, then stalls with
/// no `iteration_end` and no terminal response. The rollup MUST report
/// `iteration_attempts >= 1` so the wedge is visible, while `llm_calls`
/// stays 0 (no iteration completed) — the bug this guards against reported
/// `llm_calls: 0` and masked the wedge as a no-op.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn iteration_start_without_end_reports_attempt_with_zero_llm_calls() {
    const SESSION_ID: &str = "sess-wedge";
    const PROMPT_ID: u64 = 31;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // The loop opens its first iteration (classification call) and then
    // wedges: no `iteration_end`, no visible content, no terminal response.
    tx.send(iteration_start_event_frame(SESSION_ID, 0))
        .expect("send iteration_start");
    tokio::task::yield_now().await;
    // Advance past the inactivity window so the drain's `recv` timeout fires
    // on the wedge. Hold `tx` open across the join so the drain returns on
    // the timeout, not on a closed channel.
    tokio::time::advance(liveness + Duration::from_secs(1)).await;

    let turn = drain.await.expect("join drain");
    drop(tx);
    assert_eq!(
        turn.iteration_attempts, 1,
        "iteration_start is an attempt witness even when no iteration_end follows"
    );
    assert_eq!(
        turn.llm_call_count, 0,
        "no iteration completed, so the strict llm_calls count stays 0"
    );
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout"),
        "the wedge surfaces as a timeout, not a clean completion"
    );

    // The serialized rollup carries the same distinction the eval consumes.
    let value = agent_turn_to_value(
        &AgentTurn {
            iteration_attempts: turn.iteration_attempts,
            llm_call_count: turn.llm_call_count,
            ..Default::default()
        },
        "task",
    );
    assert_eq!(value["usage"]["iteration_attempts"], json!(1));
    assert_eq!(value["usage"]["llm_calls"], json!(0));
}

/// A healthy turn: every iteration opens (`iteration_start`) AND closes
/// (`iteration_end`), so `llm_calls == iteration_attempts`. This guards
/// against double-counting — the two counters track distinct lifecycle
/// events and must agree exactly when no iteration is dropped.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn healthy_turn_has_equal_llm_calls_and_iteration_attempts() {
    const SESSION_ID: &str = "sess-healthy";
    const PROMPT_ID: u64 = 41;
    let liveness = Duration::from_secs(180);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            liveness,
            None,
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // Four full iterations, each a start paired with an end.
    for iteration in 0..4u64 {
        tx.send(iteration_start_event_frame(SESSION_ID, iteration))
            .expect("send iteration_start");
        tx.send(iteration_end_event_frame(
            SESSION_ID,
            iteration + 1,
            0.0,
            0,
            0,
            0,
            0,
        ))
        .expect("send iteration_end");
    }
    tx.send(prompt_response_frame(PROMPT_ID))
        .expect("send terminal");
    drop(tx);

    let turn = drain.await.expect("join drain");
    assert_eq!(turn.llm_call_count, 4, "one llm_call per iteration_end");
    assert_eq!(
        turn.iteration_attempts, 4,
        "one attempt per iteration_start"
    );
    assert_eq!(
        turn.llm_call_count, turn.iteration_attempts,
        "a healthy turn never double-counts: ends == starts"
    );
}

/// The serialized headless envelope exposes a `usage` object with the
/// per-run rollup keys the eval harness consumes (no `events.sqlite` read).
#[test]
fn usage_object_is_serialized_into_the_envelope() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        session_id: "sess-1".to_string(),
        usage_totals: priced_totals(1200, 300, 64, 16, 0.0421),
        llm_call_count: 4,
        iteration_attempts: 4,
        provider_attempts: Some(ProviderAttempts {
            total: 6,
            retries: 2,
            rate_limited: 1,
            empty_completion: 0,
            other: 1,
        }),
        wall_clock_ms: 7321,
        ttft_ms: Some(512),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let usage = &value["usage"];
    assert_eq!(usage["input_tokens"], json!(1200));
    assert_eq!(usage["output_tokens"], json!(300));
    assert_eq!(usage["cache_read_tokens"], json!(64));
    assert_eq!(usage["cache_write_tokens"], json!(16));
    assert_eq!(usage["cost_usd"], json!(0.0421));
    assert_eq!(usage["known_cost_usd"], json!(0.0421));
    assert_eq!(usage["llm_calls"], json!(4));
    assert_eq!(usage["llm_call_attempts"], json!(6));
    assert_eq!(usage["iteration_attempts"], json!(4));
    assert_eq!(usage["provider_attempts"]["total"], json!(6));
    assert_eq!(usage["provider_attempts"]["retries"], json!(2));
    assert_eq!(usage["provider_attempts"]["rate_limited"], json!(1));
    assert_eq!(usage["provider_attempts"]["empty_completion"], json!(0));
    assert_eq!(usage["provider_attempts"]["other"], json!(1));
    assert_eq!(usage["wall_clock_ms"], json!(7321));
    assert_eq!(usage["ttft_ms"], json!(512));

    // An unpriced call leaves a floor: null total, the priced part kept apart.
    let mut floored = turn;
    floored.usage_totals.cost_is_floor = true;
    let floored = agent_turn_to_value(&floored, "task");
    assert!(floored["usage"]["cost_usd"].is_null(), "{floored}");
    assert_eq!(floored["usage"]["known_cost_usd"], json!(0.0421));
}

#[test]
fn authority_receipt_is_present_only_for_prepared_turns() {
    let plain = agent_turn_to_value(&AgentTurn::default(), "task");
    assert!(plain.get("authority_receipt").is_none());
    assert!(plain.get("authority_receipt_path").is_none());

    let turn = AgentTurn {
        authority_receipt: Some(json!({
            "schema": "harn.run_authority.v1",
            "stage": "terminal",
            "status": "completed",
            "used": [],
            "unused": [],
        })),
        authority_receipt_path: Some(".burin/run-authority/demo.ndjson".to_string()),
        ..Default::default()
    };
    let prepared = agent_turn_to_value(&turn, "task");
    assert_eq!(
        prepared["authority_receipt"]["schema"],
        json!("harn.run_authority.v1")
    );
    assert_eq!(
        prepared["authority_receipt_path"],
        json!(".burin/run-authority/demo.ndjson")
    );
}

#[test]
fn retry_checkpoints_reproduce_the_issue_5847_provider_request_total() {
    let mut acc = TurnAccumulator::default();
    for iteration in 0..96 {
        acc.apply_frame(
            &json!({
                "jsonrpc": "2.0",
                "method": "_harn/agentEvent",
                "params": {
                    "sessionId": "issue-5847",
                    "kind": "iteration_start",
                    "iteration": iteration
                }
            })
            .to_string(),
            None,
        );
        if iteration < 50 {
            let (rate_limited, empty_completion) = if iteration < 47 { (1, 0) } else { (0, 1) };
            acc.apply_frame(
                &json!({
                    "jsonrpc": "2.0",
                    "method": "_harn/agentEvent",
                    "params": {
                        "sessionId": "issue-5847",
                        "kind": "typed_checkpoint",
                        "checkpoint": {
                            "schema": PROVIDER_ATTEMPTS_CHECKPOINT_SCHEMA,
                            "provider_attempts": {
                                "total": 2,
                                "rate_limited": rate_limited,
                                "empty_completion": empty_completion,
                                "other": 0
                            }
                        }
                    }
                })
                .to_string(),
                None,
            );
        }
        acc.apply_frame(
            &json!({
                "jsonrpc": "2.0",
                "method": "_harn/agentEvent",
                "params": {
                    "sessionId": "issue-5847",
                    "kind": "iteration_end",
                    "iteration": iteration,
                    "costUsd": 0.0,
                    "inputTokens": 0,
                    "outputTokens": 0
                }
            })
            .to_string(),
            None,
        );
    }

    let turn = AgentTurn {
        completed: true,
        session_id: "issue-5847".to_string(),
        llm_call_count: acc.llm_call_count,
        iteration_attempts: acc.iteration_attempts,
        provider_attempts: acc.provider_attempts(),
        ..Default::default()
    };
    let usage = agent_turn_to_value(&turn, "task")["usage"].clone();
    assert_eq!(usage["llm_calls"], json!(96));
    assert_eq!(usage["llm_call_attempts"], json!(146));
    assert_eq!(usage["iteration_attempts"], json!(96));
    assert_eq!(usage["provider_attempts"]["total"], json!(146));
    assert_eq!(usage["provider_attempts"]["retries"], json!(50));
    assert_eq!(usage["provider_attempts"]["rate_limited"], json!(47));
    assert_eq!(usage["provider_attempts"]["empty_completion"], json!(3));
    assert_eq!(acc.usage_checkpoints.last().unwrap().llm_call_attempts, 146);
}

#[test]
fn clean_usage_keeps_the_sparse_provider_attempts_shape() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        llm_call_count: 2,
        iteration_attempts: 2,
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let usage = value["usage"].as_object().expect("usage object");
    assert_eq!(usage["llm_call_attempts"], json!(2));
    assert!(
        !usage.contains_key("provider_attempts"),
        "Harn omits the detailed block when no provider request retried"
    );
}

#[test]
fn envelope_surfaces_stance_transitions() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        stance_transitions: vec![StanceTransitionEvent {
            phase: "write_access_granted".to_string(),
            escape_tool: "request_write_access".to_string(),
            allowed_tools: vec!["look".to_string(), "run".to_string(), "edit".to_string()],
            justification: Some("Need to patch the failing test.".to_string()),
            consent: Some("granted".to_string()),
            reason: None,
        }],
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(
        value["stance_transitions"],
        json!([
            {
                "phase": "write_access_granted",
                "escape_tool": "request_write_access",
                "allowed_tools": ["look", "run", "edit"],
                "justification": "Need to patch the failing test.",
                "consent": "granted",
            }
        ])
    );
}

#[test]
fn envelope_surfaces_pipeline_logs_and_retention_loss() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        pipeline_logs: vec![PipelineLogEvent {
            level: "warn".to_string(),
            message: "context store unavailable".to_string(),
            fields: Some(json!({"scope": "user"})),
        }],
        pipeline_logs_dropped: 2,
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(
        value["logs"],
        json!([{
            "level": "warn",
            "message": "context store unavailable",
            "fields": {"scope": "user"},
        }])
    );
    assert_eq!(value["logs_dropped"], json!(2));
}

#[test]
fn envelope_surfaces_skill_states() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        skill_states: vec![SkillStateSnapshot {
            name: "zsh-scripting".to_string(),
            eligible: true,
            shown: true,
            omitted: false,
            loaded: true,
            reason: Some("Detected zsh".to_string()),
            omission_reason: None,
            allowed_tools: vec!["run".to_string()],
            iteration: Some(1),
        }],
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(
        value["skill_states"],
        json!([
            {
                "name": "zsh-scripting",
                "state": "loaded",
                "eligible": true,
                "shown": true,
                "omitted": false,
                "loaded": true,
                "reason": "Detected zsh",
                "allowed_tools": ["run"],
                "iteration": 1,
            }
        ])
    );
}

/// The `--print-json` envelope carries the escalation receipt verbatim when
/// the ladder fired this turn, so the portal/meter can ingest the cost-saved
/// telemetry. The full receipt blob (cost + turns_before_escalation) round-
/// trips unchanged.
#[test]
fn envelope_surfaces_escalation_receipt_when_present() {
    let receipt = json!({
        "schema": "burin.escalation_receipt.v1",
        "trigger_reason": "forced_stop_over_unverified_write",
        "turns_before_escalation": 5,
        "to_model": { "provider": "anthropic", "model": "claude-opus-4-8", "tier": "frontier" },
        "cost": {
            "actual_cost_usd": 0.04,
            "estimated_cost_if_all_frontier_usd": 0.71,
            "dollars_saved_usd": 0.67,
            "source": "catalog_or_fixture_counterfactual",
        },
    });
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        escalation_receipt: Some(receipt.clone()),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["escalation_receipt"], receipt);
    assert_eq!(
        value["escalation_receipt"]["cost"]["dollars_saved_usd"],
        json!(0.67)
    );
    assert_eq!(
        value["escalation_receipt"]["turns_before_escalation"],
        json!(5)
    );
}

/// The common, moat-proving case: the run stayed on the cheap tier, so the
/// envelope reports `escalation_receipt: null` (never a missing key).
#[test]
fn envelope_escalation_receipt_is_null_when_no_escalation() {
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["escalation_receipt"], Value::Null);
    assert!(value
        .as_object()
        .unwrap()
        .contains_key("escalation_receipt"));
}

/// When no visible content ever lands, TTFT is null but the rest of the
/// rollup is still present (zero/absent values, never a missing key).
#[test]
fn usage_object_handles_absent_ttft() {
    let turn = AgentTurn::default();
    let value = agent_turn_to_value(&turn, "task");
    let usage = &value["usage"];
    assert_eq!(usage["ttft_ms"], Value::Null);
    assert_eq!(usage["llm_calls"], json!(0));
    assert_eq!(usage["llm_call_attempts"], json!(0));
    assert_eq!(usage["iteration_attempts"], json!(0));
    assert_eq!(usage["wall_clock_ms"], json!(0));
    assert_eq!(usage["cost_usd"], json!(0.0));
}

#[test]
fn usage_object_counts_visible_output_as_attempt_without_completed_iteration() {
    let turn = AgentTurn {
        completed: false,
        assistant_text: "I will inspect the repo.".to_string(),
        session_id: "sess-timeout".to_string(),
        tool_call_events: vec![ToolCallEvent {
            tool_call_id: "call-1".to_string(),
            tool_name: "search".to_string(),
            status: "pending".to_string(),
            event: "tool_call".to_string(),
            assistant_message_index: 0,
            raw_input: Some(json!({ "query": "local-qwen3.6" })),
            raw_output: None,
            error_category: None,
            mutation_status: None,
        }],
        llm_call_count: 0,
        wall_clock_ms: 240_000,
        ttft_ms: Some(221_000),
        incomplete_reason: Some("wall_clock_timeout".to_string()),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    let usage = &value["usage"];
    assert_eq!(
        usage["llm_calls"],
        json!(0),
        "completed iteration count stays strict"
    );
    assert_eq!(
        usage["llm_call_attempts"],
        json!(1),
        "visible model output is a lower-bound provider-call attempt"
    );
}

#[test]
fn every_headless_agent_session_allows_harn_internal_state() {
    let config = headless_agent_bring_up_config(Default::default(), None);
    assert_eq!(config.set_mode.as_deref(), Some("code"));
}

// `assistant_text_for_turn` / `assistant_messages_for_turn` resolution is
// unit-tested at their new home in
// `burin_tui_session_core::final_reply` (the single source of truth both the
// headless driver and the interactive TUI consume). The `agent_turn_to_value`
// golden net below still exercises them end-to-end through the driver.

// ---------------------------------------------------------------------
// Byte-identical `agent_turn_to_value` golden regression net (burin#3754).
//
// The keystone `TurnAccumulator` extraction (moving the per-frame turn
// reduction into `burin-tui-session-core`) is behaviour-preserving. These
// goldens are the HARD GATE proving it: representative synthetic turns are
// drained through the SAME two-phase driver reduction, serialized through
// the UNCHANGED `agent_turn_to_value` presenter, and diffed byte-for-byte
// against committed fixtures. Any drift is either a real regression to fix
// or (for the intended §B tool-id unification, already correct in this
// headless surface) a documented, justified change.
//
// Determinism: reduction-driven cases pass `turn_start = None` (so `ttft_ms`
// stays `None`) and fix `wall_clock_ms = 0`; the driver-measured wall/TTFT
// are the only non-deterministic envelope fields and are covered separately
// by presenter-constructed cases with fixed values. Regenerate with
// `BURIN_UPDATE_GOLDEN=1 cargo test -p burin-tui-headless turn_accumulator_golden`.
// ---------------------------------------------------------------------
