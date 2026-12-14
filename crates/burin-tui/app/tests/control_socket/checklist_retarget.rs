use super::*;

#[test]
fn a_delivered_replacement_retires_the_saved_goal_contract() {
    let project = socket_project_dir();
    let project = project.path();
    let replacement = "Explain the existing file without further changes.";
    let answer = "The first socket fixture file exists.";
    write_control_verifier(project, &[SOCKET_FIRST_FILE, SOCKET_AFTER_SLEEP_FILE]);
    let mock_path = write_mock(
        project,
        "llm-mock-checklist-retarget.jsonl",
        &[
            llm_mock_auxiliary_absorber(),
            create_file_row("first", SOCKET_FIRST_FILE),
            sleep_row("hold", project),
            json!({
                "id": "replacement-answer", "scope": "agent.main", "consume": "once",
                "match": format!("*{replacement}*"), "text": answer
            }),
            create_file_row("stale", SOCKET_AFTER_SLEEP_FILE),
            done_row("done"),
        ],
    );
    let socket_home = socket_home();
    let socket = socket_path(&socket_home);
    let mut spawned = spawn_run_with_goal(project, &mock_path, &socket, true);
    let status = wait_until_running(&socket, &mut spawned.child, project);
    let session_id = status["sessionId"].as_str().expect("running session id");
    let receipt = call(
        &socket,
        "session/prompt",
        burin_tui_protocol::session_prompt_delivery_params(
            session_id,
            burin_tui_protocol::PromptDelivery::Steer,
            vec![json!({"type": "text", "text": replacement})],
            Some("checklist-retarget"),
            Some(replacement),
        ),
    );
    assert_eq!(receipt["result"]["delivery"], json!("inserted"));
    let run = finish(spawned);
    assert!(run.status.success(), "{}", run.stdout);
    assert_eq!(run.value["completed"], json!(true), "{}", run.stdout);
    assert_eq!(run.value["assistant_text"], json!(answer), "{}", run.stdout);
    assert_fixture_write(project, SOCKET_FIRST_FILE, &run.stdout);
    assert!(
        !project.join(SOCKET_AFTER_SLEEP_FILE).exists(),
        "{}",
        run.stdout
    );

    let db = rusqlite::Connection::open_with_flags(
        project.join(".harn/session-store.sqlite"),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .expect("open the actual product journal");
    let mut query = db
        .prepare("SELECT payload_json FROM session_events ORDER BY event_id")
        .expect("read actual goal history");
    let goals: Vec<Value> = query
        .query_map([], |row| row.get::<_, String>(0))
        .expect("query events")
        .map(|row| serde_json::from_str::<Value>(&row.expect("event payload")).expect("event JSON"))
        .filter_map(|row| {
            let metadata = &row["transcript_event"]["metadata"];
            (metadata["schema"] == "harn.session_goal.v1").then(|| metadata["state"].clone())
        })
        .collect();
    assert!(
        goals.iter().any(|goal| {
            goal["spec"]["objective"] == SOCKET_TASK
                && goal["metadata"]["verification"]["command"] == VERIFY_COMMAND
        }),
        "the original goal and verifier must be reached before replacement: {goals:?}"
    );
    let final_goal = goals.last().expect("measured durable goal history");
    assert_eq!(final_goal["spec"]["objective"], json!(replacement));
    assert_eq!(final_goal["metadata"]["verification"], Value::Null);
    assert!(!final_goal["spec"]["success_criteria"]
        .to_string()
        .contains(SOCKET_TASK));
}
