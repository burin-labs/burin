use serde_json::Value;

/// One model call's assistant-visible text so far, as Harn classified it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CallVisibleText<'a> {
    /// The model call writing this text, when Harn names it.
    pub call_id: Option<&'a str>,
    /// The call's whole visible text so far. Replace, never append: when Harn
    /// strips a completion sentinel it restates the cleaned text, so the text
    /// is idempotent where the matching delta is not.
    pub text: &'a str,
}

/// Read a `call_progress` update's whole visible text for its call, or `None`
/// when the update is not user-visible or carries no text.
#[must_use]
pub fn call_progress_visible_text(update: &Value) -> Option<CallVisibleText<'_>> {
    let content = update.get("content")?;
    if content
        .get("user_visible")
        .and_then(Value::as_bool)
        .is_some_and(|visible| !visible)
    {
        return None;
    }
    let harn = content.get("_meta").and_then(|meta| meta.get("harn"));
    let text = harn
        .and_then(|harn| harn.get("visible_text"))
        .or_else(|| content.get("visible_text"))
        .and_then(Value::as_str)?;
    let call_id = content
        .get("toolCallId")
        .or_else(|| content.get("call_id"))
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty());
    Some(CallVisibleText { call_id, text })
}

/// Read the assistant-visible text delta classified by Harn.
///
/// Harn owns tool-call parsing and completion-control filtering. Consumers
/// render this projection as-is instead of reinterpreting model output.
#[must_use]
pub fn call_progress_visible_delta(update: &Value) -> Option<&str> {
    let content = update.get("content")?;
    if content
        .get("user_visible")
        .and_then(Value::as_bool)
        .is_some_and(|visible| !visible)
    {
        return None;
    }
    let root = content.get("visible_delta").and_then(Value::as_str);
    let meta = content
        .get("_meta")
        .and_then(|meta| meta.get("harn"))
        .and_then(|harn| harn.get("visible_delta"))
        .and_then(Value::as_str);
    meta.or(root).filter(|delta| !delta.is_empty())
}

#[cfg(test)]
mod tests {
    use super::call_progress_visible_delta;
    use serde_json::json;

    /// The live shape behind a repeated reply: the last delta of a call that
    /// ended on the done sentinel restates the cleaned text, so appending
    /// deltas doubles it. The whole-text field is the same either way.
    #[test]
    fn visible_text_is_whole_where_the_sentinel_delta_restates_it() {
        use super::call_progress_visible_text;
        let update = json!({
            "content": {
                "toolCallId": "call-3",
                "delta": "##",
                "visible_delta": "6 bytes.",
                "visible_text": "6 bytes.",
                "user_visible": true
            }
        });
        let text = call_progress_visible_text(&update).expect("visible text");
        assert_eq!(text.call_id, Some("call-3"));
        assert_eq!(text.text, "6 bytes.");
        let hidden = json!({"content": {"visible_text": "x", "user_visible": false}});
        assert!(call_progress_visible_text(&hidden).is_none());
    }

    #[test]
    fn honors_user_visible_flag() {
        let update = json!({
            "content": {
                "visible_delta": "{\"verdict\":\"done\"}",
                "user_visible": false
            }
        });

        assert_eq!(call_progress_visible_delta(&update), None);
    }

    #[test]
    fn reads_legacy_and_meta_locations() {
        let legacy = json!({ "content": { "visible_delta": "hello" } });
        assert_eq!(call_progress_visible_delta(&legacy), Some("hello"));

        let meta = json!({
            "content": {
                "_meta": { "harn": { "visible_delta": "world" } }
            }
        });
        assert_eq!(call_progress_visible_delta(&meta), Some("world"));

        let conflicting = json!({
            "content": {
                "visible_delta": "legacy",
                "_meta": { "harn": { "visible_delta": "authoritative" } }
            }
        });
        assert_eq!(
            call_progress_visible_delta(&conflicting),
            Some("authoritative")
        );
    }

    #[test]
    fn preserves_runtime_classification_without_host_syntax_policy() {
        let update = json!({
            "content": {
                "_meta": {
                    "harn": {
                        "visible_delta": "Show `look({ file: \"Package.swift\" })` as an example."
                    }
                }
            }
        });

        assert_eq!(
            call_progress_visible_delta(&update),
            Some("Show `look({ file: \"Package.swift\" })` as an example.")
        );
    }
}
