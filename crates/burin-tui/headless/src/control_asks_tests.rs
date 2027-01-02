//! Falsifiers for the fail-closed edges the end-to-end suite cannot reach
//! cheaply: a malformed answer, and an answer racing the timeout.

use super::*;
use serde_json::json;

fn ask() -> ForwardedAsk {
    ForwardedAsk {
        kind: "tool",
        tool: Some("run".to_string()),
        tool_call_id: Some("call-1".to_string()),
        raw_input: Some(json!({"command": "echo hi"})),
        person_only: None,
    }
}

/// Wait on another thread, the way the driver's drain waits.
fn forward_in_background(broker: &Arc<AskBroker>) -> std::thread::JoinHandle<ForwardedDecision> {
    let waiter = Arc::clone(broker);
    let handle = std::thread::spawn(move || waiter.forward(ask()));
    let deadline = Instant::now() + Duration::from_secs(5);
    while broker.pending().is_empty() {
        assert!(Instant::now() < deadline, "the ask was never parked");
        std::thread::sleep(Duration::from_millis(5));
    }
    handle
}

#[test]
fn only_an_explicit_allow_grants() {
    assert_eq!(
        decision_from_response(&json!({"id": "ask-1", "result": {"outcome": "allow"}})),
        ForwardedDecision::AllowOnce
    );
    for frame in [
        json!({"id": "ask-1", "result": {"outcome": "deny", "reason": "no"}}),
        json!({"id": "ask-1", "result": {"outcome": "Allow"}}),
        json!({"id": "ask-1", "result": {"approved": true}}),
        json!({"id": "ask-1", "result": "allow"}),
        json!({"id": "ask-1", "result": null}),
        json!({"id": "ask-1", "result": {"outcome": "allow"}, "error": {"code": 1, "message": "x"}}),
    ] {
        assert!(
            matches!(decision_from_response(&frame), ForwardedDecision::Deny(_)),
            "must not grant: {frame}"
        );
    }
}

#[test]
fn an_unanswered_ask_is_refused_at_its_timeout_and_leaves_the_list() {
    let broker = AskBroker::new(Duration::from_millis(300));
    let waiter = forward_in_background(&broker);
    let decision = waiter.join().expect("waiter");
    match decision {
        ForwardedDecision::Deny(reason) => assert!(reason.starts_with("approval_unavailable")),
        other => panic!("silence must refuse, got {other:?}"),
    }
    assert!(broker.pending().is_empty());
    assert!(
        broker
            .answer("ask-1", ForwardedDecision::AllowOnce)
            .is_err(),
        "a late allow must be told it settled nothing"
    );
}

#[test]
fn an_operator_stop_refuses_a_waiting_ask_before_its_timeout() {
    let broker = AskBroker::new(Duration::from_secs(60));
    let stop = Arc::new(AtomicBool::new(false));
    broker.observe_operator_stop(Arc::clone(&stop));
    let waiter = forward_in_background(&broker);
    let started = Instant::now();
    stop.store(true, Ordering::Release);
    assert_eq!(
        waiter.join().expect("waiter"),
        ForwardedDecision::Deny(STOPPED.to_string())
    );
    assert!(started.elapsed() < Duration::from_secs(5));
}

#[test]
fn approval_presentation_observes_a_real_parked_ask_and_cannot_answer_it() {
    let broker = AskBroker::new(Duration::from_secs(60));
    let observed_broker = Arc::downgrade(&broker);
    let (sent, received) = std::sync::mpsc::channel();
    broker.set_pending_observer(Some(Arc::new(move |tool| {
        let pending = observed_broker.upgrade().unwrap().pending();
        sent.send((tool.to_string(), pending)).unwrap();
    })));
    let waiting_broker = broker.clone();
    let waiter = std::thread::spawn(move || waiting_broker.forward(ask()));
    let (tool, pending) = received.recv().unwrap();
    assert_eq!(tool, "run");
    assert_eq!(pending.len(), 1);
    assert!(
        !waiter.is_finished(),
        "presentation must not grant an approval"
    );
    broker
        .answer(&pending[0].request_id, ForwardedDecision::AllowOnce)
        .unwrap();
    assert_eq!(waiter.join().unwrap(), ForwardedDecision::AllowOnce);
    broker.set_pending_observer(None);
    let stopped = Arc::new(AtomicBool::new(true));
    broker.observe_operator_stop(stopped);
    assert_eq!(
        broker.forward(ask()),
        ForwardedDecision::Deny(STOPPED.to_string())
    );
    assert!(
        received.try_recv().is_err(),
        "an unparked ask must not notify"
    );
}
