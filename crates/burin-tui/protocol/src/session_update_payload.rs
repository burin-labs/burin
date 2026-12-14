//! The single seam between a raw `session/update` frame and Harn's generated
//! typed extension payloads.
//!
//! Canonical ACP variants (`agent_message_chunk`, `tool_call`, …) are decoded
//! by the ACP schema crate. Everything Harn adds on top rides under
//! `update._meta.harn`, and [`ACPTypedSessionUpdate`] — generated from the
//! adapter's own schema — is the only description of those payloads Burin is
//! allowed to hold. Nothing in this crate re-picks an identity field off the
//! raw value, so a required field Harn adds cannot be silently dropped: its
//! generated struct stops decoding until a consumer carries it.

use serde::Deserialize;
use serde_json::Value;

use crate::harn_protocol_generated::ACPTypedSessionUpdate;

/// What Harn's extension contract said about one non-canonical
/// `session/update`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HarnExtensionPayload {
    /// The update satisfied the generated contract for its discriminator.
    Typed(Box<ACPTypedSessionUpdate>),
    /// `sessionUpdate` names no extension Harn advertises as typed. Burin
    /// forwards the raw update so a product surface can still read it.
    Unmodeled,
    /// An advertised extension that did not satisfy its generated contract —
    /// a missing or malformed required identity field. Carries the generated
    /// deserializer's reason so the refusal is inspectable rather than a
    /// silently dropped event.
    Refused(String),
}

/// Every `sessionUpdate` discriminator Harn advertises as a typed extension.
///
/// This list and [`typed_payload_kind`] change together: the match below is
/// exhaustive, so a variant Harn adds breaks the build there, and
/// `scripts/check-session-update-consumers.ts` refuses a list that does not
/// match the generated union on either host surface.
pub const HARN_TYPED_SESSION_UPDATE_KINDS: &[&str] = &[
    "artifact",
    "available_commands_update",
    "fs_watch",
    "handoff",
    "hitl_request",
    "hitl_resolved",
    "inference_speed",
    "live_session_client",
    "log",
    "progress",
    "reminder_emitted",
    "skill_activated",
    "skill_deactivated",
    "skill_narrow",
    "skill_scope_tools",
    "stance_transition",
    "state_update",
    "tool_search_query",
    "tool_search_result",
    "transcript_compacted",
    "transcript_projected",
    "worker_update",
];

/// The discriminator Harn publishes for one typed payload.
///
/// The match is exhaustive on purpose: when Harn adds a session-update
/// extension, the regenerated union gains a variant and this function stops
/// compiling until Burin decides what the new kind means. That compile error
/// is the drift gate — a new kind cannot reach the product as an untyped
/// update while every existing test still passes.
pub fn typed_payload_kind(payload: &ACPTypedSessionUpdate) -> &'static str {
    match payload {
        ACPTypedSessionUpdate::Artifact(_) => "artifact",
        ACPTypedSessionUpdate::AvailableCommands(_) => "available_commands_update",
        ACPTypedSessionUpdate::FsWatch(_) => "fs_watch",
        ACPTypedSessionUpdate::Handoff(_) => "handoff",
        ACPTypedSessionUpdate::HitlRequest(_) => "hitl_request",
        ACPTypedSessionUpdate::HitlResolved(_) => "hitl_resolved",
        ACPTypedSessionUpdate::LiveSessionClient(_) => "live_session_client",
        ACPTypedSessionUpdate::Log(_) => "log",
        ACPTypedSessionUpdate::Progress(_) => "progress",
        ACPTypedSessionUpdate::ReminderEmitted(_) => "reminder_emitted",
        ACPTypedSessionUpdate::SkillActivated(_) => "skill_activated",
        ACPTypedSessionUpdate::SkillDeactivated(_) => "skill_deactivated",
        ACPTypedSessionUpdate::SkillNarrow(_) => "skill_narrow",
        ACPTypedSessionUpdate::SkillScopeTools(_) => "skill_scope_tools",
        ACPTypedSessionUpdate::StanceTransition(_) => "stance_transition",
        ACPTypedSessionUpdate::ToolSearchQuery(_) => "tool_search_query",
        ACPTypedSessionUpdate::ToolSearchResult(_) => "tool_search_result",
        ACPTypedSessionUpdate::TranscriptCompacted(_) => "transcript_compacted",
        ACPTypedSessionUpdate::TranscriptProjected(_) => "transcript_projected",
        ACPTypedSessionUpdate::Worker(_) => "worker_update",
        ACPTypedSessionUpdate::InferenceSpeed(_) => "inference_speed",
        ACPTypedSessionUpdate::State(_) => "state_update",
    }
}

/// The generated deserializer's message for a discriminator it does not model.
/// Distinguishing "Harn never advertised this" from "Harn advertised it and
/// the frame broke the contract" is the difference between forwarding an
/// update and reporting a protocol defect, so the two are never merged.
const UNKNOWN_KIND_REASON: &str = "unknown typed session update";

/// Decode one `session/update` `update` object through Harn's generated
/// contract.
pub fn decode_harn_extension(update: &Value) -> HarnExtensionPayload {
    match ACPTypedSessionUpdate::deserialize(update) {
        Ok(payload) => HarnExtensionPayload::Typed(Box::new(payload)),
        Err(error) => {
            let reason = error.to_string();
            if reason.starts_with(UNKNOWN_KIND_REASON) {
                HarnExtensionPayload::Unmodeled
            } else {
                HarnExtensionPayload::Refused(reason)
            }
        }
    }
}
