//! Which frames show the run moving.
//!
//! The inactivity limit measures time since the run last did something, so a
//! frame that only says the connection is open must not restart it. A model
//! stream can die behind a channel that keeps sending those.

use burin_tui_engine::provider_runs_here;
use burin_tui_protocol::{method, ACPTypedSessionUpdate, HarnExtensionPayload, RenderEvent};

use super::prompt_terminal::DrainedPromptTurn;

impl DrainedPromptTurn {
    /// Record what a frame says about the run moving. Harn sends one speed
    /// sample when a call starts and the next with its first output. Between
    /// them a model on this computer can read a long prompt in silence.
    pub(super) fn note_progress(&mut self, event: &RenderEvent) {
        self.last_frame_was_progress = is_progress(event);
        let RenderEvent::SessionUpdateOther {
            payload: HarnExtensionPayload::Typed(typed),
            ..
        } = event
        else {
            return;
        };
        if let ACPTypedSessionUpdate::InferenceSpeed(speed) = typed.as_ref() {
            let call = &speed.meta.harn;
            if call.phase == "awaiting_first_token" && provider_runs_here(&call.provider) {
                self.local_calls_reading.insert(call.call_id.clone());
            } else {
                self.local_calls_reading.remove(&call.call_id);
            }
        }
    }
}

/// Whether a frame carries new work: text, a tool step, a request to the host,
/// a turn state or a loop event. Unknown updates do not count, because nothing
/// says they are more than a keep-alive.
fn is_progress(event: &RenderEvent) -> bool {
    match event {
        RenderEvent::AgentMessageChunk { text, .. }
        | RenderEvent::AgentThoughtChunk { text, .. } => !text.is_empty(),
        RenderEvent::SessionUpdateOther {
            kind,
            update,
            payload,
            ..
        } => match payload {
            HarnExtensionPayload::Typed(typed) => match typed.as_ref() {
                // A speed sample with no output only says a call is open.
                ACPTypedSessionUpdate::InferenceSpeed(speed) => {
                    speed.meta.harn.is_final || speed.meta.harn.output_tokens > 0
                }
                ACPTypedSessionUpdate::LiveSessionClient(_) => false,
                _ => true,
            },
            HarnExtensionPayload::Unmodeled => match kind.as_str() {
                "call_start" | "call_end" | "compaction_update" | "usage_update" => true,
                // Hidden reasoning reaches `delta` and leaves `visible_delta` empty.
                "call_progress" => update["content"]["delta"]
                    .as_str()
                    .is_some_and(|text| !text.is_empty()),
                _ => false,
            },
            HarnExtensionPayload::Refused(_) => false,
        },
        RenderEvent::Notification { method: name, .. } => name == method::HARN_AGENT_EVENT,
        RenderEvent::Other(_) => false,
        _ => true,
    }
}
