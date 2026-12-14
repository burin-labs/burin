//! Harn run-view projection structs used by the Rust TUI.
//!
//! This module intentionally mirrors only the public `harn.run_view.v1` fields
//! the TUI needs. It stays harn-free so saved-session commands can inspect run
//! projections without linking the Harn VM crate graph into `burin-tui-util`.

use std::collections::BTreeSet;

use anyhow::{anyhow, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub const RUN_VIEW_SCHEMA: &str = "harn.run_view.v1";
pub const RUN_VIEW_SCHEMA_VERSION: u32 = 1;

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct HarnRunView {
    pub schema: String,
    pub schema_version: u32,
    pub run: HarnRunViewRun,
    pub visible_text: Option<String>,
    pub transcript: HarnTranscriptSummary,
    pub usage: HarnRunViewUsage,
    pub stages: Vec<HarnRunViewStage>,
    pub artifacts: Vec<HarnRunViewArtifact>,
    pub evidence: HarnExecutionEvidence,
    pub metadata: HarnRunViewMetadata,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default)]
pub struct HarnRunViewRun {
    pub run_id: String,
    pub session_id: Option<String>,
    pub run_path: Option<String>,
    pub status: String,
    pub workflow_id: String,
    pub workflow_name: Option<String>,
    pub task: String,
    pub started_at: Option<String>,
    pub finished_at: Option<String>,
    pub duration_ms: Option<u64>,
    pub child_runs: Vec<HarnRunViewChild>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default)]
pub struct HarnRunViewChild {
    pub worker_id: String,
    pub worker_name: String,
    pub run_id: Option<String>,
    pub run_path: Option<String>,
    pub status: String,
    pub task: String,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct HarnRunViewUsage {
    pub input_tokens: i64,
    pub output_tokens: i64,
    pub total_duration_ms: Option<i64>,
    pub call_count: i64,
    pub total_cost: f64,
    pub models: Vec<String>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct HarnRunViewStage {
    pub id: String,
    pub node_id: String,
    pub kind: String,
    pub status: String,
    pub outcome: String,
    pub branch: Option<String>,
    pub started_at: Option<String>,
    pub finished_at: Option<String>,
    pub duration_ms: Option<u64>,
    pub visible_text: Option<String>,
    pub usage: HarnRunViewUsage,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default)]
pub struct HarnRunViewArtifact {
    pub id: String,
    pub kind: String,
    pub title: Option<String>,
    pub preview: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default)]
pub struct HarnTranscriptSummary {
    pub present: bool,
    pub message_count: usize,
    pub event_count: usize,
    pub summary: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default)]
