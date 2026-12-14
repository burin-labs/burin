//! Session export / redaction-preview over Harn's one sanitizer.
//!
//! Preview is a dry-run of `harn session export` for run records. A sanitized
//! session bundle is returned unchanged so preview-of-export is a no-op and
//! every already-recorded blank stays in `redaction.entries`.

use anyhow::Result;
use serde_json::Value;
use std::path::Path;

use burin_tui_util::session_bundle_redaction::{
    classify_session_document, deny_export_of_session_bundle, embedded_run_record,
    malformed_redaction_entries, plan_redaction_preview, read_session_document,
    unledgered_content_blanks, PreviewPlan, SessionDocumentKind,
};

use super::session_receipts::record_delegated_session_mutation;
use crate::cli::SessionsArgs;
use burin_tui_util::harn_driver::usage_err;

pub(super) fn run_session_export(
    project_root: &str,
    args: &SessionsArgs,
    redaction_preview: bool,
) -> Result<Value> {
    let target = args.target.as_deref().ok_or_else(|| {
        usage_err("sessions export requires a session id, id prefix, or run-record JSON path.")
    })?;
    let run_record = super::session_runs::resolve_run_record(project_root, target)?;
    if redaction_preview {
        if let Some(preview) = preview_existing_document(&run_record)? {
            return Ok(preview);
        }
    } else if let Some(kind) = classify_existing_document(&run_record)? {
        deny_export_of_session_bundle(&kind)?;
    }

    let mut harn_args = vec![
        "session".to_string(),
        "export".to_string(),
        run_record.to_string_lossy().into_owned(),
    ];
    if let Some(mode) = args.mode.as_deref() {
        match mode {
            "sanitized" => {}
            "local" => harn_args.push("--local".to_string()),
            "replay-only" | "replay_only" => harn_args.push("--replay-only".to_string()),
            other => {
                return Err(usage_err(&format!(
                    "unsupported sessions export mode \"{other}\"; use sanitized, local, or replay-only."
                )));
            }
        }
    }
    if args.rest.iter().any(|arg| arg == "--include-attachments") {
        harn_args.push("--include-attachments".to_string());
    }
    if !redaction_preview {
        if let Some(out) = args.out.as_deref() {
            harn_args.extend(["--out".to_string(), out.to_string()]);
        }
    }
    // A redaction preview writes nothing; only a real export produces a bundle.
    if redaction_preview {
        return burin_tui_util::harn_driver::run_native(project_root, &harn_args, false);
    }
    record_delegated_session_mutation(
        project_root,
        "session.export",
        "session-bundle",
        target,
        || burin_tui_util::harn_driver::run_native(project_root, &harn_args, false),
    )
}

fn classify_existing_document(path: &Path) -> Result<Option<SessionDocumentKind>> {
    if !path.is_file() {
        return Ok(None);
    }
    let value = read_session_document(path)?;
    Ok(Some(classify_session_document(&value)?))
}

fn preview_existing_document(path: &Path) -> Result<Option<Value>> {
    if !path.is_file() {
        return Ok(None);
    }
    let value = read_session_document(path)?;
    match plan_redaction_preview(&value)? {
        PreviewPlan::Identity => {
            if let Some(gap) = malformed_redaction_entries(&value).into_iter().next() {
                return Err(usage_err(&format!(
                    "session bundle redaction ledger is malformed at {gap}"
                )));
            }
            if let Some(gap) = unledgered_content_blanks(&value, &value).into_iter().next() {
                return Err(usage_err(&format!(
                    "session bundle redaction ledger is missing {path}",
                    path = gap.path
                )));
            }
            Ok(Some(value))
        }
        PreviewPlan::Sanitize => {
            if matches!(
                classify_session_document(&value)?,
                SessionDocumentKind::SessionBundle { .. }
            ) {
                let run_record = embedded_run_record(&value)?;
                return sanitize_embedded_run_record(path, run_record);
            }
            Ok(None)
        }
    }
}

