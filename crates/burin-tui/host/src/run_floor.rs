//! Catastrophic-command floor helpers for run-like permission requests.

use std::path::Path;

use serde_json::{json, Value};

/// True for the agent shell-execution tool. The permission request's tool name
/// is harn's display title; `run` is the canonical agent run tool, and
/// `process.exec` is the underlying host capability, so accept both.
pub(crate) fn is_run_like_tool(tool_name: &str) -> bool {
    matches!(
        tool_name,
        "run" | "process.exec" | "process_exec" | "command_run"
    )
}

const BOOTSTRAP_PROJECT_WIPE_REASON: &str =
    "direct recursive deletion of the project root is blocked by the pre-runtime safety floor";

/// The deliberately tiny pre-runtime floor for a permission request.
///
/// The canonical Harn VM scanner runs before consent and owns every generic
/// parser and catastrophic rule. This Harn-free host adapter can also serve an
/// external runtime during bootstrap, so it retains one sentinel for a direct,
/// resolved `rm -rf` of the current workspace. It intentionally does not parse
/// wrappers, chains, quoting, absolute paths, git, devices, or redirects; those
/// belong to Harn and are pinned by `fixtures/destructive-command-matrix.json`.
pub(crate) fn floor_denial_for_run(raw_input: &Value, _project_root: &Path) -> Option<String> {
    let owned;
    let tokens: Vec<&str> = if let Some(command) = raw_input.get("command").and_then(Value::as_str)
    {
        command.split_ascii_whitespace().collect()
    } else {
        let argv = raw_input.get("argv").and_then(Value::as_array)?;
        owned = argv
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect::<Vec<_>>();
        owned.iter().map(String::as_str).collect()
    };
    direct_project_wipe(&tokens).then(|| BOOTSTRAP_PROJECT_WIPE_REASON.to_string())
}

fn direct_project_wipe(tokens: &[&str]) -> bool {
    if tokens.first().and_then(|token| token.rsplit('/').next()) != Some("rm") {
        return false;
    }
    let mut recursive = false;
    let mut force = false;
    let mut targets = Vec::new();
    for token in &tokens[1..] {
        if *token == "--" {
            return false;
        }
        if token.starts_with('-') && *token != "-" && targets.is_empty() {
            recursive |= token.contains('r') || token.contains('R') || *token == "--recursive";
            force |= token.contains('f') || *token == "--force";
        } else {
            targets.push(*token);
        }
    }
    recursive
        && force
        && targets
            .iter()
            .any(|target| matches!(*target, "." | "./" | "*" | "./*"))
}

/// The canonical `cancelled` permission outcome, carrying the floor reason in a
/// vendor `_meta` slot so the surface can explain the hard denial.
pub(crate) fn permission_floor_denied(reason: &str) -> Value {
    json!({
        "outcome": { "outcome": "cancelled" },
        "_meta": {
            "burin": {
                "safetyFloor": {
                    "blocked": true,
                    "reason": format!(
                        "blocked: {reason} — this is a hard safety floor and applies in every \
                         approval mode (including full-auto and headless)."
                    )
                }
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Matrix {
        cases: Vec<Case>,
    }

    #[derive(Deserialize)]
    struct Case {
        command: String,
        #[serde(default)]
        bootstrap: bool,
    }

    #[test]
    fn bootstrap_floor_is_the_matrix_declared_pre_runtime_subset() {
        let root = Path::new("/home/dev/project");
        let matrix: Matrix = serde_json::from_str(include_str!(
            "../../fixtures/destructive-command-matrix.json"
        ))
        .expect("valid destructive command matrix");

        for case in matrix.cases {
            assert_eq!(
                floor_denial_for_run(&json!({"command": case.command}), root).is_some(),
                case.bootstrap,
                "bootstrap ownership disagrees with the shared matrix for {:?}",
                case.command
            );
        }
    }
}
