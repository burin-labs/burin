//! Burin reads Harn's batch-disposition receipt in two places: the loop
//! detector (`loop-detector.harn`) and the TUI's decoded tool-call update
//! (`burin_tui_protocol::tool_call_not_dispatched`). Both are tested against one
//! case table, and this test ties that table to Harn's typed enum, so a
//! disposition Harn adds fails here until the table says what it means.

use std::collections::BTreeSet;

use burin_tui_protocol::{decode_frame, tool_call_not_dispatched, RenderEvent};
use harn_vm::agent_events::ToolBatchDisposition;
use serde_json::{json, Value};

const TABLE: &str = include_str!(
    "../../../../Sources/BurinCore/Resources/pipeline-tests/fixtures/tool-batch-dispositions.json"
);

fn table() -> Value {
    serde_json::from_str(TABLE).expect("the disposition table is JSON")
}

fn cases() -> Vec<Value> {
    table()["cases"].as_array().expect("cases").clone()
}

/// Every disposition Harn defines. The match has no wildcard, so a new variant
/// stops this compiling until it is listed.
fn harn_dispositions() -> BTreeSet<String> {
    let all = [
        ToolBatchDisposition::Executed,
        ToolBatchDisposition::Deferred,
        ToolBatchDisposition::SkippedAfterBlockingResult,
        ToolBatchDisposition::Resolved,
    ];
    for disposition in all {
        match disposition {
            ToolBatchDisposition::Executed
            | ToolBatchDisposition::Deferred
            | ToolBatchDisposition::SkippedAfterBlockingResult
            | ToolBatchDisposition::Resolved => {}
        }
    }
    all.iter()
        .map(|disposition| {
            serde_json::to_value(disposition)
                .expect("serialize")
                .as_str()
                .expect("a disposition serializes as a string")
                .to_string()
        })
        .collect()
}

#[test]
fn the_table_names_exactly_the_dispositions_harn_defines() {
    let named: BTreeSet<String> = cases()
        .iter()
        .filter(|case| case["unknown"] != json!(true))
        .map(|case| {
            case["disposition"]
                .as_str()
                .expect("disposition")
                .to_string()
        })
        .collect();
    assert_eq!(named, harn_dispositions());
}

#[test]
fn the_decoded_update_agrees_with_every_case() {
    let default_schema = table()["schema"].clone();
    for case in cases() {
        let receipt = json!({
            "schema": case.get("schema").cloned().unwrap_or(default_schema.clone()),
            "disposition": case["disposition"],
            "reason": "effect_phase_boundary",
            "tool_name": "edit",
            "tool_call_id": "tc_1",
        });
        let mut update = json!({
            "sessionUpdate": "tool_call_update",
            "toolCallId": "tc_1",
            "status": "failed",
        });
        match case["location"].as_str() {
            Some("raw_output") => {
                update["rawOutput"] = json!({"text": "not run", "dispatch_receipt": receipt});
            }
            Some("top_level") => update["dispatch_receipt"] = receipt,
            other => panic!("unknown location {other:?}"),
        }
        let frame = json!({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": "s1", "update": update},
        });
        let RenderEvent::ToolCallUpdate { raw_output, .. } = decode_frame(&frame.to_string())
        else {
            panic!("a tool_call_update frame decodes as one: {case}");
        };
        assert_eq!(
            tool_call_not_dispatched(raw_output.as_ref()),
            case["not_executed"].as_bool().expect("not_executed"),
            "{case}"
        );
    }
}
