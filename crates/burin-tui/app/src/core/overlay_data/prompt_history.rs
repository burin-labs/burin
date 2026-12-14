//! Ctrl+R prompt-history reverse-search overlay state (#4051).
//!
//! The pane holds the query, the selected row, and a newest-first snapshot of
//! the project's prompt history taken when the overlay opens. Filtering is a
//! pure function over that snapshot so the renderer and the key handlers share
//! one definition (mirroring `overlay_data::transcript`).

/// Maximum reverse-search rows shown at once. Mirrors
/// `TRANSCRIPT_SEARCH_RESULT_LIMIT`.
pub const PROMPT_HISTORY_SEARCH_RESULT_LIMIT: usize = 10;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PromptHistorySearchPane {
    pub query: String,
    pub selected: usize,
    /// Newest-first snapshot of prior prompts, seeded when the overlay opens.
    pub entries: Vec<String>,
}

/// Case-insensitive substring filter over `entries`, newest-first, capped at
/// `limit`. An empty query returns the most recent prompts. `entries` is
/// expected to already be newest-first.
pub fn prompt_history_search_results<'a>(
    entries: &'a [String],
    query: &str,
    limit: usize,
) -> Vec<&'a String> {
    let needle = query.trim().to_ascii_lowercase();
    entries
        .iter()
        .filter(|entry| needle.is_empty() || entry.to_ascii_lowercase().contains(&needle))
        .take(limit)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entries() -> Vec<String> {
        // Newest-first, as seeded from `InputHistory` at overlay open.
        vec![
            "run the tests".to_string(),
            "Fix the parser".to_string(),
            "add a test".to_string(),
        ]
    }

    #[test]
    fn empty_query_returns_all_newest_first() {
        let entries = entries();
        let rows = prompt_history_search_results(&entries, "", PROMPT_HISTORY_SEARCH_RESULT_LIMIT);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0], "run the tests");
    }

    #[test]
    fn filters_case_insensitively_preserving_order() {
        let entries = entries();
        let rows = prompt_history_search_results(&entries, "TEST", 10);
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0], "run the tests");
        assert_eq!(rows[1], "add a test");
    }

    #[test]
    fn respects_the_row_limit() {
        let entries = entries();
        let rows = prompt_history_search_results(&entries, "", 1);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0], "run the tests");
    }
}
