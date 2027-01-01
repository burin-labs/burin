//! What a quiet frame stream means while a tool call is still outstanding.
//!
//! Split out of `engine_driver_tests.rs` to keep that file under the Rust
//! file-length cap. The suite keeps the agent and non-agent positive cases
//! beside their wall-clock and settled-call negative controls.

use super::*;
use tokio::sync::mpsc;

/// A model stream can die while the channel stays busy. Frames that carry no
/// work arrive every ten seconds here, and the turn still ends at its limit.
/// Before, each one restarted the limit and the turn ran on.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn frames_that_carry_no_work_do_not_restart_the_inactivity_limit() {
    let idle_updates = [
        json!({ "sessionUpdate": "keep_alive" }),
        json!({ "sessionUpdate": "call_progress", "content": { "delta": "", "visible_delta": "" } }),
        json!({ "sessionUpdate": "agent_message_chunk", "content": { "type": "text", "text": "" } }),
        json!({
            "sessionUpdate": "inference_speed",
            "_meta": { "harn": {
                "callId": "call-1", "provider": "local", "model": "stub", "phase": "streaming",
                "isFinal": false, "elapsedMs": 10, "outputTokens": 0, "tokenSource": "estimated",
            } },
        }),
    ];
    for update in idle_updates {
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        let limit = Duration::from_secs(60);
        let started = tokio::time::Instant::now();
        let drain = tokio::task::spawn(async move {
            let turn =
                drain_prompt_turn_uncontrolled(&mut rx, 4720, limit, None, None, |_, _, _| Ok(()))
                    .await
                    .expect("drain");
            (turn, started.elapsed())
        });
        // A real step at ten seconds, then only idle frames.
        tokio::time::sleep(Duration::from_secs(10)).await;
        tx.send(heartbeat_frame("sess-4720", 1)).expect("send step");
        for _ in 0..20 {
            tokio::time::sleep(Duration::from_secs(10)).await;
            let _ = tx.send(session_update_frame("sess-4720", update.clone()));
        }
        drop(tx);
        let (turn, elapsed) = drain.await.expect("join drain");
        assert_eq!(
            turn.incomplete_reason.as_deref(),
            Some("inactivity_timeout"),
            "{update}"
        );
        assert!(elapsed < Duration::from_secs(75), "{update}: {elapsed:?}");
    }
}

fn speed_sample(provider: &str, phase: &str, output_tokens: u64) -> String {
    session_update_frame(
        "sess-local",
        json!({
            "sessionUpdate": "inference_speed",
            "_meta": { "harn": {
                "callId": "call-1", "provider": provider, "model": "stub", "phase": phase,
                "isFinal": false, "elapsedMs": 10, "outputTokens": output_tokens,
                "tokenSource": "estimated",
            } },
        }),
    )
}

/// A model on this computer can read a long prompt for minutes and send
/// nothing. Harn sends one sample at the start of a call and the next with its
/// first output. Online, or after that output, the same silence ends the turn.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_local_model_may_read_its_prompt_for_longer_than_the_inactivity_limit() {
    let guard = EnvGuard::new(&["OLLAMA_HOST"]);
    guard.set("OLLAMA_HOST", "http://127.0.0.1:11434");
    for (provider, answered_first, completes) in [
        ("ollama", false, true),
        ("ollama", true, false),
        ("openai", false, false),
    ] {
        let (tx, mut rx) = mpsc::unbounded_channel::<String>();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(1800);
        let drain = tokio::task::spawn(async move {
            drain_prompt_turn_uncontrolled(
                &mut rx,
                7,
                Duration::from_secs(300),
                Some(deadline),
                None,
                |_, _, _| Ok(()),
            )
            .await
            .expect("drain")
        });
        tx.send(speed_sample(provider, "awaiting_first_token", 0))
            .expect("call starts");
        if answered_first {
            tx.send(speed_sample(provider, "responding", 1))
                .expect("first output");
        }
        tokio::time::sleep(Duration::from_secs(360)).await;
        let _ = tx.send(assistant_chunk_frame("sess-local", "Done."));
        let _ = tx.send(prompt_response_frame(7));
        let turn = drain.await.expect("join drain");
        let case = format!("{provider}, answered first: {answered_first}");
        assert_eq!(turn.completed, completes, "{case}");
        assert_eq!(
            turn.incomplete_reason.as_deref(),
            (!completes).then_some("inactivity_timeout"),
            "{case}"
        );
        assert_eq!(turn.tool_call_inactivity_extensions, 0, "{case}");
    }
}

