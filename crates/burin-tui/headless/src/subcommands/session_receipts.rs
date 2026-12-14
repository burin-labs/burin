//! Mutation receipts for the `sessions` commands the pinned Harn binary
//! performs on Burin's behalf.
//!
//! `sessions export` and `sessions import` are harn-delegated: Burin builds an
//! argument vector and `harn_driver::run_native` shells out. #6472 measured
//! both writing exactly one durable file each — a bundle, and a run record at
//! `.harn-runs/imported/<session-id>.json` — with nothing recording either.
//!
//! Burin does not predict those paths. Harn reports the path it wrote on
//! stdout, and [`written_path`] reads it back out of Harn's own result, so the
//! receipt digests the file Harn says it wrote rather than a path Burin
//! guessed from a layout convention it does not own.

use anyhow::Result;
use serde_json::Value;

/// Record a `sessions` mutation that the pinned Harn binary performs.
pub(super) fn record_delegated_session_mutation(
    project_root: &str,
    action: &str,
    target_kind: &str,
    target_id: &str,
    run: impl FnOnce() -> Result<Value>,
) -> Result<Value> {
    burin_tui_util::mutation_receipt::record_mutation(
        std::path::Path::new(project_root),
        burin_tui_util::mutation_receipt::MutationIntent {
            subsystem: "sessions",
            action,
            target_kind,
            target_id,
            scope: "project",
        },
        burin_tui_util::mutation_receipt::ArtifactPlan::Deferred,
        |discovered| {
            let value = run()?;
            if let Some(path) = written_path(project_root, &value) {
                discovered.push(path);
            }
            Ok(value)
        },
    )
}

/// The path a delegated `harn session` command reports having written.
///
/// The native command prints the path on stdout, which `run_native` surfaces
/// either as a bare JSON string or inside a raw command payload. A non-zero
/// exit reports no path: there is nothing to digest, and an empty string must
/// never be resolved into the project root itself.
pub(super) fn written_path(project_root: &str, value: &Value) -> Option<std::path::PathBuf> {
    if value.get("exit_code").and_then(Value::as_i64).unwrap_or(0) != 0 {
        return None;
    }
    let reported = match value {
        Value::String(text) => text.as_str(),
        _ => value.get("stdout").and_then(Value::as_str)?,
    }
    .trim();
    if reported.is_empty() {
        return None;
    }
    let path = std::path::Path::new(reported);
    let resolved = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::path::Path::new(project_root).join(path)
    };
    // `harn session import` reports `./.harn-runs/...`; a ledger an auditor
    // compares paths in should not carry the `/./`.
    Some(resolved.components().collect())
}

#[cfg(test)]
/// The delegated-mutation receipt digests whatever `written_path` returns,
/// so every way this can be wrong is a way the ledger can lie: a path from
/// a failed run, a path invented out of empty stdout, or a relative path
/// resolved against the wrong root.
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_the_path_out_of_both_result_shapes() {
        // `harn session export` prints the bundle path; `run_native`
        // surfaces it as a bare string when stdout parses as JSON, and
        // inside a raw payload when it does not.
        assert_eq!(
            written_path("/proj", &json!("/tmp/bundle.harnpack")),
            Some(std::path::PathBuf::from("/tmp/bundle.harnpack"))
        );
        assert_eq!(
            written_path(
                "/proj",
                &json!({ "exit_code": 0, "stdout": "/tmp/bundle.harnpack", "stderr": "" })
            ),
            Some(std::path::PathBuf::from("/tmp/bundle.harnpack"))
        );
    }

    /// `harn session import` reports a project-relative path, with a `./`
    /// prefix that must not survive into the ledger.
    #[test]
    fn resolves_a_relative_path_against_the_project_root() {
        assert_eq!(
            written_path(
                "/proj",
                &json!({
                    "exit_code": 0,
                    "stdout": "./.harn-runs/imported/3695daf5.json",
                    "stderr": ""
                })
            ),
            Some(std::path::PathBuf::from(
                "/proj/.harn-runs/imported/3695daf5.json"
            ))
        );
    }

    /// A failed delegate wrote nothing. Digesting anything here would
    /// attach a real digest to a mutation that never happened.
    #[test]
    fn a_failed_command_names_no_artifact() {
        assert_eq!(
            written_path(
                "/proj",
                &json!({
                    "exit_code": 1,
                    "stdout": "",
                    "stderr": "error: failed to read session bundle"
                })
            ),
            None
        );
    }

    /// Empty stdout must not resolve to the project root itself — that
    /// would make every such receipt claim the whole checkout as its
    /// artifact, and the state would read `unobserved: is a directory`.
    #[test]
    fn empty_output_names_no_artifact() {
        assert_eq!(
            written_path(
                "/proj",
                &json!({ "exit_code": 0, "stdout": "", "stderr": "" })
            ),
            None
        );
        assert_eq!(
            written_path(
                "/proj",
                &json!({ "exit_code": 0, "stdout": "   \n", "stderr": "" })
            ),
            None
        );
        assert_eq!(written_path("/proj", &json!({ "error": "boom" })), None);
    }
}
