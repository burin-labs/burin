use burin_tui_state::{MessageRole, TimelineItem, TimelineKind, TimelineStore};

use super::one_line_preview;

pub const TRANSCRIPT_SEARCH_RESULT_LIMIT: usize = 10;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TranscriptSearchPane {
    pub query: String,
    pub selected: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TranscriptSearchRow {
    pub seq: u64,
    pub summary: String,
}

impl TranscriptSearchRow {
    pub fn display(&self) -> String {
        format!("#{:03} {}", self.seq, self.summary)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TranscriptSearchResults {
    pub query: String,
    pub total: usize,
    pub rows: Vec<TranscriptSearchRow>,
    pub backend: Option<String>,
    pub fallback_reason: Option<String>,
}

pub fn transcript_search_results(
    project_root: &str,
    session_id: Option<&str>,
    timeline: &TimelineStore,
    query: &str,
    limit: usize,
) -> TranscriptSearchResults {
    let query = query.trim().to_string();

    if query.is_empty() {
        let total = timeline.len();
        let mut recent = timeline
            .items()
            .iter()
            .rev()
            .take(limit)
            .collect::<Vec<_>>();
        recent.reverse();
        let rows = recent.into_iter().map(transcript_search_row).collect();
        return TranscriptSearchResults {
            query,
            total,
            rows,
            backend: None,
            fallback_reason: None,
        };
    }

    let Some(session_id) = session_id else {
        return unavailable_results(query, "No active Harn session.");
    };
    match burin_tui_util::session_catalog::search_project_session(
        project_root,
        session_id,
        &query,
        limit,
    ) {
        Ok(Some(response)) => {
            let backend = Some(
                format!("{:?}", response.effective_mode)
                    .to_ascii_lowercase()
                    .replace('_', " "),
            );
            let fallback_reason = response.fallback_reason;
            let rows = response
                .hits
                .into_iter()
                .map(|hit| {
                    let summary = timeline
                        .items()
                        .iter()
                        .find(|item| item.seq == hit.event_id)
                        .map(|item| timeline_item_summary(&item.kind))
                        .unwrap_or_else(|| one_line_preview(&hit.snippet));
                    TranscriptSearchRow {
                        seq: hit.event_id,
                        summary,
                    }
                })
                .collect::<Vec<_>>();
            TranscriptSearchResults {
                query,
                total: rows.len(),
                rows,
                backend,
                fallback_reason,
            }
        }
        Ok(None) => unavailable_results(query, "No canonical transcript has been recorded yet."),
        Err(error) => unavailable_results(query, &format!("Canonical search unavailable: {error}")),
    }
}

fn unavailable_results(query: String, reason: &str) -> TranscriptSearchResults {
    TranscriptSearchResults {
        query,
        total: 0,
        rows: Vec::new(),
        backend: None,
        fallback_reason: Some(reason.to_string()),
    }
}

fn transcript_search_row(item: &TimelineItem) -> TranscriptSearchRow {
    TranscriptSearchRow {
        seq: item.seq,
        summary: timeline_item_summary(&item.kind),
    }
}

fn timeline_item_summary(kind: &TimelineKind) -> String {
    match kind {
        TimelineKind::Message(message) => {
            format!(
                "{}: {}",
                role_label(message.role),
                one_line_preview(&message.text)
            )
        }
        TimelineKind::ToolCall(entry) => {
            let preview = entry
                .input_preview
                .as_deref()
                .or(entry.output_preview.as_deref())
                .unwrap_or("");
            if preview.is_empty() {
                format!("tool {} [{:?}]", entry.name, entry.status)
            } else {
                format!(
                    "tool {} [{:?}]: {}",
                    entry.name,
                    entry.status,
                    one_line_preview(preview)
                )
            }
        }
        TimelineKind::Notice(notice) => format!("notice: {}", one_line_preview(&notice.text)),
        TimelineKind::Advisory(advisory) => {
            format!("advisory: {}", one_line_preview(&advisory.body))
        }
        TimelineKind::PurposeLabel(label) => {
            format!("purpose: {}", one_line_preview(&label.text))
        }
    }
}

fn role_label(role: MessageRole) -> &'static str {
    match role {
        MessageRole::User => burin_tui_util::localization::translate("user"),
        MessageRole::Assistant => burin_tui_util::localization::translate("assistant"),
        MessageRole::System => burin_tui_util::localization::translate("system"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_query_shows_recent_live_timeline() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "Fix the provider catalog");
        timeline.append_message(MessageRole::Assistant, "Done");
        timeline.push_notice("Provider catalog refreshed");

        let results = transcript_search_results(".", None, &timeline, "", 8);

        assert_eq!(results.total, 3);
        assert_eq!(results.rows.len(), 3);
        assert!(results.rows[0]
            .summary
            .contains("user: Fix the provider catalog"));
        assert!(results.rows[2]
            .summary
            .contains("notice: Provider catalog refreshed"));
    }
}