fn sanitize_embedded_run_record(bundle_path: &Path, run_record: &Value) -> Result<Option<Value>> {
    let temp = std::env::temp_dir().join(format!(
        "burin-preview-run-{}-{}.json",
        std::process::id(),
        bundle_path
            .file_stem()
            .and_then(|name| name.to_str())
            .unwrap_or("session")
    ));
    std::fs::write(
        &temp,
        serde_json::to_string_pretty(run_record)
            .map_err(|error| usage_err(&format!("failed to stage embedded run record: {error}")))?,
    )?;
    let project_root = bundle_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .to_string_lossy();
    let result = burin_tui_util::harn_driver::run_native(
        &project_root,
        &[
            "session".to_string(),
            "export".to_string(),
            temp.to_string_lossy().into_owned(),
        ],
        false,
    );
    let _ = std::fs::remove_file(&temp);
    result.map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::SessionsArgs;
    use serde_json::json;
    use std::fs;

    fn temp_project(name: &str) -> burin_tui_util::test_dir::TestDir {
        burin_tui_util::test_dir::TestDir::new(&format!("burin-session-export-{name}-"))
    }

    fn write_json(path: &Path, value: &Value) {
        fs::write(path, serde_json::to_string_pretty(value).expect("json")).expect("write");
    }

    fn sanitized_bundle() -> Value {
        json!({
            "_type": "harn_session_bundle",
            "schema_version": 1,
            "bundle_id": "bundle-run-1",
            "source": {
                "kind": "run_record",
                "run_record_id": "run-1",
                "workflow_id": "wf",
                "task": "Goal: ship a small feature end-to-end",
                "status": "completed",
                "persisted_path": "[redacted]"
            },
            "transcript": {
                "sections": [{"id": "run", "messages": [{"role": "user", "content": "ship"}]}]
            },
            "tools": {"calls": [{"tool_name": "read_file"}]},
            "replay": {"run_record": {"_type": "run_record", "id": "run-1"}},
            "redaction": {
                "mode": "sanitized",
                "policy": "harn_vm::redact::RedactionPolicy::default+session_bundle_local_paths",
                "placeholder": "[redacted]",
                "entries": [{
                    "path": "$.source.persisted_path",
                    "class": "sensitive_field",
                    "action": "replaced",
                    "replacement": "[redacted]"
                }]
            }
        })
    }

    #[test]
    fn redaction_preview_of_sanitized_bundle_is_a_noop() {
        let root = temp_project("preview-identity");
        let bundle_path = root.join("sess.bundle.json");
        let bundle = sanitized_bundle();
        write_json(&bundle_path, &bundle);
        let preview = run_session_export(
            root.to_str().unwrap(),
            &SessionsArgs {
                action: "redaction-preview".into(),
                target: Some(bundle_path.to_string_lossy().into_owned()),
                ..SessionsArgs::default()
            },
            true,
        )
        .expect("preview");
        assert_eq!(preview["source"]["task"], bundle["source"]["task"]);
        assert_eq!(preview["source"]["status"], bundle["source"]["status"]);
        assert_eq!(
            preview["source"]["run_record_id"],
            bundle["source"]["run_record_id"]
        );
        assert_eq!(preview["tools"]["calls"].as_array().map(Vec::len), Some(1));
        assert_eq!(
            preview["transcript"]["sections"][0]["messages"]
                .as_array()
                .map(Vec::len),
            Some(1)
        );
        assert_eq!(preview["redaction"]["mode"], "sanitized");
        assert_eq!(
            preview["redaction"]["entries"].as_array().map(Vec::len),
            Some(1)
        );
        assert!(unledgered_content_blanks(&bundle, &preview).is_empty());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn export_of_a_session_bundle_is_denied() {
        let root = temp_project("export-denied");
        let bundle_path = root.join("sess.bundle.json");
        write_json(&bundle_path, &sanitized_bundle());
        let error = run_session_export(
            root.to_str().unwrap(),
            &SessionsArgs {
                action: "export".into(),
                target: Some(bundle_path.to_string_lossy().into_owned()),
                ..SessionsArgs::default()
            },
            false,
        )
        .expect_err("denied");
        assert!(error.to_string().contains("not a session bundle"));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn missing_target_is_rejected() {
        let error = run_session_export(
            "/tmp",
            &SessionsArgs {
                action: "redaction-preview".into(),
                target: None,
                ..SessionsArgs::default()
            },
            true,
        )
        .expect_err("missing");
        assert!(error.to_string().contains("requires a session id"));
    }

    #[test]
    fn malformed_json_is_rejected() {
        let root = temp_project("malformed");
        let path = root.join("broken.json");
        fs::write(&path, "not-json").expect("write");
        let error = run_session_export(
            root.to_str().unwrap(),
            &SessionsArgs {
                action: "redaction-preview".into(),
                target: Some(path.to_string_lossy().into_owned()),
                ..SessionsArgs::default()
            },
            true,
        )
        .expect_err("malformed");
        assert!(error.to_string().contains("not valid JSON"));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn missing_path_is_rejected() {
        let root = temp_project("missing-file");
        let error = run_session_export(
            root.to_str().unwrap(),
            &SessionsArgs {
                action: "redaction-preview".into(),
                target: Some("does-not-exist.json".into()),
                ..SessionsArgs::default()
            },
            true,
        )
        .expect_err("missing");
        assert!(error.to_string().contains("does not exist"));
        let _ = fs::remove_dir_all(&root);
    }
}
