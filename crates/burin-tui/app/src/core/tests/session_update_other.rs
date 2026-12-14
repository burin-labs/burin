//! Tests for the `RenderEvent::SessionUpdateOther` catch-all arm.
//!
//! Harn streams several vendor-extension session updates through one wire
//! shape; `apply_render_event` fans them out by `kind`. They live together
//! here because they share that dispatch and its `_meta.harn` payload
//! convention, and because `misc.rs` was at its file-length cap.

use super::*;
use burin_tui_engine::RenderEvent;
use serde_json::json;

/// Build one `SessionUpdateOther` the way `decode_frame` does, so a fixture
/// carries the payload Harn's generated contract actually makes of it rather
/// than a hand-chosen one.
fn session_update_other(session_id: &str, kind: &str, update: serde_json::Value) -> RenderEvent {
    let payload = burin_tui_engine::decode_harn_extension(&update);
    RenderEvent::SessionUpdateOther {
        session_id: session_id.to_string(),
        kind: kind.to_string(),
        update,
        payload,
    }
}

#[test]
fn call_progress_appends_incremental_delta() {
    let mut app = App::new();
    let mk = |delta: &str| {
        session_update_other(
            "s1",
            "call_progress",
            json!({ "content": { "visible_delta": delta } }),
        )
    };
    apply_render_event(&mut app, &mk("Hel"));
    apply_render_event(&mut app, &mk("lo"));
    let body = app.timeline.messages().last().unwrap().text.clone();
    assert_eq!(body, "Hello");
}

/// The live Sol shape of 2026-09-28: each update carries the call's whole
/// `visible_text`; the sentinel-stripping update restates it as its "delta".
/// Appending deltas printed the reply twice (and three times across calls);
/// replacing by call keeps one copy per call, each in its own segment.
#[test]
fn call_progress_replaces_each_calls_text_and_splits_calls() {
    let mut app = App::new();
    let mk = |call: &str, delta: &str, text: &str| {
        session_update_other(
            "s1",
            "call_progress",
            json!({ "content": {
                "toolCallId": call, "delta": delta,
                "visible_delta": delta, "visible_text": text, "user_visible": true
            } }),
        )
    };
    apply_render_event(&mut app, &mk("c1", "I'll run it.", "I'll run it."));
    apply_render_event(&mut app, &mk("c2", "6 bytes", "6 bytes"));
    apply_render_event(&mut app, &mk("c2", ". ##DONE", "6 bytes. ##DONE"));
    // Harn strips the sentinel and restates the cleaned text as the delta.
    apply_render_event(&mut app, &mk("c2", "6 bytes.", "6 bytes."));
    let texts: Vec<String> = app
        .timeline
        .messages()
        .map(|message| message.text.clone())
        .collect();
    assert_eq!(
        texts,
        vec!["I'll run it.".to_string(), "6 bytes.".to_string()]
    );
    assert_eq!(
        app.timeline.streaming_visible_text(),
        "I'll run it.6 bytes."
    );
}

#[test]
fn call_progress_ignores_hidden_delta() {
    let mut app = App::new();
    let event = session_update_other(
        "s1",
        "call_progress",
        json!({
            "content": {
                "visible_delta": r#"{"verdict":"done","reasoning":"internal"}"#,
                "user_visible": false
            }
        }),
    );

    apply_render_event(&mut app, &event);

    assert!(!app.timeline.is_streaming());
    assert!(app.timeline.messages().last().is_none());
}

#[test]
fn call_progress_reads_harn_meta_visible_delta() {
    let mut app = App::new();
    let event = session_update_other(
        "s1",
        "call_progress",
        json!({
            "content": {
                "_meta": { "harn": { "visible_delta": "Hello from meta" } }
            }
        }),
    );

    apply_render_event(&mut app, &event);

    let body = app.timeline.messages().last().unwrap().text.clone();
    assert_eq!(body, "Hello from meta");
}

