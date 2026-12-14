//! Runtime-advisory rendering.
//!
//! ## The gap this closes
//!
//! Harn injects *runtime feedback* into the next turn's user-message buffer as a
//! `<runtime_feedback kind="…">…</runtime_feedback>` block — the harness's own
//! interventions (`required_tools`, `no_progress_streak`, `stall_diagnostics`,
//! `structural_validator`, `parse_guidance`, `verify_completion`,
//! post-turn recalibration, …). On the wire these arrive as ordinary *user*
//! messages, so the transcript renderer drew them as plain user text, visually
//! identical to something the human typed. The harness's voice was
//! indistinguishable from the operator's, and these interventions were invisible.
//!
//! This module is the PURE render core for that treatment:
//!
//! - [`parse_runtime_advisory`] detects + splits a leading `<runtime_feedback>`
//!   block off a message body, returning the advisory `kind` + its prose.
//! - [`user_message_text`] keeps operator prose from mixed messages while
//!   leaving injected guidance in the recorded timeline, outside the transcript.
//! - [`advisory_label`] / [`advisory_style`] map a `kind` to a glanceable badge
//!   label + a color set apart from model output (the palette `warning` lane,
//!   so an advisory never reads as either operator (`info`) or model (`accent`)
//!   text).

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};

use crate::RenderConfig;

/// The opening tag prefix of a runtime-feedback block. Harn wraps every injected
/// runtime feedback as `<runtime_feedback kind="…">…</runtime_feedback>`.
const OPEN_PREFIX: &str = "<runtime_feedback";
/// The closing tag of a runtime-feedback block.
const CLOSE_TAG: &str = "</runtime_feedback>";

pub use burin_tui_state::RuntimeAdvisory;

#[derive(Clone, Debug, PartialEq, Eq)]
enum RuntimeAdvisorySegment {
    Text(String),
    Advisory,
}

