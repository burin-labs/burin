//! `permission.request` — Burin command-policy consent gate.
//!
//! Returns `{ approved: bool, reason: string }`, matching the Swift IDE host.
//! Interactive TUI sessions park this on the approval modal via the runtime
//! loop (`NeedsUi`); headless AutoApprove/DenyAll resolve here.

use std::path::Path;

use burin_tui_protocol::{HostResponse, JSONRPC_METHOD_NOT_FOUND};
use burin_tui_util::json::str_field;
use serde_json::{json, Value};

use crate::command_consent_policy::{envelope_verdict, EnvelopeVerdict, EscapingLabelPolicy};
use crate::run_floor::{floor_denial_for_run, is_run_like_tool};
use crate::{CommandConsentPolicy, ForwardedAsk, ForwardedDecision, PermissionPolicy};

pub(crate) fn dispatch(
    op: &str,
    args: &Value,
    policy: &PermissionPolicy,
    consent: &CommandConsentPolicy,
    project_root: &Path,
) -> HostResponse {
    if op != "request" {
        return HostResponse::Err {
            code: JSONRPC_METHOD_NOT_FOUND,
            message: format!("host operation 'permission.{op}' is not supported"),
        };
    }
    let command = str_field(args, "command");
    if command.trim().is_empty() {
        return HostResponse::Ok(json!({
            "approved": false,
            "reason": "empty command is not approvable",
        }));
    }
    let tool = {
        let tool = str_field(args, "tool");
        if tool.is_empty() {
            "run".to_string()
        } else {
            tool.to_string()
        }
    };
    let raw_input = json!({ "command": command });
    if is_run_like_tool(&tool) {
        if let Some(reason) = floor_denial_for_run(&raw_input, project_root) {
            return HostResponse::Ok(json!({
                "approved": false,
                "reason": reason,
            }));
        }
    }
    // The authorized-workspace envelope answers BEFORE the permission policy,
    // and only after the catastrophic floor above has had its say. The operator
    // already said yes to this run's envelope; a deterministic risk label is not
    // a rule singling this command out for review, so refusing it here would
    // refuse work the run was authorized to do. Labels that escape the workspace
    // still get a no, and it names them.
    if let CommandConsentPolicy::AuthorizedWorkspace(escaping) = consent {
        return match envelope_verdict(&risk_labels(args)) {
            EnvelopeVerdict::Approved => HostResponse::Ok(json!({
                "approved": true,
                "reason": "inside the authorized workspace envelope",
            })),
            // The escape is recorded either way. The only question the typed
            // policy settles is whether it also stops the command.
            EnvelopeVerdict::Escaped(labels) => match escaping {
                EscapingLabelPolicy::AllowWithReceipt => HostResponse::Ok(json!({
                    "approved": true,
                    "reason": format!(
                        "outside the authorized workspace envelope: {labels}; \
                         allowed because the operator authorized this run and is \
                         not present to answer",
                    ),
                })),
                EscapingLabelPolicy::Refuse => HostResponse::Ok(json!({
                    "approved": false,
                    "reason": format!(
                        "outside the authorized workspace envelope: {labels}",
                    ),
                })),
            },
        };
    }
    match policy {
        PermissionPolicy::AutoApprove => HostResponse::Ok(json!({
            "approved": true,
            "reason": "auto-approved by host policy",
        })),
        PermissionPolicy::DenyAll(reason) => HostResponse::Ok(json!({
            "approved": false,
            "reason": reason,
        })),
        PermissionPolicy::NeedsUi(_) => {
            // Safety net: the interactive loop must park this request as a
            // modal before pumping. If that path is bypassed, fail closed
            // with an honest reason (never claim the host is missing).
            HostResponse::Ok(json!({
                "approved": false,
                "reason": "approval UI required but was not shown",
            }))
        }
        PermissionPolicy::Forward(forwarder) => {
            match forwarder.forward(ForwardedAsk {
                kind: "command",
                tool: Some(tool),
                tool_call_id: None,
                raw_input: Some(raw_input),
                person_only: None,
            }) {
                ForwardedDecision::AllowOnce => HostResponse::Ok(json!({
                    "approved": true,
                    "reason": "approved by the run's controller",
                })),
                ForwardedDecision::Deny(reason) => HostResponse::Ok(json!({
                    "approved": false,
                    "reason": reason,
                })),
            }
        }
        PermissionPolicy::Custom(f) => {
            let decision = f(Some(&tool), Some(&raw_input));
            // Custom policies may return ACP outcome or consent shape.
            if let Some(approved) = decision.get("approved").and_then(Value::as_bool) {
                return HostResponse::Ok(json!({
                    "approved": approved,
                    "reason": decision.get("reason").and_then(Value::as_str).unwrap_or(
                        if approved { "approved" } else { "denied" }
                    ),
                }));
            }
            let outcome = decision
                .pointer("/outcome/outcome")
                .and_then(Value::as_str)
                .unwrap_or("cancelled");
            let approved = outcome == "selected";
            HostResponse::Ok(json!({
                "approved": approved,
                "reason": if approved {
                    "approved"
                } else {
                    "denied by policy"
                },
            }))
        }
    }
}

