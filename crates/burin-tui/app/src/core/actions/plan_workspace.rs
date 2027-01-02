//! Collaborative plan workspace effects. UI state lives on `PlanWorkspace`;
//! every durable mutation crosses Harn's optimistic ACP document seam here.

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_state::AgentMode;

use super::{edit_markdown_text, EditOp};
use crate::core::{App, PendingCommandResponse, PlanMutationResponse};

pub(super) fn apply_edit(composer: &mut burin_tui_render::Composer, op: EditOp) -> bool {
    let before = composer.text();
    match op {
        EditOp::Backspace => composer.backspace(),
        EditOp::Delete => composer.delete(),
        EditOp::Newline => composer.newline(),
        EditOp::Left => composer.move_left(),
        EditOp::Right => composer.move_right(),
        EditOp::Up => composer.move_up(),
        EditOp::Down => composer.move_down(),
        EditOp::Home => composer.move_home(),
        EditOp::End => composer.move_end(),
        EditOp::WordLeft => composer.move_word_left(),
        EditOp::WordRight => composer.move_word_right(),
        EditOp::DeleteWordBefore => composer.delete_word_before(),
        EditOp::DeleteToLineStart => composer.delete_to_line_start(),
        EditOp::Undo => composer.undo(),
        EditOp::Redo => composer.redo(),
    }
    composer.text() != before
}

fn send_mutation(
    app: &mut App,
    transport: &dyn AcpClientTransport,
    mutation: serde_json::Value,
    action: PlanMutationResponse,
) -> Result<()> {
    if app.turn_in_flight() {
        app.set_ui_notice_sticky(Some(
            "Wait for the active turn before mutating the canonical plan document.".to_string(),
        ));
        return Ok(());
    }
    let session_id = app
        .session_id
        .clone()
        .ok_or_else(|| anyhow::anyhow!("No active session."))?;
    let workspace = app
        .plan_workspace
        .as_ref()
        .ok_or_else(|| anyhow::anyhow!("No canonical plan document."))?;
    let document_id = workspace.document.document_id.clone();
    let revision_id = workspace.document.current_revision.revision_id.clone();
    let request_id = transport.request(
        burin_tui_protocol::method::SESSION_PLAN_DOCUMENT_MUTATE,
        burin_tui_protocol::plan_document_mutation_params(
            &session_id,
            &document_id,
            &revision_id,
            mutation,
        ),
    )?;
    app.track_command_response(
        request_id,
        PendingCommandResponse::PlanMutation {
            action,
            session_id,
            document_id,
            expected_revision_id: revision_id,
        },
    );
    Ok(())
}

pub(super) fn save_revision(app: &mut App, transport: &dyn AcpClientTransport) -> Result<()> {
    let Some(workspace) = app.plan_workspace.as_ref() else {
        return Ok(());
    };
    if !workspace.dirty {
        app.set_ui_notice(Some(
            "Plan already matches the canonical revision.".to_string(),
        ));
        return Ok(());
    }
    if workspace.remote_changed_while_editing {
        app.set_ui_notice_sticky(Some(
            "The canonical plan changed while you were editing. Copy the preserved draft externally, then reload this session before saving against the newest revision."
                .to_string(),
        ));
        return Ok(());
    }
    let markdown = workspace.editor.text();
    send_mutation(
        app,
        transport,
        serde_json::json!({"kind": "edit", "markdown": markdown}),
        PlanMutationResponse::Edit,
    )
}

pub(super) fn launch_editor(app: &mut App) -> Result<()> {
    let Some(text) = app
        .plan_workspace
        .as_ref()
        .map(|workspace| workspace.editor.text())
    else {
        return Ok(());
    };
    let pause = app.input_pause.clone();
    let outcome = edit_markdown_text(&text, pause.as_deref())?;
    if let Some(text) = outcome.text {
        if let Some(workspace) = app.plan_workspace.as_mut() {
            if workspace.editor.text() != text {
                workspace.editor.set_text(&text);
                workspace.mark_edited();
            }
        }
    } else if let Some(error) = outcome.error {
        app.set_ui_notice_sticky(Some(format!("External plan editor: {error}")));
    }
    Ok(())
}

pub(super) fn submit_comment(app: &mut App, transport: &dyn AcpClientTransport) -> Result<()> {
    let Some(workspace) = app.plan_workspace.as_ref() else {
        return Ok(());
    };
    let body = workspace
        .comment_draft
        .as_ref()
        .map(|draft| draft.text().trim().to_string())
        .unwrap_or_default();
    if body.is_empty() {
        app.set_ui_notice_sticky(Some("Comment text cannot be empty.".to_string()));
        return Ok(());
    }
    let anchor = serde_json::to_value(workspace.anchor_at_cursor())?;
    send_mutation(
        app,
        transport,
        serde_json::json!({"kind": "add_comment", "anchor": anchor, "body": body}),
        PlanMutationResponse::AddComment,
    )
}

pub(super) fn reopen_comment(app: &mut App, transport: &dyn AcpClientTransport) -> Result<()> {
    let Some(comment) = app
        .plan_workspace
        .as_ref()
        .and_then(|workspace| workspace.selected_comment())
    else {
        app.set_ui_notice(Some("No plan comment selected.".to_string()));
        return Ok(());
    };
    if comment.state != burin_tui_engine::PlanCommentState::Resolved {
        app.set_ui_notice(Some("Only a resolved comment needs reopening.".to_string()));
        return Ok(());
    }
    let comment_id = comment.comment_id.clone();
    send_mutation(
        app,
        transport,
        serde_json::json!({
            "kind": "change_comment_state",
            "commentId": comment_id,
            "state": "reopened"
        }),
        PlanMutationResponse::ReopenComment,
    )
}

pub(super) fn submit_comments_to_agent(
    app: &mut App,
    transport: &dyn AcpClientTransport,
) -> Result<()> {
    let Some(prompt) = app
        .plan_workspace
        .as_ref()
        .and_then(|workspace| workspace.unresolved_comments_prompt())
    else {
        app.set_ui_notice(Some("There are no unresolved plan comments.".to_string()));
        return Ok(());
    };
    if app.turn_in_flight() {
        app.set_ui_notice_sticky(Some(
            "Wait for the active turn before submitting plan comments.".to_string(),
        ));
        return Ok(());
    }
    let session_id = app.session_id.clone().unwrap_or_default();
    transport.request(
        burin_tui_protocol::method::SESSION_SET_MODE,
        burin_tui_protocol::session_set_mode_params(&session_id, "plan"),
    )?;
    app.runtime.set_mode(AgentMode::Plan);
    app.note_burin_wrote(&prompt);
    app.submit_text(transport, &prompt)?;
    app.set_ui_notice(Some(
        "Submitted every unresolved comment against the exact canonical revision.".to_string(),
    ));
    Ok(())
}

pub(super) fn approve_revision(app: &mut App, transport: &dyn AcpClientTransport) -> Result<()> {
    let Some(workspace) = app.plan_workspace.as_ref() else {
        return Ok(());
    };
    if workspace.dirty {
        app.set_ui_notice_sticky(Some(
            "Save the edited plan revision before approving it.".to_string(),
        ));
        return Ok(());
    }
    send_mutation(
        app,
        transport,
        serde_json::json!({"kind": "approve", "reviewer": "user"}),
        PlanMutationResponse::ApproveAndExecute,
    )
}
