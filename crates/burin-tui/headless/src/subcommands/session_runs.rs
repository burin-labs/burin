//! Thin saved-session adapter over Harn-owned run reporting and review.

use std::process::Output;

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use crate::cli::SessionsArgs;
use crate::command_error::CommandError;
use crate::exit;

pub(super) fn run_report(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    validate_controls(args, false)?;
    let harn_args = report_args(project_root, args)?;
    let output = burin_tui_util::harn_driver::run_native_output(project_root, &harn_args)?;
    harn_json_output(output, "harn runs report")
}

pub(super) fn run_review(project_root: &str, args: &SessionsArgs) -> Result<Value> {
    validate_controls(args, true)?;
    let run_record = run_record_for_args(project_root, args)?;
    let mut review_args = vec![
        "runs".to_string(),
        "review".to_string(),
        "--run-record".to_string(),
        run_record.to_string_lossy().into_owned(),
    ];
    if let Some(events_db) = args.events_db.as_deref() {
        review_args.extend(["--events-db".to_string(), events_db.to_string()]);
    }
    if let Some(rubric) = args.rubric.as_deref() {
        review_args.extend(["--rubric".to_string(), rubric.to_string()]);
    }
    if let Some(model) = args.model.as_deref() {
        review_args.extend(["--model".to_string(), model.to_string()]);
    }
    let review = burin_tui_util::harn_driver::run_native_output(project_root, &review_args)?;
    harn_json_output(review, "harn runs review")
}

pub(super) fn reject_controls_for_other_action(args: &SessionsArgs) -> Result<()> {
    if args.events_db.is_some() || args.rubric.is_some() || args.model.is_some() {
        return Err(super::selfcontained::usage_err(
            "--events-db, --rubric, and --model are only supported by sessions report/review.",
        ));
    }
    Ok(())
}

fn validate_controls(args: &SessionsArgs, review: bool) -> Result<()> {
    if args.out.is_some() || args.mode.is_some() || !args.rest.is_empty() {
        return Err(super::selfcontained::usage_err(
            "sessions report/review accepts only --events-db, --rubric, and --model; use shell redirection to save JSON output.",
        ));
    }
    if !review && (args.rubric.is_some() || args.model.is_some()) {
        return Err(super::selfcontained::usage_err(
            "--rubric and --model are only supported by sessions review.",
        ));
    }
    Ok(())
}

fn report_args(project_root: &str, args: &SessionsArgs) -> Result<Vec<String>> {
    let run_record = run_record_for_args(project_root, args)?;
    let mut harn_args = vec![
        "runs".to_string(),
        "report".to_string(),
        run_record.to_string_lossy().into_owned(),
    ];
    if let Some(events_db) = args.events_db.as_deref() {
        harn_args.extend(["--events-db".to_string(), events_db.to_string()]);
    }
    Ok(harn_args)
}

fn run_record_for_args(project_root: &str, args: &SessionsArgs) -> Result<std::path::PathBuf> {
    let target = args.target.as_deref().ok_or_else(|| {
        super::selfcontained::usage_err(
            "sessions report/review requires a session id, id prefix, or run-record JSON path.",
        )
    })?;
    resolve_run_record(project_root, target)
}

pub(super) fn resolve_run_record(project_root: &str, target: &str) -> Result<std::path::PathBuf> {
    let direct = resolve_project_path(project_root, target);
    if direct.exists() {
        return Ok(direct);
    }
    if target.ends_with(".json")
        || target.contains('/')
        || target.contains('\\')
        || target.starts_with('.')
    {
        return Err(anyhow!(
            "run-record path {} does not exist",
            direct.display()
        ));
    }
    let entry = burin_tui_util::session_commands::resolve_session_target(project_root, target)?;
    Ok(burin_tui_util::session_catalog::require_project_run_record(
        project_root,
        &entry,
    )?)
}

fn resolve_project_path(project_root: &str, raw: &str) -> std::path::PathBuf {
    let path = std::path::Path::new(raw);
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::path::Path::new(project_root).join(path)
    }
}

