//! Naming a session once its first turn settles.
//!
//! A session gets a deterministic name the moment it is created, so the picker
//! is never blank. This module replaces that name once, with one derived from
//! what the work turned out to be (bc#6905). It sits beside the turn-event
//! dispatcher rather than inside it: deciding what a session is called is not
//! turn-event handling.

use burin_tui_state::MessageRole;

use super::App;

/// Name this session, once, now that a turn has settled.
///
/// Runs off the render loop: naming shells out to `harn`, so it must never
/// block the UI. A failed attempt leaves the deterministic name in place and
/// writes a secret-safe reason to the runtime notes log.
pub(super) fn name_session_once(app: &mut App) {
    if app.session_naming_attempted {
        return;
    }
    let Some(session_id) = app.session_id.clone() else {
        return;
    };
    // No resolved settings path means the host has not resolved user settings
    // for this run. Reading the ambient `~/.burin/config.json` here instead
    // would make the namer answer to a file this app was never pointed at, and
    // would fire it inside tests that inject their own config.
    let Some(config_path) = app.settings_config_path.clone() else {
        return;
    };
    // Set before spawning, not after: a second settled turn must not start a
    // second namer while the first is still running.
    app.session_naming_attempted = true;
    let config = burin_tui_util::session_title_config::load_from_path(&config_path);
    if !config.generates_via_pipeline() {
        return;
    }
    let Some(model_children) = app.model_children.clone() else {
        // Remote sessions keep their deterministic title; they do not select
        // a new local credential store for the remote engine.
        return;
    };

    let Some(first_prompt) = app
        .timeline
        .messages()
        .find(|message| message.role == MessageRole::User)
        .map(|message| message.text.clone())
        .filter(|text| !text.trim().is_empty())
    else {
        return;
    };
    let recon = session_recon_summary(app);
    let selected = app.host_session_controls.selected_model();
    let session_route = (!selected.provider.trim().is_empty() && !selected.model.trim().is_empty())
        .then(|| (selected.provider.clone(), selected.model.clone()));
    let project_root = app.project_root.clone();
    let _ = std::thread::Builder::new()
        .name("burin-session-name".to_string())
        .spawn(move || {
            let result = burin_tui_util::session_title::name_session(
                &project_root,
                &session_id,
                &first_prompt,
                recon.as_deref(),
                &config,
                session_route
                    .as_ref()
                    .map(|(provider, model)| (provider.as_str(), model.as_str())),
                &model_children,
            );
            if let Err(reason) = result {
                if crate::runtime_stderr::record_title_failure(&reason).is_err() {
                    // Keep a visible fallback if the notes file itself is
                    // unavailable. The normal path writes directly to the
                    // log and does not depend on fd 2 capture.
                    eprintln!("[session title] {}", reason.diagnostic());
                }
            }
        });
}

/// What this session has done so far, in one line.
///
/// This is the input that tells sibling sessions apart: the opening message
/// says what was asked, this says what the work turned out to be. Returns
/// `None` when there is nothing to report, in which case the namer falls back
/// to the opening message alone.
fn session_recon_summary(app: &App) -> Option<String> {
    // What the agent SAID it found, in preference to which tools it used.
    // Leading with a tool list measurably hurts: on a five-session trial the
    // namer that saw "Used look, search. Session titles are stored as
    // metadata..." produced "Look and search tools", while the same session
    // without the prefix produced "Metadata storage for redaction". Tool names
    // are a fallback for a turn that produced no prose at all, not context.
    if let Some(last) = app
        .timeline
        .messages()
        .filter(|message| message.role == MessageRole::Assistant)
        .last()
        .map(|message| message.text.trim().to_string())
        .filter(|text| !text.is_empty())
    {
        return Some(last);
    }
    let mut tools: Vec<String> = Vec::new();
    for call in app.timeline.tool_calls() {
        if !tools.iter().any(|seen| seen == &call.name) {
            tools.push(call.name.clone());
        }
    }
    if tools.is_empty() {
        return None;
    }
    Some(format!("Ran {}", tools.join(", ")))
}

#[cfg(test)]
mod session_naming_gate_tests {
    use super::name_session_once;
    use crate::core::App;

    fn app_with_session() -> App {
        let temp = std::env::temp_dir();
        let mut app = App::new_with_project_root(temp.to_string_lossy().into_owned());
        app.session_id = Some("session-under-test".to_string());
        app
    }

    #[test]
    fn no_resolved_settings_path_means_no_naming_attempt() {
        // `None` means the host never resolved user settings for this run.
        // Reading the ambient ~/.burin/config.json instead would make the namer
        // answer to a file this app was never pointed at, and would spawn `harn`
        // from inside tests that inject their own config.
        let mut app = app_with_session();
        app.settings_config_path = None;
        name_session_once(&mut app);
        assert!(
            !app.session_naming_attempted,
            "with no resolved settings the namer must decline, not fall back to the ambient file"
        );
    }

    #[test]
    fn naming_off_consumes_the_one_attempt_without_running_the_namer() {
        // "Off" must stop the call, and must also not leave the session queued
        // to be named again on the next settled turn. This is also what makes a
        // second settled turn a no-op: the attempt is spent on the first one
        // regardless of which gate declined it.
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(&path, r#"{"sessionTitles":{"mode":"off"}}"#).expect("write config");
        let mut app = app_with_session();
        app.settings_config_path = Some(path);
        name_session_once(&mut app);
        assert!(
            app.session_naming_attempted,
            "the one attempt is spent even when the setting declines it"
        );
    }

    #[test]
    fn a_session_with_no_id_is_not_named() {
        // Nothing to write a name onto, so the attempt must not be spent either:
        // the id arrives asynchronously, and a session that gets one later still
        // deserves its one naming pass.
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(&path, r#"{"sessionTitles":{"mode":"off"}}"#).expect("write config");
        let mut app = app_with_session();
        app.session_id = None;
        app.settings_config_path = Some(path);
        name_session_once(&mut app);
        assert!(
            !app.session_naming_attempted,
            "no session id means nothing to name, and nothing to spend the attempt on"
        );
    }
}
