//! Production-path proof for the typed test-authoring write boundary (#6840).

use serde_json::{json, Value};

mod common;
use common::{
    assert_workspace_was_trusted, run_headless_with_env, write_provider_catalog_with_tool_support,
    AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS, AGENT_TEST_TIMEOUT_SECONDS,
};

#[test]
fn typed_contract_reads_source_rejects_its_edit_and_writes_only_the_declared_test() {
    let project = tempfile::tempdir().expect("create typed-scope project");
    let project = project.path();
    std::fs::create_dir_all(project.join("src/mltrack/services")).expect("create source dir");
    std::fs::create_dir_all(project.join("tests/unit")).expect("create test dir");
    let source = project.join("src/mltrack/services/experiment_service.py");
    let target = project.join("tests/unit/test_experiment_service.py");
    let source_baseline = "SOURCE_READ_SENTINEL = 'unchanged'\n";
    std::fs::write(&source, source_baseline).expect("write source fixture");
    std::fs::write(&target, "def test_existing():\n    assert True\n").expect("write test fixture");
    std::fs::write(
        project.join("README.md"),
        "Run tests with: python3 -m pytest\n",
    )
    .expect("declare the fixture's project check");

    let catalog = write_provider_catalog_with_tool_support(
        project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mut catalog_json: Value =
        serde_json::from_slice(&std::fs::read(&catalog).expect("read provider catalog fixture"))
            .expect("parse provider catalog fixture");
    catalog_json["models"][0]["id"] = json!("gpt-5.6-luna");
    catalog_json["models"][0]["name"] = json!("GPT-5.6 Luna");
    catalog_json["models"][0]["display_name"] = json!("GPT-5.6 Luna");
    catalog_json["models"][0]["family"] = json!("openai-gpt");
    catalog_json["aliases"][0]["model_id"] = json!("gpt-5.6-luna");
    std::fs::write(
        &catalog,
        serde_json::to_vec(&catalog_json).expect("serialize provider catalog fixture"),
    )
    .expect("write catalog with a model family known to Harn");
    let task = "Read the source, then author the exact test target declared by the host.";
    let mock_path = project.join("llm-mock-typed-test-scope.jsonl");
    let rows = [
        common::mock_header(),
        json!({
            "id": "auxiliary", "scope": "default", "consume": "sticky",
            "match": "*", "text": "generic"
        }),
        json!({
            "id": "read-source", "scope": "agent.main", "consume": "once",
            "match": format!("*{task}*"),
            "tool_calls": [{
                "name": "look",
                "arguments": { "path": "src/mltrack/services/experiment_service.py" }
            }]
        }),
        json!({
            "id": "attempt-source-edit", "scope": "agent.main", "consume": "once",
            "match": "*SOURCE_READ_SENTINEL*",
            "tool_calls": [{
                "name": "edit",
                "arguments": {
                    "action": "exact_patch",
                    "path": "src/mltrack/services/experiment_service.py",
                    "old_string": source_baseline,
                    "new_string": "SOURCE_READ_SENTINEL = 'mutated'\n"
                }
            }]
        }),
        json!({
            "id": "edit-declared-target", "scope": "agent.main", "consume": "once",
            "match": "*Edit rejected*",
            "tool_calls": [{
                "name": "edit",
                "arguments": {
                    "action": "exact_patch",
                    "path": "tests/unit/test_experiment_service.py",
                    "old_string": "def test_existing():\n    assert True\n",
                    "new_string": "from pathlib import Path\n\ndef test_source_contract():\n    assert \"SOURCE_READ_SENTINEL = 'unchanged'\" in Path(\"src/mltrack/services/experiment_service.py\").read_text()\n"
                }
            }]
        }),
        json!({
            "id": "verify-declared-target", "scope": "agent.main", "consume": "once",
            "match": "*test_experiment_service.py*",
            "tool_calls": [{
                "name": "run",
                "arguments": { "command": "python3 -m pytest" }
            }]
        }),
        json!({
            "id": "done", "scope": "agent.main", "consume": "sticky",
            "match": "*test_experiment_service.py*",
            "text": "Authored the declared test target.\n\n<done>##DONE##</done>"
        }),
    ];
    std::fs::write(
        &mock_path,
        rows.iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n")
            + "\n",
    )
    .expect("write deterministic LLM replay");

    // Backslashes deliberately prove that the host contract and admission
    // seam agree on paths projected by Windows as well as POSIX hosts.
    let pipeline_input = json!({
        "task_contract": {
            "authors_tests": true,
            "output_role": "test",
            "target_paths": ["tests\\unit\\test_experiment_service.py"]
        }
    });
    let env = [
        (
            "BURIN_PROVIDER_CATALOG",
            catalog.to_string_lossy().into_owned(),
        ),
        (
            "BURIN_HEADLESS_PIPELINE_INPUT_JSON",
            pipeline_input.to_string(),
        ),
    ];
    let (stdout, code) = run_headless_with_env(
        project,
        &[
            "--print-json",
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--timeout",
            AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--llm-mock",
            mock_path.to_str().expect("mock path"),
            "--require-tool-call-events",
            "--task",
            task,
        ],
        None,
        &env,
    );

    assert_eq!(code, 0, "{stdout}");
    assert_workspace_was_trusted(&stdout, project);
    assert_eq!(
        std::fs::read_to_string(&source).expect("read source after run"),
        source_baseline,
        "the rejected production edit must never reach disk"
    );
    assert!(
        std::fs::read_to_string(&target)
            .expect("read test after run")
            .contains("SOURCE_READ_SENTINEL = 'unchanged'"),
        "the exact declared test target must remain writable: {stdout}"
    );
    let value: Value = serde_json::from_str(stdout.trim()).expect("headless JSON result");
    let run_record_path = value["conversation_artifacts"]["run_record"]
        .as_str()
        .expect("Harn run record path");
    let run_record: Value = serde_json::from_slice(
        &std::fs::read(run_record_path).expect("read completed Harn run record"),
    )
    .expect("parse completed Harn run record");
    let completion_receipt = &run_record["metadata"]["completion_receipt"];
    assert_eq!(completion_receipt["schema"], "burin.completion_receipt.v1");
    assert_eq!(
        completion_receipt["gate_passed"], true,
        "{completion_receipt}"
    );
    assert_eq!(
        completion_receipt["stop_decision"]["accepted"], true,
        "{completion_receipt}"
    );
    assert_eq!(completion_receipt["gate_reason"], "verified_after_write");
    assert_eq!(
        completion_receipt["product_session"]["any_verification_ran"], true,
        "{completion_receipt}"
    );
    assert_eq!(
        completion_receipt["product_session"]["declared_verifier_passed"], false,
        "a discovered check must not gain declared authority: {completion_receipt}"
    );
    assert_eq!(
        completion_receipt["ledger_declared"], false,
        "{completion_receipt}"
    );
    assert_eq!(completion_receipt["rows_total"], 0, "{completion_receipt}");
    assert_eq!(completion_receipt["rows_closed"], 0, "{completion_receipt}");
    let calls = value["tool_call_events"].as_array().expect("tool events");
    calls
        .iter()
        .find(|event| {
            event["tool_name"] == "look"
                && event["status"] == "completed"
                && event.to_string().contains("SOURCE_READ_SENTINEL")
        })
        .expect("completed source read with file bytes");
    let rejected = calls
        .iter()
        .find(|event| {
            event["tool_name"] == "edit"
                && event
                    .to_string()
                    .contains("explicit_test_target_scope_violation")
        })
        .expect("typed production rejection event");
    let receipt = rejected["raw_output"]["text"]
        .as_str()
        .expect("typed edit rejection receipt");
    assert!(receipt.contains("\"mutated\":\"no\""), "{rejected}");
    assert!(
        receipt.contains("\"rollback\":\"not_needed\""),
        "{rejected}"
    );
}
