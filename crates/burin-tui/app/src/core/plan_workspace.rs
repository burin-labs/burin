use burin_tui_engine::{
    PlanComment, PlanCommentAnchor, PlanCommentState, PlanDocument, PlanTextRange,
};
use burin_tui_render::Composer;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlanWorkspaceTab {
    Edit,
    Preview,
    Comments,
}

impl PlanWorkspaceTab {
    pub fn label(self) -> &'static str {
        match self {
            Self::Edit => "Edit",
            Self::Preview => "Preview",
            Self::Comments => "Comments",
        }
    }

    pub fn cycle(self, delta: i32) -> Self {
        let index = match self {
            Self::Edit => 0_i32,
            Self::Preview => 1,
            Self::Comments => 2,
        };
        match (index + delta).rem_euclid(3) {
            0 => Self::Edit,
            1 => Self::Preview,
            _ => Self::Comments,
        }
    }
}

/// Transient presentation state around Harn's canonical plan document.
///
/// There is intentionally no TUI plan record/store here: revisions, comments,
/// and receipts are always replaced from the Harn document returned or emitted
/// over ACP. Only the unsaved editor buffer and focus/scroll state are local.
#[derive(Clone, Debug)]
pub struct PlanWorkspace {
    pub document: PlanDocument,
    pub editor: Composer,
    pub tab: PlanWorkspaceTab,
    pub preview_scroll: u16,
    pub selected_comment: usize,
    pub comment_draft: Option<Composer>,
    pub dirty: bool,
    pub remote_changed_while_editing: bool,
}

impl PlanWorkspace {
    pub fn new(document: PlanDocument) -> Self {
        let mut editor = Composer::new();
        editor.set_text(&document.current_revision.markdown);
        Self {
            document,
            editor,
            tab: PlanWorkspaceTab::Preview,
            preview_scroll: 0,
            selected_comment: 0,
            comment_draft: None,
            dirty: false,
            remote_changed_while_editing: false,
        }
    }

    pub fn adopt_document(&mut self, document: PlanDocument) {
        if document.current_revision.revision_id == self.document.current_revision.revision_id {
            self.document = document;
            return;
        }
        self.document = document;
        if self.dirty {
            self.remote_changed_while_editing = true;
        } else {
            self.editor
                .set_text(&self.document.current_revision.markdown);
            self.remote_changed_while_editing = false;
        }
        self.clamp_comment_selection();
    }

    pub fn accept_mutation_document(&mut self, document: PlanDocument) {
        self.document = document;
        self.editor
            .set_text(&self.document.current_revision.markdown);
        self.dirty = false;
        self.remote_changed_while_editing = false;
        self.comment_draft = None;
        self.clamp_comment_selection();
    }

    pub fn mark_edited(&mut self) {
        self.dirty = self.editor.text() != self.document.current_revision.markdown;
    }

    pub fn comments(&self) -> &[PlanComment] {
        &self.document.comments
    }

    pub fn selected_comment(&self) -> Option<&PlanComment> {
        self.comments().get(self.selected_comment)
    }

    pub fn move_comment_selection(&mut self, delta: i32) {
        let len = self.comments().len();
        if len == 0 {
            self.selected_comment = 0;
            return;
        }
        self.selected_comment =
            (self.selected_comment as i32 + delta).clamp(0, len.saturating_sub(1) as i32) as usize;
    }

    pub fn clamp_comment_selection(&mut self) {
        self.selected_comment = self
            .selected_comment
            .min(self.comments().len().saturating_sub(1));
    }

    /// Anchor a comment to the current logical line and, when possible, the
    /// canonical structured step whose content appears there. The byte range is
    /// stable for this exact revision and Harn rejects a stale revision before
    /// applying it to changed Markdown.
    pub fn anchor_at_cursor(&self) -> PlanCommentAnchor {
        let (row, _) = self.editor.cursor();
        let lines = self.editor.lines();
        let line = lines.get(row).map(String::as_str).unwrap_or_default();
        let start = lines
            .iter()
            .take(row)
            .map(|line| line.len() + 1)
            .sum::<usize>();
        let end = start + line.len();
        let quote = line.trim();
        let step_id = self
            .document
            .current_revision
            .plan
            .steps
            .iter()
            .find(|step| {
                let content = step.content.trim();
                !quote.is_empty()
                    && !content.is_empty()
                    && (line.contains(content) || content.contains(quote))
            })
            .map(|step| step.id.clone());
        PlanCommentAnchor {
            step_id,
            quoted_text: (!quote.is_empty()).then(|| quote.to_string()),
            range: (end > start).then_some(PlanTextRange { start, end }),
        }
    }

    pub fn unresolved_comments_prompt(&self) -> Option<String> {
        let unresolved = self
            .document
            .unresolved_comments()
            .map(|comment| {
                format!(
                    "- {} [{}] anchor={}\n  {}",
                    comment.comment_id,
                    comment_state_label(&comment.state),
                    anchor_label(&comment.anchor),
                    comment.body.trim()
                )
            })
            .collect::<Vec<_>>();
        if unresolved.is_empty() {
            return None;
        }
        Some(format!(
            "Revise collaborative plan document {} at canonical revision {} to address every unresolved review comment below. Use update_plan for the revised plan and include comment_resolutions for each comment you address so Harn records revision-bound receipts. Do not execute the plan.\n\n{}",
            self.document.document_id,
            self.document.current_revision.revision_id,
            unresolved.join("\n")
        ))
    }

