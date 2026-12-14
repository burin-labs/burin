use super::*;

#[test]
fn session_input_control_is_structurally_absent_from_traces() {
    for member in ["result", "error"] {
        let (trace, events) = trace_capture();
        let (engine_tx, mut client_rx, trace_thread) = traced_response_channel(Some(trace.clone()));
        let (tx, mut rx) = mpsc::unbounded_channel::<Value>();
        let transport = ChannelTransport {
            startup_observation: Default::default(),
            compiler_wrapper_observation: None,
            request_tx: Some(tx),
            response_rx: None,
            next_id: AtomicU64::new(1),
            acp_trace: Some(trace),
            engine_thread: None,
            engine_control: None,
            response_trace_thread: None,
            session_policy: None,
            github_login_can_be_offered: false,
        };
        transport.send_private_inputs(json!({"sessionId":"s1", "command":{
            "kind":"sync", "snapshot":{"sourceId":"test-host","revision":1,"inputs":[{"spec":{"name":"KEY"},"value":"opaque-trace-canary"}],"redactions":["retired-trace-canary"]}
        }})).unwrap();
        let sent = rx.try_recv().unwrap();
        assert!(sent.to_string().contains("opaque-trace-canary"));
        let traced = only_trace_event(&events).to_string();
        assert!(!traced.contains("opaque-trace-canary"));
        assert!(!traced.contains("retired-trace-canary"));
        assert!(traced.contains("private input transfer"));

        let mut response = json!({"jsonrpc":"2.0", "id":sent["id"]});
        response[member] = json!({"echo":"opaque-trace-canary"});
        let response = response.to_string();
        engine_tx.send(response.clone()).unwrap();
        engine_tx.send(response.clone()).unwrap();
        let ordinary = json!({"jsonrpc":"2.0", "id":99,
            "result":{"value":"ordinary-response-visible"}})
        .to_string();
        engine_tx.send(ordinary.clone()).unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        assert_eq!(runtime.block_on(client_rx.recv()).unwrap(), response);
        assert_eq!(runtime.block_on(client_rx.recv()).unwrap(), response);
        assert_eq!(runtime.block_on(client_rx.recv()).unwrap(), ordinary);
        drop(engine_tx);
        drop(client_rx);
        trace_thread.unwrap().join().unwrap();
        let captured = events.lock().unwrap();
        assert_eq!(captured.len(), 4);
        assert!(!serde_json::to_string(&*captured)
            .unwrap()
            .contains("opaque-trace-canary"));
        assert_eq!(
            captured[3]["frame"]["result"]["value"],
            "ordinary-response-visible"
        );
    }
}