pub struct HarnRunViewMetadata {
    pub artifact_count: usize,
    pub child_run_count: usize,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct HarnExecutionEvidence {
    pub schema_version: u32,
    pub execution_id: Option<String>,
    pub trace_spans: Vec<HarnTraceSpan>,
    pub flight_recording: Option<HarnFlightRecording>,
    pub gaps: Vec<HarnEvidenceGap>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub struct HarnTraceSpan {
    pub trace_id: String,
    pub span_id: u64,
    #[serde(rename = "parent_span_id", alias = "parent_id")]
    pub parent_id: Option<u64>,
    pub kind: String,
    pub name: String,
    pub start_ms: u64,
    pub duration_ms: u64,
    pub ttft_ms: Option<u64>,
    pub cost_usd: Option<f64>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default)]
pub struct HarnFlightRecording {
    pub schema_version: u32,
    pub execution_id: String,
    pub format: String,
    pub content_hash: String,
    pub byte_length: u64,
    pub retained_events: usize,
    pub dropped_events: u64,
    pub value_policy: String,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(default)]
pub struct HarnEvidenceGap {
    pub component: String,
    pub code: String,
    pub message: String,
}

pub fn parse_run_view(value: Value) -> Result<HarnRunView> {
    let view: HarnRunView = serde_json::from_value(value).context("decode harn.run_view.v1")?;
    if view.schema != RUN_VIEW_SCHEMA || view.schema_version != RUN_VIEW_SCHEMA_VERSION {
        return Err(anyhow!(
            "unsupported Harn run view schema {} v{}; expected {} v{}",
            view.schema,
            view.schema_version,
            RUN_VIEW_SCHEMA,
            RUN_VIEW_SCHEMA_VERSION
        ));
    }
    Ok(view)
}

pub fn inspect_payload(view: &HarnRunView) -> Value {
    let evidence_present = view.evidence.schema_version > 0
        || view.evidence.execution_id.is_some()
        || !view.evidence.trace_spans.is_empty()
        || view.evidence.flight_recording.is_some()
        || !view.evidence.gaps.is_empty();
    let trace_count = view
        .evidence
        .trace_spans
        .iter()
        .map(|span| span.trace_id.as_str())
        .filter(|trace_id| !trace_id.is_empty())
        .collect::<BTreeSet<_>>()
        .len();
    let root_span_count = view
        .evidence
        .trace_spans
        .iter()
        .filter(|span| span.parent_id.is_none())
        .count();
    json!({
        "schema": view.schema,
        "schema_version": view.schema_version,
        "run_id": view.run.run_id,
        "session_id": view.run.session_id,
        "run_path": view.run.run_path,
        "status": view.run.status,
        "workflow_name": view.run.workflow_name.as_deref().unwrap_or(&view.run.workflow_id),
        "task": view.run.task,
        "started_at": view.run.started_at,
        "finished_at": view.run.finished_at,
        "visible_text": view.visible_text,
        "transcript": {
            "present": view.transcript.present,
            "message_count": view.transcript.message_count,
            "event_count": view.transcript.event_count,
            "summary": view.transcript.summary,
        },
        "usage": {
            "input_tokens": view.usage.input_tokens,
            "output_tokens": view.usage.output_tokens,
            "total_duration_ms": view.usage.total_duration_ms,
            "call_count": view.usage.call_count,
            "total_cost": view.usage.total_cost,
            "models": view.usage.models,
        },
        "stages": view.stages.iter().map(|stage| json!({
            "id": stage.id,
            "node_id": stage.node_id,
            "kind": stage.kind,
            "status": stage.status,
            "outcome": stage.outcome,
            "branch": stage.branch,
            "started_at": stage.started_at,
            "finished_at": stage.finished_at,
            "duration_ms": stage.duration_ms.or_else(|| {
                stage.usage.total_duration_ms
                    .and_then(|duration| u64::try_from(duration).ok())
                    .filter(|duration| *duration > 0)
            }),
            "visible_text": stage.visible_text,
        })).collect::<Vec<_>>(),
        "artifacts": view.artifacts.iter().map(|artifact| json!({
            "id": artifact.id,
            "kind": artifact.kind,
            "title": artifact.title,
            "preview": artifact.preview,
        })).collect::<Vec<_>>(),
        "evidence": {
            "present": evidence_present,
            "has_gaps": !view.evidence.gaps.is_empty(),
            "schema_version": view.evidence.schema_version,
            "execution_id": view.evidence.execution_id,
            "span_count": view.evidence.trace_spans.len(),
            "trace_count": trace_count,
            "root_span_count": root_span_count,
            "flight_recording": view.evidence.flight_recording,
            "gaps": view.evidence.gaps,
        },
        "child_runs": view.run.child_runs.iter().map(|child| json!({
            "worker_id": child.worker_id,
            "worker_name": child.worker_name,
            "run_id": child.run_id,
            "run_path": child.run_path,
            "status": child.status,
            "task": child.task,
        })).collect::<Vec<_>>(),
        "metadata": {
            "artifact_count": view.metadata.artifact_count,
            "child_run_count": view.metadata.child_run_count,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn harn_root_transcript_fixture() -> Value {
        serde_json::from_str(include_str!(
            "../../../../Tests/Fixtures/harn-run-view-v1-root-transcript.json"
        ))
        .expect("Harn run-view fixture")
    }

    #[test]
    fn parses_strict_run_view_schema() {
        let view = parse_run_view(json!({
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "run": {
                "run_id": "run-1",
                "status": "completed",
                "workflow_name": "Agent",
                "task": "Do it"
            },
            "usage": {
                "input_tokens": 10,
                "output_tokens": 5,
                "total_duration_ms": 1000,
                "call_count": 1,
                "total_cost": 0.01,
                "models": ["qwen"]
            },
            "visible_text": "Done"
        }))
        .expect("view");

        assert_eq!(view.run.run_id, "run-1");
        assert_eq!(inspect_payload(&view)["usage"]["input_tokens"], json!(10));
        assert_eq!(inspect_payload(&view)["visible_text"], json!("Done"));
    }

    #[test]
    fn rejects_unknown_schema() {
        let err = parse_run_view(json!({
            "schema": "harn.run_record.internal",
            "schema_version": 1,
        }))
        .expect_err("schema");

        assert!(err.to_string().contains("unsupported Harn run view schema"));
    }

    #[test]
    fn inspect_preserves_unavailable_and_measured_usage_duration() {
        for duration in [Value::Null, json!(0), json!(25)] {
            let view = parse_run_view(json!({
                "schema": RUN_VIEW_SCHEMA,
                "schema_version": RUN_VIEW_SCHEMA_VERSION,
                "usage": { "total_duration_ms": duration },
                "stages": [{ "usage": { "total_duration_ms": duration } }]
            }))
            .expect("public run view accepts unavailable timing");
            let payload = inspect_payload(&view);
            assert_eq!(payload["usage"]["total_duration_ms"], duration);
            let stage_duration = if duration == json!(25) {
                json!(25)
            } else {
                Value::Null
            };
            assert_eq!(payload["stages"][0]["duration_ms"], stage_duration);
        }

        let view = parse_run_view(json!({
            "schema": RUN_VIEW_SCHEMA,
            "schema_version": RUN_VIEW_SCHEMA_VERSION,
            "stages": [{ "duration_ms": 0, "usage": { "total_duration_ms": 25 } }]
        }))
        .expect("missing usage duration remains unavailable");
        let payload = inspect_payload(&view);
        assert_eq!(payload["usage"]["total_duration_ms"], Value::Null);
        assert_eq!(payload["stages"][0]["duration_ms"], json!(0));
    }

    #[test]
    fn projects_typed_execution_evidence_without_local_paths() {
        let view = parse_run_view(harn_root_transcript_fixture()).expect("view");

        assert_eq!(
            view.evidence
                .trace_spans
                .iter()
                .map(|span| span.span_id)
                .collect::<Vec<_>>(),
            vec![2, 1],
            "the Harn-owned span order must survive decoding"
        );
        let evidence = &inspect_payload(&view)["evidence"];
        assert_eq!(evidence["present"], json!(true));
        assert_eq!(
            evidence["execution_id"],
            json!("hxe-019c13e0-8080-7000-8000-000000000001")
        );
        assert_eq!(evidence["span_count"], json!(2));
        assert_eq!(evidence["trace_count"], json!(1));
        assert_eq!(evidence["root_span_count"], json!(1));
        assert_eq!(evidence["gaps"][0]["code"], json!("export_failed"));
        assert!(
            evidence["flight_recording"].get("path").is_none(),
            "the public TUI projection must not surface a host-local artifact path"
        );
    }

    #[test]
    fn absent_execution_evidence_is_explicitly_not_present() {
        let view = parse_run_view(json!({
            "schema": "harn.run_view.v1",
            "schema_version": 1,
            "run": { "run_id": "legacy", "status": "completed" }
        }))
        .expect("legacy view");

        let evidence = &inspect_payload(&view)["evidence"];
        assert_eq!(evidence["present"], json!(false));
        assert_eq!(evidence["span_count"], json!(0));
        assert_eq!(evidence["flight_recording"], Value::Null);
    }
}