/// The reviewer's own failure, in a unit test. A tool call the agent issued and
/// that has not settled emits NO frames while the host runs it, so a frame-gap
/// watchdog cannot tell it from a lost engine — and the model picks
/// `wait_command`'s `timeout_ms` itself, with no cap, so a wait at or past the
/// window ended the turn every time. Both burin#8532 and #8534 died exactly this
/// way: last recorded call `wait_command`, ~300s, against a 300s window, reported
/// as "the agent went idle without producing a response".
///
/// An outstanding call is contact. The window is spent, the turn is not, and the
/// wall clock stays the backstop. Falsifier: revert the re-arm and this seals
/// `inactivity_timeout` with the tool result still in the channel, unread.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn an_outstanding_tool_call_spends_the_inactivity_window_not_the_turn() {
    const SESSION_ID: &str = "sess-8532";
    const PROMPT_ID: u64 = 8532;
    let inactivity = Duration::from_secs(300);
    let wall_clock = Duration::from_secs(1500);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let started = tokio::time::Instant::now();

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            inactivity,
            Some(started + wall_clock),
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    // The agent asks the host to wait on a background command, then the stream
    // goes quiet for as long as that wait runs — which is the whole point of it.
    tx.send(tool_call_frame(SESSION_ID, "call_wait", "wait_command"))
        .expect("send tool_call");
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(310)).await;
    tokio::task::yield_now().await;

    // The wait returns and the turn finishes normally.
    tx.send(tool_call_update_frame(
        SESSION_ID,
        "call_wait",
        Some("wait_command"),
        "completed",
    ))
    .expect("send tool_call_update");
    tokio::task::yield_now().await;
    tx.send(prompt_response_frame(PROMPT_ID))
        .expect("send prompt response");

    let turn = drain.await.expect("join drain");
    assert!(
        turn.completed,
        "a turn whose tool call returned must complete, not time out: {:?}",
        turn.incomplete_reason
    );
    assert_eq!(turn.incomplete_reason, None);
    assert_eq!(
        turn.tool_call_inactivity_extensions, 1,
        "the spent window must be counted, not silently absorbed"
    );
}

/// The wall-clock half of the contract above. If the host never settles the
/// call, spending inactivity windows must not turn into an unbounded wait: the
/// independent wall deadline still ends the turn and leaves the abandoned call
/// inspectable in the accumulated tool events.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn wall_clock_deadline_bounds_a_wedged_outstanding_tool_call() {
    const SESSION_ID: &str = "sess-8532-wedged";
    const PROMPT_ID: u64 = 8534;
    let inactivity = Duration::from_secs(300);
    let wall_clock = Duration::from_secs(1500);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let started = tokio::time::Instant::now();

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            inactivity,
            Some(started + wall_clock),
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    tx.send(tool_call_frame(SESSION_ID, "call_wait", "wait_command"))
        .expect("send tool_call");
    tokio::task::yield_now().await;

    // First prove the inactivity window was spent while the call was live.
    tokio::time::advance(Duration::from_secs(310)).await;
    tokio::task::yield_now().await;

    // The call never settles. Passing the independent wall deadline must still
    // terminate the drain rather than re-arm another inactivity window.
    tokio::time::advance(Duration::from_secs(1200)).await;
    tokio::task::yield_now().await;

    let turn = drain.await.expect("join drain");
    assert!(!turn.completed, "wall-clock expiry must not complete");
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("wall_clock_timeout")
    );
    assert!(
        turn.tool_call_inactivity_extensions >= 1,
        "at least one spent inactivity window must remain visible"
    );
    assert_eq!(
        turn.outstanding_tool_call_names(),
        vec!["wait_command"],
        "the wall timeout must retain the abandoned call as evidence"
    );
}

/// The sole non-agent pipeline caller carries a distinct total deadline rather
/// than falling back to inactivity as its terminal bound. The production
/// values are five and fifteen minutes; short virtual-time values prove the
/// same ordering without waiting on either one.
#[tokio::test(start_paused = true)]
async fn a_non_agent_pipeline_window_can_cross_inactivity_but_not_its_wall_deadline() {
    let (tx, mut rx) = mpsc::unbounded_channel();
    let started = tokio::time::Instant::now();
    let inactivity = Duration::from_secs(2);
    let wall = Duration::from_secs(5);
    let window = non_agent_pipeline_drain_window(inactivity, wall, started);
    let drain = tokio::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            1,
            window.prompt_turn_timeout,
            window.wall_clock_deadline,
            window.turn_start,
            |_, _, _| Ok(()),
        )
        .await
        .expect("drain")
    });

    tx.send(tool_call_frame(
        "session-1",
        "pipeline-call",
        "wait_command",
    ))
    .expect("tool call frame");
    tokio::time::advance(inactivity + Duration::from_millis(1)).await;
    tokio::task::yield_now().await;
    assert!(
        !drain.is_finished(),
        "outstanding pipeline tool survives inactivity"
    );

    tokio::time::advance(wall - inactivity).await;
    let turn = drain.await.expect("join");
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("wall_clock_timeout")
    );
    assert!(turn.tool_call_inactivity_extensions >= 1);
}

