//! `sessions retention | sweep | clear`: the headless projection of local
//! history retention. Policy lives in `burin_tui_util::history_retention`;
//! this module only parses the CLI shape and renders the receipt.

use std::time::SystemTime;

use anyhow::Result;
use burin_tui_util::harn_driver::usage_err;
use burin_tui_util::history_retention;
use serde_json::{json, Value};

use crate::cli::SessionsArgs;

/// `sessions retention [days|forever]`: show the window, or persist a new one
/// to `tui.history.retentionDays`. The next session start applies it.
pub(super) fn run_retention(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    let config = match args.target.as_deref() {
        None => history_retention::load(),
        Some(raw) => {
            let days = history_retention::parse_retention_days(raw).map_err(|m| usage_err(&m))?;
            history_retention::update(|config| config.retention_days = days)?
        }
    };
    Ok(json!({
        "retentionDays": config.retention_days,
        "enabled": config.is_enabled(),
        "summary": history_retention::describe_status(project_root, &config),
        "lastReceipt": history_retention::read_receipt(project_root).map(receipt_value),
    }))
}

/// `sessions sweep`: apply the configured window now and report the receipt.
/// `--keep` names chats that someone has open.
pub(super) fn run_sweep(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    let receipt = history_retention::sweep_project_keeping(
        project_root,
        &history_retention::load(),
        SystemTime::now(),
        &args.keep,
    );
    Ok(receipt_value(receipt))
}

/// `sessions clear --yes`: remove the project's whole local history. Refuses
/// without `--yes`, and then names what would go.
pub(super) fn run_clear(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    if !args.yes {
        return Err(usage_err(&burin_tui_util::localized_format!(
            "sessions clear removes every saved session in this project, along with {}. It cannot be undone. {} {} Re-run with --yes to confirm.",
            history_retention::cleared_with_sessions(),
            history_retention::clear_reaches_open_conversations(project_root),
            history_retention::clear_keeps_checkpoints()
        )));
    }
    let receipt = history_retention::clear_project(project_root, None, SystemTime::now());
    Ok(receipt_value(receipt))
}

fn receipt_value(receipt: history_retention::RetentionReceipt) -> Value {
    let mut value = serde_json::to_value(&receipt).unwrap_or(Value::Null);
    if let Some(object) = value.as_object_mut() {
        object.insert("summary".to_string(), Value::String(receipt.summary()));
    }
    value
}

#[cfg(test)]
mod tests {
    use super::super::run_sessions;
    use crate::cli::SessionsArgs;

    #[test]
    fn sessions_clear_refuses_without_yes_and_removes_nothing() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path().to_string_lossy().into_owned();
        let spooled = dir.path().join(".burin/tool-results/keep.txt");
        std::fs::create_dir_all(spooled.parent().unwrap()).unwrap();
        std::fs::write(&spooled, "kept").unwrap();

        let err = run_sessions(
            &root,
            &SessionsArgs {
                action: "clear".into(),
                ..SessionsArgs::default()
            },
        )
        .expect_err("clear without --yes must refuse");
        for named in [
            "--yes",
            "/feedback",
            "pasted text",
            "refused edits",
            "Checkpoints stay",
            "open in another terminal window",
        ] {
            assert!(err.to_string().contains(named), "{named}: {err}");
        }
        assert!(spooled.exists(), "a refused clear must not remove anything");

        let value = run_sessions(
            &root,
            &SessionsArgs {
                action: "clear".into(),
                yes: true,
                ..SessionsArgs::default()
            },
        )
        .expect("clear --yes");
        assert_eq!(value["outcome"], "cleared");
        assert!(value["summary"]
            .as_str()
            .unwrap()
            .starts_with("local history cleared"));
        assert!(!spooled.exists());
    }

    #[test]
    fn sessions_retention_rejects_a_bad_window_before_touching_config() {
        let err = run_sessions(
            "/tmp",
            &SessionsArgs {
                action: "retention".into(),
                target: Some("soon".into()),
                ..SessionsArgs::default()
            },
        )
        .expect_err("not a window");
        assert!(err.to_string().contains("[usage]"), "{err}");
        assert!(err.to_string().contains("forever"), "{err}");
    }

    #[test]
    fn sessions_sweep_reports_a_receipt_with_a_summary() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path().to_string_lossy().into_owned();
        let value = run_sessions(
            &root,
            &SessionsArgs {
                action: "sweep".into(),
                ..SessionsArgs::default()
            },
        )
        .expect("sweep");
        assert!(
            matches!(
                value["outcome"].as_str(),
                Some("nothing_to_do" | "disabled")
            ),
            "{value}"
        );
        assert!(value["summary"]
            .as_str()
            .unwrap()
            .starts_with("history retention"));
    }

    #[test]
    fn retention_status_projects_the_last_receipt_through_the_cli_schema() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path().to_string_lossy().into_owned();
        run_sessions(
            &root,
            &SessionsArgs {
                action: "sweep".into(),
                ..SessionsArgs::default()
            },
        )
        .expect("seed sweep receipt");

        let value = run_sessions(
            &root,
            &SessionsArgs {
                action: "retention".into(),
                ..SessionsArgs::default()
            },
        )
        .expect("retention status");
        let receipt = &value["lastReceipt"];
        assert_eq!(receipt["schema_version"], 1);
        assert_eq!(receipt["project_root"], root);
        assert!(receipt["summary"]
            .as_str()
            .is_some_and(|summary| summary.starts_with("history retention")));
    }
}
