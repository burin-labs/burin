use std::time::SystemTime;

use burin_tui_commands::CommandResult;
use burin_tui_util::history_retention::{
    self, clear_project, describe_status, parse_retention_days, sweep_project,
};

use crate::core::App;

const USAGE: &str = "Usage: /retention [keep <days|forever> | sweep | clear [confirm]]";

/// `/retention`: show the window and last receipt; `keep` persists a new
/// window; `sweep` applies it now; `clear` removes this project's local
/// history. Clearing is two-step like `/checkpoint revert`: the first call
/// says what will go, and nothing happens until the user repeats it with
/// `confirm`.
pub(super) fn run(app: &mut App, args: &[String]) -> CommandResult {
    let root = app.project_root.as_str();
    match args.first().map(String::as_str) {
        None | Some("status") => Ok(Some(describe_status(root, &history_retention::load()))),
        Some("keep") => {
            let raw = args
                .get(1)
                .ok_or_else(|| burin_tui_util::localization::translate(USAGE).to_string())?;
            let days = parse_retention_days(raw)?;
            let saved = history_retention::update(|config| config.retention_days = days).map_err(
                |error| {
                    burin_tui_util::localized_format!(
                        "Could not save the retention setting: {error}",
                        error = error
                    )
                },
            )?;
            Ok(Some(burin_tui_util::localized_format!(
                "Saved. {}",
                describe_status(root, &saved)
            )))
        }
        Some("sweep") => {
            let receipt = sweep_project(root, &history_retention::load(), SystemTime::now());
            Ok(Some(with_errors(receipt.summary(), &receipt.errors)))
        }
        Some("clear") => {
            if app.turn_in_flight() {
                return Err(
                    burin_tui_util::localization::translate("A turn is running. Stop it with /cancel before clearing this project's history.")
                        .to_string(),
                );
            }
            if args.get(1).is_none_or(|word| word != "confirm") {
                return Ok(Some(clear_preview(app)));
            }
            // Harn's VM owns its writer lease for the full active turn. The
            // guard above is therefore the boundary that makes this an
            // exclusive-maintenance operation: an idle current session is
            // resumable history, not a live writer, and can be preserved by ID.
            let receipt = clear_project(root, app.session_id.as_deref(), SystemTime::now());
            let mut notice = with_errors(receipt.summary(), &receipt.errors);
            if app.session_id.is_some() {
                notice.push_str(burin_tui_util::localization::translate(
                    " The current conversation was kept; /clear starts a fresh one.",
                ));
            }
            Ok(Some(notice))
        }
        Some(_) => Err(burin_tui_util::localization::translate(USAGE).to_string()),
    }
}

fn clear_preview(app: &App) -> String {
    let scope = if app.session_id.is_some() {
        burin_tui_util::localization::translate("every saved session except the current one")
    } else {
        burin_tui_util::localization::translate("every saved session")
    };
    let question = burin_tui_util::localized_format!(
        "This removes {scope} in this project, along with {}. It cannot be undone. {} {} Run /retention clear confirm to proceed.",
        history_retention::cleared_with_sessions(),
        history_retention::clear_reaches_open_conversations(&app.project_root),
        history_retention::clear_keeps_checkpoints(),
        scope = scope
    );
    if app.session_id.is_none() {
        return question;
    }
    let kept = burin_tui_util::localization::translate(
        "The current conversation keeps its files. A file whose name does not say which conversation it belongs to stays if it changed since the current one began.",
    );
    format!("{question} {kept}")
}

fn with_errors(summary: String, errors: &[String]) -> String {
    if errors.is_empty() {
        return summary;
    }
    burin_tui_util::localized_format!(
        "{summary}. Could not remove: {}",
        errors.join("; "),
        summary = summary
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_util::session_catalog::{canonical_session_store_path, open_canonical_store};
    use harn_session_store::{CreateSession, SessionStore};

    #[test]
    fn preview_names_the_live_session_exemption_when_there_is_one() {
        let mut app = App::new();
        app.session_id = None;
        let preview = clear_preview(&app);
        assert!(preview.starts_with("This removes every saved session in this project, along"));
        for named in [
            "/feedback",
            "pasted text",
            "refused edits",
            "Checkpoints stay",
        ] {
            assert!(preview.contains(named), "{named}: {preview}");
        }
        assert!(!preview.contains("current"), "{preview}");
        app.session_id = Some("live".to_string());
        let preview = clear_preview(&app);
        assert!(preview.contains("except the current one"), "{preview}");
        assert!(preview.contains("keeps its files"), "{preview}");
    }

    #[test]
    fn errors_are_appended_not_swallowed() {
        assert_eq!(with_errors("done".to_string(), &[]), "done");
        assert_eq!(
            with_errors("done".to_string(), &["a: busy".to_string()]),
            "done. Could not remove: a: busy"
        );
    }

    #[test]
    fn confirmed_clear_preserves_the_idle_current_session_and_removes_other_history() {
        let project = tempfile::tempdir().expect("project");
        let root = project.path().to_string_lossy().into_owned();
        let store = open_canonical_store(canonical_session_store_path(&root)).expect("store");
        let runtime = tokio::runtime::Runtime::new().expect("runtime");
        let current = runtime
            .block_on(store.create(CreateSession::default()))
            .expect("current session")
            .id;
        let old = runtime
            .block_on(store.create(CreateSession::default()))
            .expect("old session")
            .id;
        drop(store);
        let spool = project.path().join(".burin/tool-results/old.txt");
        std::fs::create_dir_all(spool.parent().unwrap()).expect("spool directory");
        std::fs::write(&spool, "old output").expect("spool output");
        // From before the current conversation began.
        std::fs::File::open(&spool)
            .and_then(|file| file.set_modified(SystemTime::UNIX_EPOCH))
            .expect("age the spool");

        let mut app = App::new();
        app.project_root = root.clone();
        app.session_id = Some(current.clone());
        let notice = run(&mut app, &["clear".to_string(), "confirm".to_string()])
            .expect("confirmed clear")
            .expect("clear notice");

        let store =
            open_canonical_store(canonical_session_store_path(&root)).expect("reopen store");
        assert!(runtime.block_on(store.describe(&current)).is_ok());
        assert!(runtime.block_on(store.describe(&old)).is_err());
        assert!(!spool.exists());
        assert!(notice.contains("current conversation was kept"), "{notice}");
    }
}
