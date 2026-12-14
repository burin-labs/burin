//! `!` composer shell passthrough (#2222).
//!
//! A composer line starting with `!` runs via the user's shell with
//! cwd = project root. The output (stdout + stderr + exit code) lands in the
//! transcript as a local `[event]` note (bounded with the same preview used by
//! `/show-paste`) and the full payload is stored as a composer paste chip via
//! the existing coalescing machinery, so the *next* prompt attaches it as an
//! ACP resource block and `/show-paste` can re-open it.
//!
//! Permission policy: the command is local-operator initiated, so it does not
//! prompt. Harn's canonical catastrophic-command floor and any explicit `deny`
//! rule for process execution / the matched command still block it.

use serde_json::{json, Map};

use burin_tui_permissions::permission_policy::{
    build_effective_policy_from_paths, Action, PolicyRequest, WorkspaceBoundary,
};
use burin_tui_state::MessageRole;
use burin_tui_util::secret_redaction::redact_secrets_in_text;

use crate::commands::tool_calls::paste_preview;
use crate::core::app::App;

/// Run `command` through the user's shell in the project root and surface its
/// output into the conversation. Never submits a prompt turn.
pub(in crate::core) fn run_shell_passthrough(app: &mut App, command: &str) {
    let risk = burin_tui_engine::scan_shell_command(command, &[app.project_root.as_str()]);
    if let Some(reason) = risk.hard_denial_reason() {
        app.set_ui_notice_sticky(Some(format!("! command blocked by safety guard: {reason}")));
        return;
    }

    if let Some(reason) = denied_by_policy(app, command) {
        app.set_ui_notice_sticky(Some(format!(
            "! command blocked by permission policy: {reason}"
        )));
        return;
    }

    let output = match shell_command(command)
        .current_dir(&app.project_root)
        .output()
    {
        Ok(output) => output,
        Err(error) => {
            app.set_ui_notice_sticky(Some(format!("! command failed to start: {error}")));
            return;
        }
    };

    let status = output
        .status
        .code()
        .map(|code| format!("exit {code}"))
        .unwrap_or_else(|| "terminated by signal".to_string());
    let mut combined = String::from_utf8_lossy(&output.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&output.stderr);
    if !stderr.trim().is_empty() {
        if !combined.is_empty() && !combined.ends_with('\n') {
            combined.push('\n');
        }
        combined.push_str(&stderr);
    }
    let trimmed = combined.trim_end();
    let redacted_command = redact_secrets_in_text(command);

    // Transcript note: header + bounded preview (same bound as /show-paste).
    let mut note = format!("! {redacted_command}\n({status})");
    if trimmed.is_empty() {
        note.push_str("\n(no output)");
        app.timeline.append_message(MessageRole::System, note);
        app.set_ui_notice(Some(format!("! {redacted_command}: {status}, no output.")));
        return;
    }
    let redacted_output = redact_secrets_in_text(trimmed);
    let (preview, truncated) = paste_preview(&redacted_output);
    note.push('\n');
    note.push_str(&preview);
    if truncated {
        note.push_str("\n... output truncated; /show-paste opens the full text.");
    }
    app.timeline.append_message(MessageRole::System, note);

    // Full payload becomes a paste chip (threshold 1 line forces coalescing)
    // so the next prompt ships it as a resource block.
    let payload = format!("$ {redacted_command}\n({status})\n{redacted_output}\n");
    app.composer.insert_str_with_threshold(&payload, 1);
    app.composer.insert_char(' ');
    app.set_ui_notice(Some(format!(
        "! {redacted_command}: {status}; output attached to the composer — it ships with your next prompt (/show-paste to view)."
    )));
}

/// Evaluate the layered permission policy after the Harn floor; only an
/// explicit `deny` blocks here (ask/allow both proceed because the human at the
/// keyboard typed it).
fn denied_by_policy(app: &App, command: &str) -> Option<String> {
    let policy = build_effective_policy_from_paths(
        &app.project_root,
        app.approval_mode(),
        None,
        &app.policy_files,
    );
    let mut args = Map::new();
    args.insert("command".to_string(), json!(command));
    let request = PolicyRequest {
        tool_name: "run".to_string(),
        args,
        policy_decision: None,
        approval_request: None,
        workspace_boundary: Some(WorkspaceBoundary {
            root: app.project_root.clone().into(),
            declared_paths: Vec::new(),
        }),
    };
    let evaluation = burin_tui_engine::evaluate_permission_policy(&policy, &request);
    (evaluation.action == Action::Deny).then_some(evaluation.reason)
}

/// The user's shell (`$SHELL`, falling back to `/bin/sh`; `cmd /C` on
/// Windows), matching how the agent-side process tools resolve a shell.
fn shell_command(command: &str) -> std::process::Command {
    #[cfg(windows)]
    {
        let mut cmd = std::process::Command::new("cmd");
        cmd.arg("/C").arg(command);
        cmd
    }
    #[cfg(not(windows))]
    {
        let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/sh".to_string());
        let mut cmd = std::process::Command::new(shell);
        cmd.arg("-c").arg(command);
        cmd
    }
}

#[cfg(all(test, not(windows)))]
mod tests {
    use super::*;

    #[test]
    fn direct_bang_path_reaches_harn_floor_before_spawning_shell() {
        let dir = tempfile::tempdir().expect("tempdir");
        let marker = dir.path().join("burin-floor-marker");
        let mut app = App::new_with_project_root(dir.path().display().to_string());

        run_shell_passthrough(&mut app, "touch burin-floor-marker; git reset --hard");

        assert!(
            !marker.exists(),
            "the direct ! path spawned a shell before applying the safety floor"
        );
        let notice = app.notice_text().expect("hard-denial notice");
        assert!(
            notice.contains("Harn command-risk scanner"),
            "the canonical scanner must be visible in the product-path receipt: {notice}"
        );
    }
}
