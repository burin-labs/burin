use super::*;

#[test]
fn stopped_turn_reports_only_the_last_measured_test_attempt() {
    let call = |id: &str, mutation, data: Value| ToolCallEvent {
        tool_call_id: id.to_string(),
        tool_name: "run".to_string(),
        status: "completed".to_string(),
        event: "tool_call_update".to_string(),
        assistant_message_index: 0,
        raw_input: None,
        raw_output: Some(json!({"data": data})),
        error_category: None,
        mutation_status: Some(mutation),
    };
    let edit = call(
        "edit",
        ToolMutationStatus::Applied,
        json!({"changed_paths": ["app.py"]}),
    );
    let run = |id, status, test, unavailable| {
        call(
            id,
            ToolMutationStatus::Unknown,
            json!({
                "run_outcome": {"schema": "burin.tool_run_outcome.v1", "intent": "test", "command_status": status},
                "test_outcome": test,
                "verifier_unavailable": unavailable,
            }),
        )
    };
    let passed = json!({"scope": "test", "execution": "executed", "status": "passed", "total": 1, "passed": 1, "failed": 0, "errors": 0});
    let failed = json!({"scope": "test", "execution": "executed", "status": "failed", "total": 1, "passed": 0, "failed": 1, "errors": 0});
    for (events, expected) in [
        (
            vec![
                edit.clone(),
                run("missing", "failed", Value::Null, json!("absent")),
            ],
            None,
        ),
        (
            vec![
                edit.clone(),
                run("pass", "succeeded", passed.clone(), Value::Null),
                run("spawn", "spawn_failed", Value::Null, Value::Null),
            ],
            None,
        ),
        (
            vec![
                edit.clone(),
                run("failed", "failed", failed.clone(), Value::Null),
            ],
            Some("last test run failed"),
        ),
        (
            vec![
                edit.clone(),
                run("failed-then-missing", "failed", failed, json!("python3")),
            ],
            Some("last test run failed"),
        ),
        (
            vec![
                edit.clone(),
                run("pass-then-fail", "failed", passed.clone(), Value::Null),
            ],
            Some("last test run passed"),
        ),
        (
            vec![
                edit.clone(),
                run(
                    "pass-then-missing",
                    "failed",
                    passed.clone(),
                    json!("python3"),
                ),
            ],
            Some("last test run passed"),
        ),
        (
            vec![
                edit.clone(),
                run("pass-before-build", "succeeded", passed, Value::Null),
                call(
                    "build",
                    ToolMutationStatus::Unknown,
                    json!({
                        "run_outcome": {"schema": "burin.tool_run_outcome.v1", "intent": "build", "command_status": "failed"}
                    }),
                ),
            ],
            Some("last test run passed"),
        ),
    ] {
        let turn = AgentTurn {
            completed: false,
            incomplete_reason: Some("wall_clock_timeout".to_string()),
            tool_call_events: events,
            ..Default::default()
        };
        let error = agent_turn_outcome(&turn)
            .error
            .expect("stopped turn has a summary");
        assert!(error.contains("changed app.py"), "{error}");
        if let Some(text) = expected {
            assert!(error.contains(text), "{error}");
        } else {
            assert!(!error.contains("last test run"), "{error}");
        }
    }
}
