//! Final assistant reply resolution for a completed turn — the SINGLE source of
//! truth shared by the headless driver and the interactive TUI.
//!
//! A turn's visible reply arrives one of two ways: streamed incrementally as
//! `AgentMessageChunk`/`call_progress` deltas, or delivered whole in the
//! pipeline's `runtime.set_result` payload (streaming off, or a provider that
//! returns the whole reply in one non-chunked response). Both surfaces MUST
//! resolve the turn's final text identically, so that logic lives here once
//! instead of being re-derived per surface — the divergence where interactive
//! lacked the `runtime.set_result` fallback silently dropped Response-only
//! replies (burin#3762).

use serde_json::Value;

/// Resolve the turn's final assistant text.
///
/// The pipeline's `runtime.set_result` payload (`runtime_result`) WINS when it
/// carries non-empty text — it is the authoritative whole-reply the model
/// produced, and it is the ONLY source when nothing streamed. Otherwise fall
/// back to the streamed text. Both values are Harn's assistant-visible
/// projection; hosts must not reinterpret model syntax after that boundary.
#[must_use]
pub fn assistant_text_for_turn(streamed_text: &str, runtime_result: Option<&Value>) -> String {
    if let Some(text) = runtime_result.and_then(Value::as_str) {
        if !text.trim().is_empty() {
            return text.to_string();
        }
    }
    streamed_text.to_string()
}

/// Whether the resolved reply still needs presentation after streamed text.
/// Compare complete messages, never a suffix of narration or tool-result prose.
/// The whole-turn aggregate may itself be the reply when it streamed in parts.
#[must_use]
pub fn final_reply_needs_append(
    streamed_text: &str,
    last_message: Option<&str>,
    assistant_text: &str,
) -> bool {
    let reply = assistant_text.trim();
    !reply.is_empty()
        && reply != streamed_text.trim()
        && last_message.is_none_or(|message| reply != message.trim())
}

/// Group a turn's visible assistant messages for the transcript/JSON envelope.
///
/// Streamed provider-iteration messages come first (with empties dropped); if
/// none streamed, the whole-turn streamed aggregate is used as a
/// single message. The resolved final `assistant_text` is appended last unless
/// it already duplicates the trailing streamed message.
#[must_use]
pub fn assistant_messages_for_turn(
    streamed_messages: &[String],
    streamed_text: &str,
    assistant_text: &str,
) -> Vec<String> {
    let mut messages = streamed_messages
        .iter()
        .filter(|message| !message.trim().is_empty())
        .cloned()
        .collect::<Vec<_>>();
    if messages.is_empty() && !streamed_text.trim().is_empty() {
        messages.push(streamed_text.to_string());
    }
    if final_reply_needs_append(
        streamed_text,
        messages.last().map(String::as_str),
        assistant_text,
    ) {
        messages.push(assistant_text.to_string());
    }
    messages
}

#[cfg(test)]
mod tests {
    use super::{assistant_messages_for_turn, assistant_text_for_turn, final_reply_needs_append};
    use serde_json::json;

    #[test]
    fn runtime_result_supplies_terminal_text() {
        assert_eq!(
            assistant_text_for_turn("", Some(&json!("done"))),
            "done".to_string()
        );
        assert_eq!(
            assistant_text_for_turn("streamed", Some(&json!("done"))),
            "done".to_string()
        );
        assert_eq!(
            assistant_text_for_turn("streamed", Some(&json!("   "))),
            "streamed".to_string()
        );
        assert_eq!(assistant_text_for_turn("streamed", None), "streamed");
        assert_eq!(
            assistant_text_for_turn("Show `look({ file: \"Package.swift\" })`.", None),
            "Show `look({ file: \"Package.swift\" })`.".to_string(),
            "the host preserves text Harn classified as assistant-visible"
        );
    }