/// The risk labels Harn's command policy attached to this request. Absent or
/// malformed reads as none, which the envelope treats as "no hazard named".
fn risk_labels(args: &Value) -> Vec<String> {
    args.get("risk_labels")
        .and_then(Value::as_array)
        .map(|labels| {
            labels
                .iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|label| !label.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::BurinHostResponder;
    use burin_tui_protocol::HostResponder;
    use tempfile::TempDir;

    fn host_call(r: &BurinHostResponder, name: &str, args: Value) -> Value {
        match r.respond("host/call", &json!({ "name": name, "args": args })) {
            HostResponse::Ok(v) => v,
            other => panic!("expected Ok for {name}, got {other:?}"),
        }
    }

    #[test]
    fn permission_request_auto_approves_safe_commands() {
        let dir = TempDir::new().unwrap();
        let r = BurinHostResponder::with_config(
            dir.path().to_path_buf(),
            crate::HostConfig {
                permission_policy: PermissionPolicy::AutoApprove,
                ..Default::default()
            },
        );
        let result = host_call(
            &r,
            "permission.request",
            json!({
                "tool": "run",
                "command": "git status --short",
                "reason": "inspect working tree",
            }),
        );
        assert_eq!(result["approved"], json!(true));
        assert!(result["reason"].as_str().unwrap().contains("auto-approved"));
    }

    /// The eval lane's own argv is `burin agent --approve auto`, which authorizes
    /// the run envelope up front and then installs `PermissionPolicy::DenyAll`
    /// for a raised `ask`. A harn command-policy risk label is not a raised
    /// `ask` — nobody singled that command out for review — but it lands on the
    /// same wall, and the run is refused work it was already authorized to do.
    #[test]
    fn an_authorized_envelope_approves_a_workspace_confined_risk_label() {
        let dir = TempDir::new().unwrap();
        let r = BurinHostResponder::with_config(
            dir.path().to_path_buf(),
            crate::HostConfig {
                // Byte-identical to `permission_policy_for(Some("auto"))`.
                permission_policy: PermissionPolicy::DenyAll(
                    "approval_unavailable: a permission rule asked for approval and this host \
                     cannot obtain one."
                        .to_string(),
                ),
                command_consent: CommandConsentPolicy::AuthorizedWorkspace(
                    EscapingLabelPolicy::Refuse,
                ),
                ..Default::default()
            },
        );
        let result = host_call(
            &r,
            "permission.request",
            json!({
                "tool": "run",
                "command": "cargo test --offline",
                "risk_labels": ["execution_semantics_unresolved"],
                "reason": "command execution semantics could not be resolved",
            }),
        );
        assert_eq!(
            result["approved"],
            json!(true),
            "an authorized envelope must not refuse a workspace-confined label: {}",
            result["reason"]
        );
    }

    /// The other edge, and the reason the envelope is a registry rather than a
    /// blanket yes: a label whose effect leaves the workspace is still refused,
    /// and the refusal names the label so the run abort can say what escaped.
    #[test]
    fn an_authorized_envelope_still_refuses_a_label_that_escapes_the_workspace() {
        let dir = TempDir::new().unwrap();
        let r = BurinHostResponder::with_config(
            dir.path().to_path_buf(),
            crate::HostConfig {
                command_consent: CommandConsentPolicy::AuthorizedWorkspace(
                    EscapingLabelPolicy::Refuse,
                ),
                ..Default::default()
            },
        );
        let result = host_call(
            &r,
            "permission.request",
            json!({
                "tool": "run",
                "command": "sudo apt-get install cowsay",
                "risk_labels": ["sudo", "package_install"],
                "reason": "elevated privileges",
            }),
        );
        assert_eq!(result["approved"], json!(false));
        assert!(
            result["reason"].as_str().unwrap().contains("sudo"),
            "the refusal must name the label that escaped: {}",
            result["reason"]
        );
    }

    /// The envelope is opt-in. Every surface that did not ask for it — the
    /// interactive TUI above all — keeps answering exactly as it did.
    #[test]
    fn without_the_envelope_the_permission_policy_still_answers() {
        let dir = TempDir::new().unwrap();
        let r = BurinHostResponder::with_config(
            dir.path().to_path_buf(),
            crate::HostConfig {
                permission_policy: PermissionPolicy::DenyAll("no human here".to_string()),
                ..Default::default()
            },
        );
        let result = host_call(
            &r,
            "permission.request",
            json!({
                "tool": "run",
                "command": "cargo test --offline",
                "risk_labels": ["execution_semantics_unresolved"],
            }),
        );
        assert_eq!(result["approved"], json!(false));
        assert_eq!(result["reason"], json!("no human here"));
    }

    #[test]
    fn permission_request_empty_command_fails_closed() {
        let dir = TempDir::new().unwrap();
        let r = BurinHostResponder::new(dir.path().to_path_buf());
        let result = host_call(
            &r,
            "permission.request",
            json!({ "tool": "run", "command": "  " }),
        );
        assert_eq!(result["approved"], json!(false));
        assert!(result["reason"].as_str().unwrap().contains("empty"));
    }
}
