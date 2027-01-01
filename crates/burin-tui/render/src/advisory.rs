//! Keeps injected runtime feedback out of the transcript.
//!
//! Harn adds its own guidance to the next turn's user message as a
//! `<runtime_feedback kind="…">…</runtime_feedback>` block. On the wire it
//! arrives as an ordinary *user* message. [`user_message_text`] keeps what the
//! operator typed and leaves the injected guidance in the recorded timeline.

/// The opening tag prefix of a runtime-feedback block. Harn wraps every injected
/// runtime feedback as `<runtime_feedback kind="…">…</runtime_feedback>`.
const OPEN_PREFIX: &str = "<runtime_feedback";
/// The closing tag of a runtime-feedback block.
const CLOSE_TAG: &str = "</runtime_feedback>";

#[derive(Clone, Debug, PartialEq, Eq)]
enum RuntimeAdvisorySegment {
    Text(String),
    Advisory,
}

fn split_runtime_advisories(text: &str) -> Option<Vec<RuntimeAdvisorySegment>> {
    let mut segments = Vec::new();
    let mut cursor = 0;
    let mut search_from = 0;
    let mut saw_advisory = false;

    while let Some(relative_start) = text[search_from..].find(OPEN_PREFIX) {
        let start = search_from + relative_start;
        if !is_line_leading_feedback_tag(text, start) {
            search_from = start + OPEN_PREFIX.len();
            continue;
        }

        let Some(open_relative_end) = text[start..].find('>') else {
            break;
        };
        let open_end = start + open_relative_end;
        let after_open = open_end + 1;
        let block_end = match text[after_open..].find(CLOSE_TAG) {
            Some(close_relative_start) => after_open + close_relative_start + CLOSE_TAG.len(),
            // Preserve the legacy behavior for a truncated leading advisory.
            None if text[..start].trim().is_empty() && segments.is_empty() => text.len(),
            None => break,
        };

        push_text_segment(&mut segments, &text[cursor..start]);
        segments.push(RuntimeAdvisorySegment::Advisory);
        saw_advisory = true;
        cursor = block_end;
        search_from = cursor;
    }

    if !saw_advisory {
        return None;
    }

    push_text_segment(&mut segments, &text[cursor..]);
    Some(segments)
}

/// Primary transcripts show what the operator said, without injected guidance.
/// Both visual and screen-reader rendering use this projection.
pub fn user_message_text(text: &str) -> std::borrow::Cow<'_, str> {
    let Some(segments) = split_runtime_advisories(text) else {
        return std::borrow::Cow::Borrowed(text);
    };
    std::borrow::Cow::Owned(
        segments
            .into_iter()
            .filter_map(|segment| match segment {
                RuntimeAdvisorySegment::Text(text) => Some(text),
                RuntimeAdvisorySegment::Advisory => None,
            })
            .collect::<Vec<_>>()
            .join("\n"),
    )
}

fn is_line_leading_feedback_tag(text: &str, start: usize) -> bool {
    let line_start = text[..start]
        .rfind('\n')
        .map_or(0, |newline| newline + '\n'.len_utf8());
    text[line_start..start].trim().is_empty()
}

fn push_text_segment(segments: &mut Vec<RuntimeAdvisorySegment>, text: &str) {
    let text = text.trim_matches('\n');
    if !text.is_empty() {
        segments.push(RuntimeAdvisorySegment::Text(text.to_string()));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mixed_message_splits_line_leading_feedback_blocks() {
        let text = "operator note\n<runtime_feedback kind=\"post_turn\">first</runtime_feedback>\n<runtime_feedback kind=\"required_tool_nudge\">second</runtime_feedback>\nnext";
        let segments = split_runtime_advisories(text).expect("segments");
        assert_eq!(
            segments,
            vec![
                RuntimeAdvisorySegment::Text("operator note".to_string()),
                RuntimeAdvisorySegment::Advisory,
                RuntimeAdvisorySegment::Advisory,
                RuntimeAdvisorySegment::Text("next".to_string()),
            ]
        );
    }

    #[test]
    fn mixed_message_renderer_hides_runtime_feedback_xml() {
        let text = "operator note\n<runtime_feedback kind=\"post_turn\">first</runtime_feedback>\n<runtime_feedback kind=\"required_tools\">second</runtime_feedback>\nnext";
        assert_eq!(user_message_text(text), "operator note\nnext");
    }

    #[test]
    fn inline_tag_mention_stays_plain_user_text() {
        let text = "I think the <runtime_feedback kind=\"x\">tag</runtime_feedback> should render distinctly";
        assert_eq!(user_message_text(text), text);
        let mixed = format!("{text}\n<runtime_feedback kind=\"post_turn\">Internal guidance</runtime_feedback>\nKeep this too");
        assert_eq!(user_message_text(&mixed), format!("{text}\nKeep this too"));
    }
}