    pub fn execution_prompt(&self) -> String {
        format!(
            "Execute collaborative plan document {} at canonical revision {} exactly as approved. Treat this revision as the source of truth, preserve its task order, and run its verification before finishing. If the canonical revision changes, stop and report the conflict instead of silently executing another revision.\n\nCanonical Markdown:\n{}",
            self.document.document_id,
            self.document.current_revision.revision_id,
            self.document.current_revision.markdown
        )
    }
}

pub fn comment_state_label(state: &PlanCommentState) -> &'static str {
    match state {
        PlanCommentState::Open => burin_tui_util::localization::translate("open"),
        PlanCommentState::Addressed => burin_tui_util::localization::translate("addressed"),
        PlanCommentState::Resolved => burin_tui_util::localization::translate("resolved"),
        PlanCommentState::Reopened => burin_tui_util::localization::translate("reopened"),
    }
}

pub fn anchor_label(anchor: &PlanCommentAnchor) -> String {
    if let Some(step_id) = anchor.step_id.as_deref() {
        return burin_tui_util::localized_format!("step {step_id}", step_id = step_id);
    }
    if let Some(range) = anchor.range.as_ref() {
        return burin_tui_util::localized_format!("bytes {}..{}", range.start, range.end);
    }
    anchor
        .quoted_text
        .as_deref()
        .unwrap_or(burin_tui_util::localization::translate("document"))
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn fixture_document() -> PlanDocument {
        let frames: serde_json::Value = serde_json::from_str(include_str!(
            "../../../protocol/tests/fixtures/session_update_plan_extension.json"
        ))
        .expect("fixture");
        serde_json::from_value(frames[0]["params"]["update"]["harnPlanDocument"].clone())
            .expect("canonical plan document")
    }

    #[test]
    fn cursor_anchor_uses_stable_step_quote_and_revision_range() {
        let mut workspace = PlanWorkspace::new(fixture_document());
        workspace
            .editor
            .set_text("# Plan\nEmit plan event.\nVerify fixtures.");
        workspace.editor.move_up();
        let anchor = workspace.anchor_at_cursor();
        assert_eq!(anchor.step_id.as_deref(), Some("step-1"));
        assert_eq!(anchor.quoted_text.as_deref(), Some("Emit plan event."));
        assert_eq!(anchor.range, Some(PlanTextRange { start: 7, end: 23 }));
    }

    #[test]
    fn blank_line_anchor_does_not_claim_an_unrelated_step() {
        let mut workspace = PlanWorkspace::new(fixture_document());
        workspace.editor.set_text("# Plan\n\nEmit plan event.");
        workspace.editor.move_up();
        let anchor = workspace.anchor_at_cursor();
        assert_eq!(anchor.step_id, None);
        assert_eq!(anchor.quoted_text, None);
        assert_eq!(anchor.range, None);
    }

    #[test]
    fn external_revision_preserves_dirty_editor_and_marks_conflict() {
        let mut workspace = PlanWorkspace::new(fixture_document());
        workspace.editor.insert_char('!');
        workspace.mark_edited();
        let draft = workspace.editor.text();
        let mut next = fixture_document();
        next.current_revision.revision_id = "revision-2".to_string();
        next.current_revision.markdown = "# Remote".to_string();
        workspace.adopt_document(next);
        assert_eq!(workspace.editor.text(), draft);
        assert!(workspace.remote_changed_while_editing);
    }

    #[test]
    fn unresolved_submission_names_exact_document_revision_and_comment_ids() {
        let mut value = serde_json::to_value(fixture_document()).expect("value");
        value["comments"] = json!([{
            "comment_id": "comment-9",
            "anchor": {"step_id": "step-2", "quoted_text": "Verify fixtures."},
            "body": "Add a replay assertion.",
            "state": "open",
            "author": {"id": "reviewer"},
            "created_at": "2026-01-01T00:01:00Z",
            "updated_at": "2026-01-01T00:01:00Z"
        }]);
        let workspace = PlanWorkspace::new(serde_json::from_value(value).expect("document"));
        let prompt = workspace.unresolved_comments_prompt().expect("prompt");
        assert!(prompt.contains("plan_document_835c9eaf0b1e"));
        assert!(prompt.contains("plan_revision_51300d55da384fde"));
        assert!(prompt.contains("comment-9"));
        assert!(prompt.contains("comment_resolutions"));
    }

    #[test]
    fn execution_prompt_is_revision_pinned() {
        let workspace = PlanWorkspace::new(fixture_document());
        let prompt = workspace.execution_prompt();
        assert!(prompt.contains("plan_document_835c9eaf0b1e"));
        assert!(prompt.contains("plan_revision_51300d55da384fde"));
        assert!(prompt.contains("stop and report the conflict"));
    }
}
