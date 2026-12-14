use super::*;

#[test]
fn an_explicit_retarget_replaces_the_goal_before_the_next_answer() {
    const NEXT: &str = "Explain the first file without making further changes.";
    let prepare = |project: &std::path::Path| {
        write_control_verifier(project, &[FIRST_FILE, SECOND_FILE, THIRD_FILE]);
        std::fs::write(project.join("control_barrier.py"), "from pathlib import Path\nimport time\nPath('control_barrier_ready').write_text('ready')\nwhile not Path('control_barrier_release').exists():\n    time.sleep(0.01)\n").expect("write retarget admission barrier");
        write_mock(
            project,
            "retarget.jsonl",
            &[
                llm_mock_auxiliary_absorber(),
                create_file_row("write-1", FIRST_FILE),
                json!({"id": "explanation", "scope": "agent.main", "consume": "once",
                   "match": format!("*{NEXT}*"), "text": "The first file contains its fixture name and a newline."}),
                json!({"id": "barrier", "scope": "agent.main", "consume": "once", "match": "*",
                   "tool_calls": [{"name": "run", "arguments": {"command": "python3 control_barrier.py"}}]}),
                create_file_row("write-2", SECOND_FILE),
                create_file_row("write-3", THIRD_FILE),
                verify_row(),
                done_row("done"),
            ],
        )
    };
    let controlled = project_dir();
    let mock = prepare(controlled.path());
    let plan =
        json!([{"afterToolCalls": 1, "kind": "steer", "text": NEXT, "goal": {"objective": NEXT}}]);
    let run = run_control_fixture(controlled.path(), &mock, Some(&plan.to_string()));
    assert_eq!(run.code, 0, "{}", run.stdout);
    let fired = &run.value["control_events"]["fired"][0];
    assert_eq!(fired["delivery"], "inserted", "{}", run.stdout);
    assert_eq!(fired["goal"]["objective"], NEXT, "{}", run.stdout);
    assert!(
        control_order::has_accepted_goal(controlled.path(), NEXT),
        "the real journal must report the replacement goal"
    );
    assert_fixture_write(controlled.path(), FIRST_FILE, &run.stdout);
    assert!(
        !controlled.path().join(SECOND_FILE).exists(),
        "{}",
        run.stdout
    );
    assert!(
        !controlled.path().join(THIRD_FILE).exists(),
        "{}",
        run.stdout
    );
    assert!(
        run.value["assistant_text"]
            .as_str()
            .unwrap()
            .contains("contains its fixture name"),
        "{}",
        run.stdout
    );
    let observations = run.value["session_goal_observations"]
        .as_array()
        .expect("measured goal observations");
    let before = observations
        .iter()
        .find(|row| row["phase"] == "before_loop")
        .expect("before goal");
    let after = observations
        .iter()
        .find(|row| row["phase"] == "after_loop")
        .expect("after goal");
    assert_eq!(before["objective_digest"], objective_digest(GOAL_OBJECTIVE));
    assert_eq!(after["objective_digest"], objective_digest(NEXT));
    assert_eq!(
        after["generation"].as_u64().unwrap(),
        before["generation"].as_u64().unwrap() + 1
    );

    let uncontrolled = project_dir();
    let mock = prepare(uncontrolled.path());
    let run = run_control_fixture(uncontrolled.path(), &mock, None);
    assert_eq!(run.code, 0, "{}", run.stdout);
    for name in [FIRST_FILE, SECOND_FILE, THIRD_FILE] {
        assert_fixture_write(uncontrolled.path(), name, &run.stdout);
    }
    assert_verifier_passed(&run.value, &run.stdout);
}
