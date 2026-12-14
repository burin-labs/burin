//! Pure decoders over the JSON `result` the engine returns when a session is
//! restored (`session/load`). Shared by `main.rs`'s replay path and the
//! interactive [`super::App`] restore handling so both read the same fields and
//! tolerate the same `camelCase`/`snake_case` and nested-`session` shapes.

use burin_tui_state::AgentMode;
use serde_json::Value;

/// The restored session id, tolerating `sessionId`/`session_id` at the top
/// level or nested under `session`.
pub fn session_id_from_restore_result(result: &Value) -> Option<String> {
    result
        .get("sessionId")
        .or_else(|| result.get("session_id"))
        .and_then(Value::as_str)
        .or_else(|| {
            result.get("session").and_then(|session| {
                session
                    .get("sessionId")
                    .or_else(|| session.get("session_id"))
                    .and_then(Value::as_str)
            })
        })
        .map(str::to_string)
}

/// The agent mode the session was last in, from `modes.currentModeId` or the
/// `session._meta.harn.currentModeId` fallback. `None` when absent or unknown.
pub fn mode_from_restore_result(result: &Value) -> Option<AgentMode> {
    let mode = result
        .get("modes")
        .and_then(|modes| modes.get("currentModeId"))
        .and_then(Value::as_str)
        .or_else(|| {
            result
                .get("session")
                .and_then(|session| session.get("_meta"))
                .and_then(|meta| meta.get("harn"))
                .and_then(|harn| harn.get("currentModeId"))
                .and_then(Value::as_str)
        })?;
    match mode {
        "agent" | "code" => Some(AgentMode::Agent),
        "plan" => Some(AgentMode::Plan),
        "ask" => Some(AgentMode::Ask),
        "architect" => Some(AgentMode::Architect),
        _ => None,
    }
}

/// Whether the restored session had an in-flight prompt
/// (`session._meta.harn.activePrompt`).
pub fn active_prompt_from_restore_result(result: &Value) -> bool {
    result
        .get("session")
        .and_then(|session| session.get("_meta"))
        .and_then(|meta| meta.get("harn"))
        .and_then(|harn| harn.get("activePrompt"))
        .and_then(Value::as_bool)
        .unwrap_or(false)
}
