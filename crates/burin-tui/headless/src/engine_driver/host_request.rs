use anyhow::{anyhow, Result};
use burin_tui_engine::HostRequestTrace;
use serde::Serialize;
use serde_json::Value;

/// One observed request and Harn's value-free attribution, in arrival order.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct HostRequestRecord {
    pub operation: String,
    pub trace: Option<HostRequestTrace>,
    /// The host's answer to a permission request. Headless approves risky
    /// commands that leave the workspace with a reason naming the escape
    /// (bc#9634); without this the reason reached Harn and nothing else, so
    /// the run's receipt showed a remote branch deletion as a plain success.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission: Option<PermissionVerdict>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct PermissionVerdict {
    pub approved: bool,
    pub reason: Option<String>,
}

impl HostRequestRecord {
    pub(super) fn from_frame(method: &str, params: &Value) -> Result<Self> {
        let operation = if method == "host/call" {
            let name = params.get("name").and_then(Value::as_str).unwrap_or("?");
            format!("host/call:{name}")
        } else {
            method.to_owned()
        };
        let trace = params
            .pointer("/_meta/harn/requestTrace")
            .filter(|trace| !trace.is_null())
            .map(|trace| {
                serde_json::from_value(trace.clone())
                    // Decoder errors can quote arbitrary input. Keep this
                    // transport-boundary error independent of payload values.
                    .map_err(|_| anyhow!("invalid Harn host-request trace"))
            })
            .transpose()?;
        Ok(Self {
            operation,
            trace,
            permission: None,
        })
    }
}

/// Pair the host's permission answers with the permission requests that
/// produced them. Both are in arrival order on one serial transport.
pub(super) fn attach_permission_verdicts(requests: &mut [HostRequestRecord], verdicts: Vec<Value>) {
    let asked = requests
        .iter_mut()
        .filter(|request| request.operation == "host/call:permission.request");
    for (request, verdict) in asked.zip(verdicts) {
        let Some(approved) = verdict.get("approved").and_then(Value::as_bool) else {
            continue;
        };
        request.permission = Some(PermissionVerdict {
            approved,
            reason: verdict
                .get("reason")
                .and_then(Value::as_str)
                .map(str::to_owned),
        });
    }
}

pub(super) fn host_request_labels(requests: &[HostRequestRecord]) -> String {
    requests
        .iter()
        .map(|request| request.operation.as_str())
        .collect::<Vec<_>>()
        .join(", ")
}