#[test]
fn call_progress_preserves_runtime_classification_across_deltas() {
    let mut app = App::new();
    let mk = |delta: &str| {
        session_update_other(
            "s1",
            "call_progress",
            json!({
                "content": {
                    "_meta": { "harn": { "visible_delta": delta } }
                }
            }),
        )
    };
    apply_render_event(&mut app, &mk("look({ file: "));
    apply_render_event(&mut app, &mk(r#""Package.swift" })"#));
    let body = app.timeline.messages().last().unwrap().text.clone();
    assert_eq!(body, r#"look({ file: "Package.swift" })"#);
}

#[test]
fn artifact_update_renders_fallback_notice() {
    let mut app = App::new();
    let event = session_update_other(
        "s1",
        "artifact",
        json!({
            "sessionUpdate": "artifact",
            "_meta": {
                "harn": {
                    "artifactId": "art-1",
                    "kind": "table",
                    "title": "Top files",
                    "mimeType": "application/vnd.harn.table+json",
                    "spec": { "columns": ["file"], "rows": [["a.rs"]] },
                    "metadata": {},
                    "provenance": { "tool": "grep" },
                    "fallback": "file\n----\na.rs"
                }
            }
        }),
    );
    assert!(!apply_render_event(&mut app, &event));
    let notice = latest_notice(&app);
    assert!(notice.contains("Top files"), "notice was: {notice}");
    assert!(notice.contains("a.rs"), "notice was: {notice}");
}

#[test]
fn artifact_update_without_harn_meta_is_reported_not_rendered() {
    // Payload incorrectly placed at the update root (not under _meta.harn)
    // fails Harn's published contract. It must not render as an artifact, and
    // it must not vanish either: the drift gate (#7428) reports it by code so
    // a frame Burin cannot read is visible rather than silently dropped.
    let mut app = App::new();
    let before = app.timeline.len();
    let event = session_update_other(
        "s1",
        "artifact",
        json!({ "sessionUpdate": "artifact", "artifactId": "leaked" }),
    );
    assert!(!apply_render_event(&mut app, &event));
    assert_eq!(
        app.timeline.len(),
        before + 1,
        "exactly one contract notice is pushed"
    );
    let notice = latest_notice(&app);
    assert!(
        notice.contains("does not match its published contract"),
        "notice was: {notice}"
    );
    assert!(
        !notice.contains("leaked"),
        "the refused identity must not render: {notice}"
    );
}

/// One `transcript_compacted` receipt carrying every key Harn's published
/// contract requires, for a case to vary rather than rebuild.
///
/// WHY A WHOLE RECEIPT AND NOT THE FIELDS A CASE READS. These payloads were
/// each written to name only what their own assertion looks at, and each fell
/// short of the required set differently. Nothing here could see that. The
/// pinned bindings model most of these keys as optional, and the generated
/// contract is compiled only by the repin rehearsal, so a payload the
/// candidate runtime refuses still decodes and passes on every pull request.
/// The candidate that took `_meta.harn` from three required keys to nineteen
/// refused two of these outright, and the decoder answers with the FIRST
/// missing key in alphabetical order, so a short payload is also refused for a
/// reason unrelated to the case — including the refusal control at the bottom
/// of this file, which asserted a refusal while the decoder was naming a field
/// the case never mentions.
///
/// WHERE IT COMES FROM. The receipt is one shared file rather than a literal
/// here, because a literal here is invisible to the only check that can ask
/// whether it is still complete. It lives in `test-fixtures/`, beside the
/// other documents Swift and Rust both decode: the TUI and the IDE both read
/// this frame, and both had payloads short of the required set.
/// `typed_session_updates.rs` holds the file to the vendored candidate
/// contract key by key, so a candidate that requires a twentieth key reds
/// there, on an ordinary pull request, instead of in a repin rehearsal.
///
/// Values mirror what Harn emits rather than standing in for it.
/// `CompactionReceipt::to_acp_meta` camelCases the receipt's own top-level
/// keys and leaves nested values alone, so `compactionPolicy`, `recap` and
/// `sourceMeasurement` keep the snake_case of `CompactionPolicy::metadata_json`,
/// `RecapMetrics::to_json` and `CompactionSourceMeasurement`. `compactionPolicy`
/// carries a real policy: the contract is satisfied by a bare `null`, which
/// would leave nothing here describing the shape the field actually holds.
fn compaction_receipt() -> serde_json::Value {
    serde_json::from_str(include_str!(
        "../../../../../../test-fixtures/transcript-compacted-receipt.canonical.json"
    ))
    .expect("the shared transcript_compacted receipt is valid JSON")
}

/// The wire frame a receipt arrives in. Field names and nesting mirror what
/// harn-serve emits (`adapters/acp/events.rs`, the
/// `AgentEvent::TranscriptCompacted` arm): camelCase under `_meta.harn`.
fn compaction_event(harn: serde_json::Value) -> RenderEvent {
    session_update_other(
        "s1",
        "transcript_compacted",
        json!({
            "sessionUpdate": "transcript_compacted",
            "_meta": { "harn": harn }
        }),
    )
}

#[test]
fn transcript_compacted_announces_the_context_boundary() {
    // burin#6265: automatic compaction arrives unprompted.
    let mut app = App::new();
    let event = compaction_event(compaction_receipt());
    // `false` here means "the turn did not reach a terminal state" — a
    // compaction happens mid-turn. It is not a redraw signal.
    assert!(!apply_render_event(&mut app, &event));
    let notice = latest_notice(&app);
    assert!(notice.contains("Transcript compacted"), "notice: {notice}");
    assert!(notice.contains("auto"), "notice: {notice}");
    assert!(notice.contains("observation_mask"), "notice: {notice}");
    assert!(notice.contains("14"), "notice: {notice}");
    assert!(notice.contains("91000"), "notice: {notice}");
    assert!(notice.contains("21500"), "notice: {notice}");
}

#[test]
fn transcript_compacted_names_the_applied_strategy_when_it_diverges() {
    // burin#7615: a compaction requested as `llm` but served by masking must
    // not read as a summarized one. The receipt carries the engine strategy
    // for exactly this, so the notice names both.
    let mut app = App::new();
    let mut receipt = compaction_receipt();
    receipt["strategy"] = json!("llm");
    receipt["requestedStrategy"] = json!("llm");
    receipt["engineStrategy"] = json!("observation_mask");
    receipt["archivedMessages"] = json!(4);
    let event = compaction_event(receipt);
    assert!(!apply_render_event(&mut app, &event));
    let notice = latest_notice(&app);
    assert!(
        notice.contains("requested llm, applied observation_mask"),
        "notice: {notice}"
    );

    // Control: an agreeing receipt keeps the plain wording.
    let mut app = App::new();
    let mut receipt = compaction_receipt();
    receipt["strategy"] = json!("llm");
    receipt["requestedStrategy"] = json!("llm");
    receipt["engineStrategy"] = json!("llm");
    let event = compaction_event(receipt);
    assert!(!apply_render_event(&mut app, &event));
    let notice = latest_notice(&app);
    assert!(notice.contains("strategy llm)"), "notice: {notice}");
    assert!(!notice.contains("applied"), "notice: {notice}");
}

#[test]
fn transcript_compacted_without_a_strategy_is_reported_not_announced() {
    // Falsifier for the branch above: an update carrying no `strategy` is not
    // a well-formed compaction receipt, so it must not push a notice claiming
    // context was dropped. The generated contract refuses it and the refusal
    // is what reaches the timeline.
    let mut app = App::new();
    let before = app.timeline.len();
    // Complete but for the one key the case is about, so the refusal can only
    // be about that key. A bare `{"mode": "auto"}` was also refused, but for
    // whichever required key sorts first, which is not what is being asserted.
    let mut receipt = compaction_receipt();
    receipt
        .as_object_mut()
        .expect("the receipt is an object")
        .remove("strategy");
    let event = compaction_event(receipt);
    assert!(!apply_render_event(&mut app, &event));
    assert_eq!(
        app.timeline.len(),
        before + 1,
        "exactly one contract notice is pushed"
    );
    let notice = latest_notice(&app);
    assert!(
        notice.contains("does not match its published contract"),
        "notice was: {notice}"
    );
    // The refusal is about the removed key and not about an incidentally
    // missing one. Both runtimes name the field; only the wording around it
    // differs, so the assertion is on the name alone.
    assert!(
        notice.contains("strategy"),
        "the refusal must name the field it is about: {notice}"
    );
    assert!(
        !notice.contains("summary in place of those turns"),
        "must not announce a compaction: {notice}"
    );
}
