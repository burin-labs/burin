//! Pure input contract for the optional Harn plan-review pipeline.
//!
//! Collaborative plan persistence and revisions intentionally do not live in
//! this utility crate; Harn's `PlanDocumentStore` is the sole owner.

use serde_json::{json, Map, Value};

#[must_use]
pub fn review_pipeline_input(
    title: &str,
    markdown: &str,
    author_model: &str,
    author_provider: &str,
) -> Map<String, Value> {
    let mut extra = Map::new();
    extra.insert(
        "prompt".to_string(),
        Value::String(format!(
            "Critique this collaborative plan against unstated assumptions, missing steps, risky ordering, and verification gaps. Return concise annotations only; do not rewrite the whole plan.\n\nPlan title:\n{}\n\nMarkdown plan:\n{}",
            title.trim(),
            markdown.trim()
        )),
    );
    extra.insert(
        "schema".to_string(),
        json!({
            "type": "object",
            "required": ["summary", "suggestions"],
            "properties": {
                "summary": {"type": "string"},
                "suggestions": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "required": ["title", "category", "severity", "action", "comment"],
                        "properties": {
                            "title": {"type": "string"},
                            "category": {"type": "string", "enum": [
                                "unstated_assumption", "missing_step", "risky_ordering",
                                "verification_gap", "other"
                            ]},
                            "severity": {"type": "string", "enum": ["note", "warning", "blocking"]},
                            "action": {"type": "string", "enum": ["replace", "append", "comment"]},
                            "target": {"type": "string"},
                            "replacement_markdown": {"type": "string"},
                            "comment": {"type": "string"}
                        }
                    }
                }
            }
        }),
    );
    extra.insert(
        "author_model".to_string(),
        Value::String(author_model.to_string()),
    );
    extra.insert(
        "author_provider".to_string(),
        Value::String(author_provider.to_string()),
    );
    extra
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn review_input_remains_a_typed_headless_pipeline_contract() {
        let input = review_pipeline_input(
            "Ship plan",
            "# Plan\n\n- [ ] Verify replay",
            "author-model",
            "author-provider",
        );
        assert!(input["prompt"]
            .as_str()
            .expect("prompt")
            .contains("Verify replay"));
        assert_eq!(input["author_model"], "author-model");
        assert_eq!(input["author_provider"], "author-provider");
        assert_eq!(
            input["schema"]["properties"]["suggestions"]["items"]["properties"]["severity"]["enum"],
            json!(["note", "warning", "blocking"])
        );
    }
}