    #[test]
    fn assistant_messages_preserve_streamed_narration_before_final_text() {
        let streamed = vec![
            "Let me inspect the repo.".to_string(),
            "Now I will edit the file.".to_string(),
        ];
        assert_eq!(
            assistant_messages_for_turn(&streamed, "ignored aggregate", "Done."),
            vec![
                "Let me inspect the repo.".to_string(),
                "Now I will edit the file.".to_string(),
                "Done.".to_string(),
            ]
        );
        assert_eq!(
            assistant_messages_for_turn(
                &streamed,
                "ignored aggregate",
                "Now I will edit the file."
            ),
            streamed,
            "the final runtime result should not duplicate the last streamed assistant message"
        );
        assert_eq!(
            assistant_messages_for_turn(&[], "streamed only", "   "),
            vec!["streamed only".to_string()],
            "streamed text is still preserved when runtime_result is blank"
        );
        let syntax_example = "Show `look({ file: \"Package.swift\" })`.".to_string();
        assert_eq!(
            assistant_messages_for_turn(
                std::slice::from_ref(&syntax_example),
                "ignored aggregate",
                &syntax_example
            ),
            vec![syntax_example],
            "Harn-classified tool syntax remains visible and is not duplicated"
        );
    }

    /// The class-of-bug guard (burin#3762): for a table of (streamed, result)
    /// cases, ONE resolver produces the final text, and the visible message a
    /// surface commits is identical whether the reply streamed or arrived only in the
    /// `runtime.set_result` Response. This is exactly what the interactive TUI
    /// now feeds through `apply_cumulative_visible_text`, and what the headless
    /// driver folds through `assistant_messages_for_turn`, so a Response-only
    /// reply can never again render on one surface and vanish on the other.
    #[test]
    fn surfaces_resolve_identical_visible_reply() {
        struct Case {
            streamed: &'static str,
            result: Option<&'static str>,
            expected_visible: &'static str,
        }
        let cases = [
            // The kimi/streaming-off case: nothing streamed, reply only in result.
            Case {
                streamed: "",
                result: Some("I'm doing well, thanks for asking."),
                expected_visible: "I'm doing well, thanks for asking.",
            },
            // Normal streamed reply, result echoes it: result wins, same text.
            Case {
                streamed: "Hello there.",
                result: Some("Hello there."),
                expected_visible: "Hello there.",
            },
            // Both empty: nothing to show.
            Case {
                streamed: "",
                result: None,
                expected_visible: "",
            },
            // Legitimate JSON-only reply remains visible.
            Case {
                streamed: "",
                result: Some(r#"{"verdict":"pass","summary":"public result"}"#),
                expected_visible: r#"{"verdict":"pass","summary":"public result"}"#,
            },
            // Harn-classified tool syntax remains visible.
            Case {
                streamed: "",
                result: Some("Show `look({ file: \"Package.swift\" })`."),
                expected_visible: "Show `look({ file: \"Package.swift\" })`.",
            },
        ];
        for case in cases {
            let result_value = case.result.map(serde_json::Value::from);
            let visible = assistant_text_for_turn(case.streamed, result_value.as_ref());
            assert_eq!(
                visible.trim(),
                case.expected_visible,
                "streamed={:?} result={:?}",
                case.streamed,
                case.result
            );
        }
    }

    /// Negative: when text DID stream, the result fallback must NOT double the
    /// reply. `assistant_messages_for_turn` de-dupes the final text against the
    /// last streamed message, and the interactive surface skips the fallback
    /// entirely when the streaming bubble is non-empty.
    #[test]
    fn streamed_reply_is_not_double_appended() {
        let streamed = vec!["Hello there.".to_string()];
        let assistant_text = assistant_text_for_turn("Hello there.", Some(&json!("Hello there.")));
        assert_eq!(assistant_text, "Hello there.");
        assert_eq!(
            assistant_messages_for_turn(&streamed, "Hello there.", &assistant_text),
            vec!["Hello there.".to_string()],
            "a streamed reply echoed by runtime_result must not be appended twice"
        );
    }

    #[test]
    fn a_whole_reply_streamed_in_segments_is_not_appended_again() {
        let segments = vec!["Added subtract. ".to_string(), "Verified it.".to_string()];
        let whole_reply = segments.concat();
        assert_eq!(
            assistant_messages_for_turn(&segments, &whole_reply, &whole_reply),
            segments,
        );
        assert!(!final_reply_needs_append(
            &whole_reply,
            Some("Verified it."),
            &whole_reply
        ));
        assert!(final_reply_needs_append(
            "I will say Done.",
            Some("I will say Done."),
            "Done."
        ));
        assert!(final_reply_needs_append(
            "Wrote calc.py",
            Some("Wrote calc.py"),
            "Added subtract."
        ));
    }
}
