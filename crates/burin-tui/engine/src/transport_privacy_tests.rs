use super::*;

#[test]
fn reconfiguration_retains_a_blocked_engine_until_positive_join() {
    let (request_tx, _request_rx) = mpsc::unbounded_channel::<Value>();
    let blocked = burin_tui_util::test_gate::BlockedWork::new();
    let worker = std::sync::Arc::clone(&blocked);
    let handle = std::thread::spawn(move || {
        worker.enter_and_block();
        Ok(())
    });
    let mut transport = ChannelTransport {
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        request_tx: Some(request_tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: None,
        engine_thread: Some(handle),
        engine_control: None,
        response_trace_thread: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };
    blocked.await_entry();
    assert!(transport.stop_for_reconfiguration().is_err());
    assert!(
        transport.request_tx.is_none(),
        "no further work reaches the retired runtime"
    );
    assert!(
        transport.engine_thread.is_some(),
        "timeout retains actual thread custody"
    );
    blocked.assert_unfinished("a timeout is not positive quiescence");
    blocked.release();
    transport.stop_for_reconfiguration().unwrap();
    assert!(
        transport.engine_thread.is_none(),
        "retry joins the same engine"
    );
}

#[test]
fn missing_engine_is_unmeasured_not_stopped() {
    let (mut transport, _) = ChannelTransport::for_test();
    assert!(transport.stop_for_reconfiguration().is_err());
}

#[test]
fn failed_engine_exit_is_still_a_positive_join_not_an_unmeasured_timeout() {
    let (request_tx, _) = mpsc::unbounded_channel::<Value>();
    let mut transport = ChannelTransport {
        startup_observation: Default::default(),
        compiler_wrapper_observation: None,
        request_tx: Some(request_tx),
        response_rx: None,
        next_id: AtomicU64::new(1),
        acp_trace: None,
        engine_thread: Some(std::thread::spawn(|| Err("secret-canary".into()))),
        engine_control: None,
        response_trace_thread: None,
        session_policy: None,
        github_login_can_be_offered: false,
    };
    transport.stop_for_reconfiguration().unwrap();
    assert!(transport.engine_thread.is_none());
    assert!(transport.request_tx.is_none());
}
