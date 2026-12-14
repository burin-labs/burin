//! The transcript as markdown, for handing to an editor, a pager, or the
//! clipboard.
//!
//! It runs through the same [`crate::transcript_projection::project`] the
//! screen does, so an export is the transcript rather than a second, thinner
//! idea of one. The previous export walked messages alone and silently dropped
//! every tool call, notice, and heading, which made an exported "transcript" a
//! document that could not answer what the agent actually did.

use crate::density::TranscriptDensity;
use crate::messages::MessageRole;
use crate::timeline::TimelineItem;
use crate::transcript_projection::{project, TranscriptBlock};
use crate::ToolStatus;

/// Render the timeline as markdown at `density`.
///
/// Callers that want the complete record pass [`TranscriptDensity::Full`]; a
/// caller exporting what the reader is looking at passes their density. The
/// choice is the caller's because "export what I see" and "export everything"
/// are both legitimate, and neither should be assumed.
pub fn transcript_markdown<'a>(
    items: impl IntoIterator<Item = &'a TimelineItem>,
    density: TranscriptDensity,
) -> String {
    let mut sections: Vec<String> = Vec::new();
    for block in project(items, density) {
        match block {
            TranscriptBlock::Message(message) => {
                let text = message.text.trim();
                if text.is_empty() {
                    continue;
                }
                let label = match message.role {
                    MessageRole::User => "User",
                    MessageRole::Assistant => "Assistant",
                    MessageRole::System => "System",
                };
                sections.push(format!("## {label}\n\n{text}"));
            }
            TranscriptBlock::PurposeLabel(label) => {
                let suffix = if label.inferred { " (summarized)" } else { "" };
                sections.push(format!("### {}{suffix}", label.text));
            }
            TranscriptBlock::Notice(notice) => {
                sections.push(format!("> {}", notice.text.trim()));
            }
            TranscriptBlock::NoticeGroup { code, count } => {
                sections.push(format!("> {count} {code} notices"));
            }
            TranscriptBlock::ToolCall(entry) => {
                let mut body = format!("- `{}` {}", entry.name, status_word(entry.status));
                if let Some(input) = trimmed(entry.input_preview.as_deref()) {
                    body.push_str(&format!("\n  - input: {input}"));
                }
                if let Some(output) = trimmed(entry.output_preview.as_deref()) {
                    body.push_str(&format!("\n  - output: {output}"));
                }
                sections.push(body);
            }
            TranscriptBlock::ToolGroup { entries, .. } => {
                let name = entries
                    .first()
                    .map(|entry| entry.name.as_str())
                    .unwrap_or("tool");
                sections.push(format!("- `{name}` \u{d7}{}", entries.len()));
            }
        }
    }
    sections.join("\n\n")
}

fn trimmed(value: Option<&str>) -> Option<String> {
    let value = value?.trim();
    (!value.is_empty()).then(|| value.replace('\n', "\n    "))
}

fn status_word(status: ToolStatus) -> &'static str {
    match status {
        ToolStatus::Pending => "(pending)",
        ToolStatus::Running => "(running)",
        ToolStatus::Ok => "(ok)",
        ToolStatus::Error => "(failed)",
        ToolStatus::ParseAborted => "(aborted before running)",
        ToolStatus::Interrupted => "(stopped)",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Message, TimelineStore};

    fn sample() -> TimelineStore {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "fix the bug");
        timeline.begin_tool_call("t1", "read");
        timeline.set_tool_input_preview("t1", "auth.rs");
        timeline.finish_tool_call("t1", ToolStatus::Ok, Some("ok".into()));
        timeline.push_notice("Workspace trusted.");
        timeline.append_message(MessageRole::Assistant, "Fixed it.");
        timeline
    }

    #[test]
    fn the_export_carries_tool_calls_and_notices_not_only_messages() {
        // The defect this replaces: the old export walked `messages()` alone,
        // so a transcript of a session that ran twenty tools exported as two
        // paragraphs of prose.
        let markdown = transcript_markdown(sample().iter(), TranscriptDensity::Full);
        assert!(markdown.contains("## User"));
        assert!(markdown.contains("## Assistant"));
        assert!(markdown.contains("`read`"), "tool calls are missing");
        assert!(markdown.contains("auth.rs"), "tool input is missing");
        assert!(
            markdown.contains("Workspace trusted."),
            "notices are missing"
        );
    }

    #[test]
    fn a_failed_call_says_so_in_words() {
        let mut timeline = TimelineStore::new();
        timeline.begin_tool_call("t1", "run");
        timeline.finish_tool_call("t1", ToolStatus::Error, Some("exit 1".into()));
        let markdown = transcript_markdown(timeline.iter(), TranscriptDensity::Full);
        assert!(markdown.contains("(failed)"), "{markdown}");
    }

    #[test]
    fn the_export_honours_the_density_it_is_given() {
        let mut timeline = TimelineStore::new();
        for index in 0..4 {
            let id = format!("t{index}");
            timeline.begin_tool_call(&id, "read");
            timeline.finish_tool_call(&id, ToolStatus::Ok, Some("ok".into()));
        }
        let minimal = transcript_markdown(timeline.iter(), TranscriptDensity::Minimal);
        let full = transcript_markdown(timeline.iter(), TranscriptDensity::Full);
        assert!(minimal.contains("\u{d7}4"), "{minimal}");
        assert!(!full.contains("\u{d7}4"), "full must not fold: {full}");
        assert!(full.len() > minimal.len());
    }

    #[test]
    fn an_empty_timeline_exports_as_nothing() {
        let items: Vec<TimelineItem> = Vec::new();
        assert!(transcript_markdown(items.iter(), TranscriptDensity::Full).is_empty());
    }

    #[test]
    fn a_blank_message_does_not_leave_an_empty_heading() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::Assistant, "   ");
        let markdown = transcript_markdown(timeline.iter(), TranscriptDensity::Full);
        assert!(markdown.is_empty(), "{markdown:?}");
        let _ = Message::new("m", MessageRole::User, "");
    }
}