/// Preserve Harn's structured document on success and structured error on
/// failure. Plain text gets only the generic headless error envelope.
fn harn_json_output(output: Output, command: &str) -> Result<Value> {
    let code = output.status.code().unwrap_or(exit::ERROR);
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    let parsed = [stdout.trim(), stderr.trim()]
        .into_iter()
        .filter(|text| !text.is_empty())
        .find_map(|text| serde_json::from_str::<Value>(text).ok());
    let parsed_json = parsed.is_some();
    let value = parsed.unwrap_or_else(|| {
        let detail = if stderr.trim().is_empty() {
            stdout.trim()
        } else {
            stderr.trim()
        };
        json!({
            "error": if detail.is_empty() {
                format!("{command} returned no JSON output")
            } else {
                detail.to_string()
            },
            "exit_code": code,
        })
    });
    if output.status.success() && parsed_json {
        Ok(value)
    } else {
        Err(CommandError::new(if code == 0 { exit::ERROR } else { code }, value).into())
    }
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};

    use super::*;

    use burin_tui_util::test_env::EnvGuard;

    /// The fake-harn knobs these tests drive, declared once so the guard can
    /// clear and restore all of them.
    const HARN_KEYS: [&str; 4] = [
        "BURIN_HARN_BINARY",
        "HARN_BINARY",
        "BURIN_FAKE_HARN_LOG",
        "BURIN_FAKE_REVIEW_FAIL",
    ];

    fn harn_env(vars: &[(&'static str, &Path)]) -> EnvGuard {
        let guard = EnvGuard::new(&HARN_KEYS);
        for (name, value) in vars {
            guard.set(name, value);
        }
        guard
    }

    fn fixture(action: &str, target: &str) -> SessionsArgs {
        SessionsArgs {
            action: action.to_string(),
            target: Some(target.to_string()),
            ..SessionsArgs::default()
        }
    }

    fn temp_project(name: &str) -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix(&format!("burin-{name}-"))
            .tempdir()
            .expect("temp project")
    }

    #[cfg(unix)]
    fn fake_harn(root: &Path) -> PathBuf {
        let path = root.join("fake-harn");
        burin_tui_util::test_exec::publish_shell_stub(
            &path,
            r#"printf '%s\n' "$*" >> "$BURIN_FAKE_HARN_LOG"
if [ "$1" = "runs" ] && [ "$2" = "report" ]; then
  printf '{"schema":"harn.run_report.v1","marker":"byte  exact"}\n'
  exit 0
fi
if [ "$1" = "runs" ] && [ "$2" = "review" ]; then
  if [ "${BURIN_FAKE_REVIEW_FAIL:-0}" = "1" ]; then
    printf '{"schema":"harn.run_review_error.v1","error":"review failed"}\n' >&2
    exit 7
  fi
  printf '{"schema":"harn.run_review.v1","verdict":"pass"}\n'
  exit 0
fi
printf '{"error":"unexpected argv"}\n' >&2
exit 9
"#,
        )
    }

    fn saved_session(root: &Path) -> PathBuf {
        use std::collections::BTreeMap;

        use futures::executor::block_on;
        use harn_session_store::{CreateSession, SessionStore, SessionType};

        let run_record = root.join(".harn-runs/root-run.json");
        std::fs::create_dir_all(run_record.parent().unwrap()).expect("run dir");
        std::fs::write(&run_record, "{}").expect("run record");

        let project = root.to_string_lossy().into_owned();
        let database = burin_tui_util::session_catalog::canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store =
            burin_tui_util::session_catalog::open_canonical_store(&database).expect("store");
        let mut attributes = BTreeMap::new();
        attributes.insert(
            "last_run_record_path".to_string(),
            json!(".harn-runs/root-run.json"),
        );
        block_on(store.create(CreateSession {
            id: Some("session-alpha".to_string()),
            title: Some("Session Alpha".to_string()),
            project_scope: Some(project),
            session_type: Some(SessionType::User),
            attributes,
            ..CreateSession::default()
        }))
        .expect("canonical session");
        run_record
    }

    #[cfg(unix)]
    fn environment(root: &Path) -> (EnvGuard, PathBuf) {
        let harn = fake_harn(root);
        let log = root.join("harn-argv.log");
        let guard = harn_env(&[("BURIN_HARN_BINARY", &harn), ("BURIN_FAKE_HARN_LOG", &log)]);
        (guard, log)
    }

    #[cfg(unix)]
    #[test]
    fn report_resolves_session_prefix_and_forwards_exact_argv() {
        let root = temp_project("report");
        let run_record = saved_session(root.path());
        let (_env, log) = environment(root.path());
        let mut args = fixture("report", "session-a");
        args.events_db = Some(".harn/events.sqlite".to_string());

        let value = run_report(&root.path().to_string_lossy(), &args).expect("report");

        assert_eq!(value["schema"], json!("harn.run_report.v1"));
        assert_eq!(
            std::fs::read_to_string(log).expect("argv"),
            format!(
                "runs report {} --events-db .harn/events.sqlite\n",
                run_record.display()
            )
        );
    }

    #[cfg(unix)]
    #[test]
    fn review_forwards_run_record_directly() {
        let root = temp_project("review");
        let run_record = saved_session(root.path());
        let (_env, log) = environment(root.path());
        let mut args = fixture("review", "session-alpha");
        args.events_db = Some("events.sqlite".to_string());
        args.rubric = Some("review-rubric.md".to_string());
        args.model = Some("openai/gpt-value".to_string());

        let value = run_review(&root.path().to_string_lossy(), &args).expect("review");

        assert_eq!(value["schema"], json!("harn.run_review.v1"));
        assert_eq!(
            std::fs::read_to_string(log).expect("argv"),
            format!(
                "runs review --run-record {} --events-db events.sqlite --rubric review-rubric.md --model openai/gpt-value\n",
                run_record.display()
            )
        );
    }

    #[cfg(unix)]
    #[test]
    fn structured_review_failure_is_preserved() {
        let root = temp_project("review-failure");
        saved_session(root.path());
        let (_env, _) = environment(root.path());
        std::env::set_var("BURIN_FAKE_REVIEW_FAIL", "1");

        let error = run_review(
            &root.path().to_string_lossy(),
            &fixture("review", "session-alpha"),
        )
        .expect_err("review failure");

        let command = error
            .downcast_ref::<CommandError>()
            .expect("structured command error");
        assert_eq!(command.exit_code, 7);
        assert_eq!(command.value["schema"], json!("harn.run_review_error.v1"));
    }

    #[test]
    fn report_rejects_review_only_controls_before_running_harn() {
        let mut args = fixture("report", "session-alpha");
        args.model = Some("openai/gpt-value".to_string());

        let error = run_report("/tmp", &args).expect_err("review-only control");

        assert!(error
            .to_string()
            .contains("only supported by sessions review"));
    }
}