/// Detect a `<runtime_feedback kind="…">…</runtime_feedback>` block in `text`.
///
/// Returns the parsed [`RuntimeAdvisory`] when the *trimmed* text begins with a
/// runtime-feedback open tag (harn emits the block as the whole injected user
/// message, so an advisory is the leading element — this deliberately does not
/// match a `<runtime_feedback>` mention buried mid-prose, which would be operator
/// text quoting the tag, not a harness injection). Returns `None` otherwise.
///
/// PURE: no I/O, no state. The `kind` attribute is parsed permissively (single or
/// double quotes); a malformed/absent close tag falls back to "rest of string"
/// so a truncated stream still renders as an advisory rather than plain text.
pub fn parse_runtime_advisory(text: &str) -> Option<RuntimeAdvisory> {
    let trimmed = text.trim_start();
    if !trimmed.starts_with(OPEN_PREFIX) {
        return None;
    }
    // Find the end of the opening tag.
    let open_end = trimmed.find('>')?;
    let open_tag = &trimmed[..open_end];
    let kind = parse_kind_attribute(open_tag);
    let after_open = &trimmed[open_end + 1..];
    // Body runs to the close tag; tolerate a missing close tag (truncated stream).
    let body = match after_open.find(CLOSE_TAG) {
        Some(close) => &after_open[..close],
        None => after_open,
    };
    Some(RuntimeAdvisory {
        kind,
        body: body.trim().to_string(),
    })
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

/// Pull the `kind="…"` (or `kind='…'`) attribute value out of an opening tag.
/// Returns an empty string when there is no kind attribute.
fn parse_kind_attribute(open_tag: &str) -> String {
    let Some(idx) = open_tag.find("kind=") else {
        return String::new();
    };
    let after = &open_tag[idx + "kind=".len()..];
    let mut chars = after.chars();
    let quote = match chars.next() {
        Some(q @ ('"' | '\'')) => q,
        // Unquoted attribute: read to whitespace/end.
        _ => {
            return after
                .split_whitespace()
                .next()
                .unwrap_or("")
                .trim_end_matches('>')
                .to_string();
        }
    };
    let rest = chars.as_str();
    match rest.find(quote) {
        Some(end) => rest[..end].to_string(),
        None => rest.to_string(),
    }
}

/// A short, human-readable badge label for an advisory `kind`. Falls back to the
/// raw kind (or a generic label) so a new harness kind still renders legibly
/// without a render change.
pub fn advisory_label(kind: &str) -> String {
    match kind {
        "required_tools" => burin_tui_util::localization::translate("required tools").to_string(),
        "no_progress_streak" => burin_tui_util::localization::translate("no progress").to_string(),
        "stall_diagnostics" => burin_tui_util::localization::translate("stall check").to_string(),
        "structural_validator" => {
            burin_tui_util::localization::translate("structure check").to_string()
        }
        "parse_guidance" => burin_tui_util::localization::translate("parse fix").to_string(),
        "verify_completion" => burin_tui_util::localization::translate("verify").to_string(),
        "post_turn" => burin_tui_util::localization::translate("post-turn").to_string(),
        "" => burin_tui_util::localization::translate("runtime advisory").to_string(),
        other => other.replace('_', " "),
    }
}

/// The style for a runtime-advisory badge + body. Advisories render in the
/// palette `warning` lane so the harness's voice is set apart from both operator
/// text (`info`) and model output (`accent`): the badge is bold, the body is the
/// same hue un-bolded so the prose stays readable while still reading as "not the
/// model".
pub fn advisory_style(config: &RenderConfig) -> Style {
    Style::default().fg(config.palette.warning)
}

/// Lay out a runtime advisory as distinct transcript lines: a `⚙ runtime · <kind>`
/// badge header followed by the advisory prose, all in the warning lane so the
/// harness intervention is unmistakably not operator- or model-authored.
///
/// Pure render: returns owned [`Line`]s for the caller to splice into the
/// transcript in place of the plain user-text lines.
pub fn advisory_lines(advisory: &RuntimeAdvisory, config: &RenderConfig) -> Vec<Line<'static>> {
    let style = advisory_style(config);
    let mut lines = Vec::new();
    lines.push(Line::from(Span::styled(
        burin_tui_util::localized_format!("⚙ runtime, {}", advisory_label(&advisory.kind)),
        style.add_modifier(Modifier::BOLD),
    )));
    for raw in advisory.body.split('\n') {
        lines.push(Line::from(Span::styled(raw.to_string(), style)));
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::config;

    fn lines_text(lines: &[Line<'static>]) -> String {
        lines
            .iter()
            .map(|line| {
                line.spans
                    .iter()
                    .map(|s| s.content.as_ref())
                    .collect::<String>()
            })
            .collect::<Vec<_>>()
            .join("\n")
    }

    #[test]
    fn parses_pace_check_block() {
        let text =
            "<runtime_feedback kind=\"pace_check\">Pace check: restate the plan.</runtime_feedback>";
        let advisory = parse_runtime_advisory(text).expect("advisory");
        assert_eq!(advisory.kind, "pace_check");
        assert_eq!(advisory.body, "Pace check: restate the plan.");
    }

    #[test]
    fn parses_leading_whitespace_and_single_quotes() {
        let text =
            "   <runtime_feedback kind='required_tool_nudge'>Call the tool.</runtime_feedback>\n";
        let advisory = parse_runtime_advisory(text).expect("advisory");
        assert_eq!(advisory.kind, "required_tool_nudge");
        assert_eq!(advisory.body, "Call the tool.");
    }

    #[test]
    fn unkinded_block_still_parses() {
        let advisory = parse_runtime_advisory("<runtime_feedback>do the thing</runtime_feedback>")
            .expect("advisory");
        assert_eq!(advisory.kind, "");
        assert_eq!(advisory.body, "do the thing");
    }

    #[test]
    fn truncated_block_without_close_tag_still_parses() {
        let advisory = parse_runtime_advisory("<runtime_feedback kind=\"post_turn\">half a mess")
            .expect("advisory");
        assert_eq!(advisory.kind, "post_turn");
        assert_eq!(advisory.body, "half a mess");
    }

    #[test]
    fn plain_user_text_is_not_an_advisory() {
        assert!(parse_runtime_advisory("fix the bug please").is_none());
        // A mention buried mid-prose is operator text, not a leading injection.
        assert!(parse_runtime_advisory(
            "I think the <runtime_feedback> tag should render distinctly"
        )
        .is_none());
    }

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

    #[test]
    fn label_humanizes_known_and_unknown_kinds() {
        // Curated labels for the kinds harn actually emits.
        assert_eq!(advisory_label("required_tools"), "required tools");
        assert_eq!(advisory_label("no_progress_streak"), "no progress");
        assert_eq!(advisory_label("stall_diagnostics"), "stall check");
        assert_eq!(advisory_label("structural_validator"), "structure check");
        assert_eq!(advisory_label("parse_guidance"), "parse fix");
        assert_eq!(advisory_label("verify_completion"), "verify");
        assert_eq!(advisory_label("post_turn"), "post-turn");
        // An unkinded advisory falls back to a generic label.
        assert_eq!(advisory_label(""), "runtime advisory");
        // An unknown future kind still renders legibly via the underscore fallback.
        assert_eq!(advisory_label("some_new_kind"), "some new kind");
    }

    #[test]
    fn advisory_lines_carry_a_badge_and_warning_color() {
        let advisory = RuntimeAdvisory {
            kind: "required_tools".to_string(),
            body: "line one\nline two".to_string(),
        };
        let config = config();
        let lines = advisory_lines(&advisory, &config);
        let text = lines_text(&lines);
        assert!(
            text.contains("runtime, required tools"),
            "badge present: {text}"
        );
        assert!(text.contains("line one"));
        assert!(text.contains("line two"));
        // Every line is in the warning lane (set apart from operator/model text).
        for line in &lines {
            for span in &line.spans {
                assert_eq!(span.style.fg, Some(config.palette.warning));
            }
        }
        // The badge is bold.
        assert!(lines[0].spans[0]
            .style
            .add_modifier
            .contains(Modifier::BOLD));
    }
}