/// The negative control for the test above, and the reason it is not a hole in
/// the watchdog. Same silence, same clocks; the only difference is that this
/// turn's tool call already settled, so nothing is outstanding and the quiet
/// stretch means what it always meant.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn a_settled_tool_call_leaves_the_inactivity_window_armed() {
    const SESSION_ID: &str = "sess-8532-control";
    const PROMPT_ID: u64 = 8533;
    let inactivity = Duration::from_secs(300);
    let wall_clock = Duration::from_secs(1500);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let started = tokio::time::Instant::now();

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            inactivity,
            Some(started + wall_clock),
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    tx.send(tool_call_frame(SESSION_ID, "call_wait", "wait_command"))
        .expect("send tool_call");
    tokio::task::yield_now().await;
    tx.send(tool_call_update_frame(
        SESSION_ID,
        "call_wait",
        Some("wait_command"),
        "completed",
    ))
    .expect("send tool_call_update");
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(310)).await;

    let turn = drain.await.expect("join drain");
    assert!(
        !turn.completed,
        "a genuinely silent engine must not complete"
    );
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout"),
        "with nothing outstanding the watchdog still fires"
    );
    assert_eq!(
        turn.tool_call_inactivity_extensions, 0,
        "no window was spent on a running call"
    );
    let elapsed = tokio::time::Instant::now().saturating_duration_since(started);
    assert!(
        elapsed < wall_clock,
        "must fire at ~inactivity ({elapsed:?}), not at the wall ({wall_clock:?})"
    );
}

/// A project check Burin runs on its own after an edit is not a tool call, so
/// the outstanding-call extension never covered it: a suite slower than the
/// window ended a working session as idle. Its progress samples, sent every
/// interval while the check's process lives (printing or not), are the contact.
/// Ten minutes of samples against a 300 s window keep the turn alive and are
/// folded for the stderr line; once they stop, the same window fires. Falsifier:
/// without the samples the drain seals `inactivity_timeout` at 300 s.
#[tokio::test(flavor = "current_thread", start_paused = true)]
async fn host_check_progress_keeps_the_turn_alive_and_its_end_rearms_the_window() {
    const SESSION_ID: &str = "sess-host-check";
    const PROMPT_ID: u64 = 8601;
    let inactivity = Duration::from_secs(300);
    let wall_clock = Duration::from_secs(3600);

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let _keepalive = tx.clone();
    let started = tokio::time::Instant::now();

    let drain = tokio::task::spawn(async move {
        drain_prompt_turn_uncontrolled(
            &mut rx,
            PROMPT_ID,
            inactivity,
            Some(started + wall_clock),
            None,
            |_id, _method, _params| Ok(()),
        )
        .await
        .expect("drain")
    });

    for tick in 0..60u64 {
        tx.send(host_check_progress_frame(
            SESSION_ID,
            "running",
            tick * 10_000,
        ))
        .expect("send progress");
        tokio::task::yield_now().await;
        tokio::time::advance(Duration::from_secs(10)).await;
    }
    assert!(
        !drain.is_finished(),
        "a live check must keep the turn open past the window"
    );
    tx.send(host_check_progress_frame(SESSION_ID, "finished", 600_000))
        .expect("send finished");
    tokio::task::yield_now().await;
    tokio::time::advance(Duration::from_secs(310)).await;

    let turn = drain.await.expect("join drain");
    assert_eq!(
        turn.incomplete_reason.as_deref(),
        Some("inactivity_timeout"),
        "with the check over and the model silent, the watchdog still fires"
    );
    assert_eq!(
        turn.acc.host_check_progress.len(),
        61,
        "every sample is folded"
    );
    let elapsed = tokio::time::Instant::now().saturating_duration_since(started);
    assert!(
        elapsed >= Duration::from_secs(900) && elapsed < wall_clock,
        "fires one window after the last sample ({elapsed:?}), not at the wall"
    );
}
