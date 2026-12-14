//! Derivation of the advertised agent-tool surface from the host capability
//! manifests.
//!
//! An agent tool that reaches the host through `host_bridge` is only callable
//! when this responder actually serves its capability. The advertised surface
//! must therefore be *derived* from what the host implements, never a
//! hand-maintained list — otherwise an unimplemented tool leaks to the model and
//! fails with JSON-RPC -32601 (bc#5111 row 3). This module owns that derivation
//! so the logic (and its drift test) lives in one small, self-contained place.

use std::sync::OnceLock;

use serde_json::Value;

/// The static-check host-capability ceiling: the superset of every capability
/// any Burin host (IDE or headless) may implement. A runtime host surface
/// declares which of these this responder actually serves; this file is never
/// itself advertised to Harn.
const STATIC_CHECK_HOST_CAPABILITIES_JSON: &str =
    include_str!("../../../../Sources/BurinCore/Resources/harn-static-check-capabilities.json");

pub(crate) fn static_check_host_capabilities() -> &'static Value {
    static CANONICAL: OnceLock<Value> = OnceLock::new();
    CANONICAL.get_or_init(|| {
        let mut manifest: Value = serde_json::from_str(STATIC_CHECK_HOST_CAPABILITIES_JSON)
            .expect("static-check host capability manifest must be valid JSON");
        for entry in manifest
            .as_object_mut()
            .expect("static-check host capability manifest must be an object")
            .values_mut()
        {
            if let Some(operations) = entry.get("operations").and_then(Value::as_object) {
                *entry = Value::Array(operations.keys().cloned().map(Value::String).collect());
            }
        }
        manifest
    })
}

/// The `dashboard_*` agent tools this host cannot serve, derived from the
/// capability manifests so the advertised surface can never drift from the
/// implementation (bc#5111 row 3).
///
/// Every `dashboard_*` tool is a `host_bridge` call onto the `dashboard.<op>`
/// capability, which only the IDE's Burin Home presentation surface implements.
/// A host that declares `dashboard` unsupported would, by advertising the tools,
/// hand the model a phantom that fails with JSON-RPC -32601 (`method not found`).
/// The op names come from the canonical manifest and the availability decision
/// from the runtime `supported` map, so a new dashboard op is covered
/// automatically and no hand-maintained tool list can go stale.
///
/// `ask_user` (interaction.ask, served on the headless/TUI host) and `emit_plan`
/// (agent.emit_plan, intercepted by the Harn agent loop and never dispatched to
/// the host) are deliberately NOT pruned — they are reachable even though their
/// capabilities are not host-served.
pub(crate) fn unavailable_dashboard_tools(supported: &Value) -> Vec<String> {
    let serves_dashboard_op = |op: &str| -> bool {
        supported
            .get("dashboard")
            .and_then(Value::as_array)
            .map(|ops| ops.iter().any(|o| o.as_str() == Some(op)))
            .unwrap_or(false)
    };
    let mut names: Vec<String> = static_check_host_capabilities()
        .get("dashboard")
        .and_then(Value::as_array)
        .map(|ops| {
            ops.iter()
                .filter_map(Value::as_str)
                .filter(|op| !serves_dashboard_op(op))
                .map(|op| format!("dashboard_{op}"))
                .collect()
        })
        .unwrap_or_default();
    names.sort();
    names
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// bc#5111 row 3: when the host does not serve the `dashboard` capability,
    /// EVERY canonical dashboard op must be pruned — derived from the manifest,
    /// so a newly added dashboard op is covered automatically rather than needing
    /// a hand-listed set kept in sync.
    #[test]
    fn a_host_without_dashboard_prunes_the_whole_family() {
        let supported = json!({ "interaction": ["ask"], "workspace": ["project_root"] });
        let unavailable = unavailable_dashboard_tools(&supported);

        let ops = static_check_host_capabilities()["dashboard"]
            .as_array()
            .expect("canonical dashboard ops");
        assert!(!ops.is_empty(), "canonical dashboard ops must be non-empty");
        for op in ops {
            let tool = format!("dashboard_{}", op.as_str().expect("op string"));
            assert!(unavailable.contains(&tool), "{tool} must be pruned");
        }
        assert_eq!(
            unavailable.len(),
            ops.len(),
            "only the dashboard family is pruned; got {unavailable:?}"
        );

        // Sorted output, and never a non-dashboard tool (ask_user / emit_plan are
        // served or pipeline-intercepted, so they must never appear here).
        let mut sorted = unavailable.clone();
        sorted.sort();
        assert_eq!(unavailable, sorted, "output must be sorted");
        assert!(unavailable.iter().all(|t| t.starts_with("dashboard_")));
    }

    /// A host that DOES serve some dashboard ops prunes only the ones it lacks —
    /// the derivation is a genuine intersection against the runtime surface, not
    /// an all-or-nothing family drop.
    #[test]
    fn only_the_unserved_ops_are_pruned() {
        let supported = json!({ "dashboard": ["get_state", "write_bulletin"] });
        let unavailable = unavailable_dashboard_tools(&supported);
        assert!(!unavailable.contains(&"dashboard_get_state".to_string()));
        assert!(!unavailable.contains(&"dashboard_write_bulletin".to_string()));
        assert!(unavailable.contains(&"dashboard_create_task".to_string()));

        // A host that serves every op prunes nothing.
        let ops: Vec<Value> = static_check_host_capabilities()["dashboard"]
            .as_array()
            .expect("dashboard ops")
            .clone();
        let full = json!({ "dashboard": ops });
        assert!(unavailable_dashboard_tools(&full).is_empty());
    }
}
