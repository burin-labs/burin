//! The assistant's reply text as it arrives from Harn, onto the timeline.
//!
//! Two sources carry it. `call_progress` updates stream one model call's text
//! and name the call; `agent_message_chunk` carries either that call's text or
//! the whole turn's so far, depending on the path. The timeline owns the
//! segment arithmetic (`set_call_text`, `set_streaming_text`); this module only
//! decodes the two shapes and marks the turn as responding.

use burin_tui_util::completion_control::{call_progress_visible_delta, call_progress_visible_text};
use serde_json::Value;

use super::App;

/// Apply one `call_progress` update: the call's whole visible text when Harn
/// sends it, or, from a producer that sends only deltas, the delta appended.
pub(super) fn apply_call_progress(app: &mut App, update: &Value) {
    if let Some(visible) = call_progress_visible_text(update) {
        apply_call_visible_text(app, visible.call_id, visible.text);
    } else if let Some(delta) = call_progress_visible_delta(update) {
        let mut text = app.timeline.streaming_visible_text().to_string();
        text.push_str(delta);
        apply_cumulative_visible_text(app, &text);
    }
}

pub(super) fn apply_cumulative_visible_text(app: &mut App, text: &str) {
    if text.is_empty() && !app.timeline.is_streaming() {
        return;
    }
    if !app.timeline.is_streaming() {
        app.timeline.begin_streaming();
    }
    app.timeline.set_streaming_text(text);
    if !text.is_empty() {
        app.runtime.mark_running(Some("respond"));
    }
}

fn apply_call_visible_text(app: &mut App, call_id: Option<&str>, text: &str) {
    if text.is_empty() && !app.timeline.is_streaming() {
        return;
    }
    if !app.timeline.is_streaming() {
        app.timeline.begin_streaming();
    }
    app.timeline.set_call_text(call_id, text);
    if !text.is_empty() {
        app.runtime.mark_running(Some("respond"));
    }
}
