//! Envelope coverage for the context-assembly census
//! (`burin.context_assembly_receipt.v1`).
//!
//! Its own module rather than another block in `engine_driver_tests.rs`: that
//! file is at the repository's file-length cap, and the receipt's coverage will
//! grow as the census does.

use super::*;
use serde_json::json;

#[test]
fn envelope_carries_the_context_assembly_census_verbatim() {
    // The receipt answers "did the repository guidance reach the model". Burin
    // must carry the pipeline's census through untouched; a host that reshaped
    // or recomputed it would be the second implementation this channel exists
    // to retire.
    let receipt = json!({
        "schema": "burin.context_assembly_receipt.v1",
        "guidance_files_found": 2,
        "guidance_files": [
            {"path": "AGENTS.md", "scope": "workspace", "chars": 71, "delivered": true},
            {"path": "packages/a/AGENTS.md", "scope": "scoped", "chars": 4096, "delivered": false},
        ],
        "system_prompt_chars": 19225,
        "tool_catalog": {"selected": 28, "policy": 31, "skills": 2},
        "review_context": {
            "present": true,
            "workflow_command_owners": {"lines": 3},
        },
    });
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        context_assembly: Some(receipt.clone()),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(
        value["context_assembly"], receipt,
        "the census must reach the envelope byte for byte"
    );
    // The distinction the whole receipt exists for: a file the walk found and
    // the budget dropped stays visible, and stays marked undelivered.
    let files = value["context_assembly"]["guidance_files"]
        .as_array()
        .expect("guidance files array");
    assert_eq!(files.len(), 2);
    assert_eq!(files[1]["delivered"], json!(false));
    assert_eq!(files[1]["scope"], json!("scoped"));
    assert_eq!(files[1]["chars"], json!(4096));
}

#[test]
fn envelope_reports_a_null_context_assembly_when_no_turn_published_one() {
    // `null`, not an omitted key and not an empty object: a reader must be able
    // to tell "no census was published" from "the census found nothing", and an
    // empty object would read as the latter.
    let turn = AgentTurn {
        completed: true,
        assistant_text: "done".to_string(),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert!(
        value
            .as_object()
            .expect("envelope object")
            .contains_key("context_assembly"),
        "the key is always present so its absence is never mistaken for a null"
    );
    assert_eq!(value["context_assembly"], Value::Null);
}
