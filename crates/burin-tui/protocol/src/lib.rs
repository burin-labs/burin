//! harn exposes ACP params as `serde_json::Value` rather than typed structs, so this
//! crate is the single place that knows method names and message shapes. The rest of
//! the TUI never hand-builds raw JSON. Typed param structs are filled in alongside the
//! engine crate (#1366); for now this pins the method-name constants so call sites are
//! stable. Upstreaming typed params is tracked in harn#2636.
//! This crate is intentionally **harn-free** (`serde_json::Value` only) so the
//! `render`/`app`/`state` layers can decode and answer ACP frames without pulling the
//! heavy, git-pinned `harn-serve`/`harn-vm` dependency tree. The in-process channel
//! transport — the one piece that actually links harn — lives in `burin-tui-engine`
//! and re-exports these types for source compatibility (#1367).

use agent_client_protocol_schema::v1 as acp;
use agent_client_protocol_schema::ProtocolVersion;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

mod agent_event;
mod connector_setup;
mod context;
// Harn generates these wire types, so their variant sizes follow the protocol.
#[allow(clippy::large_enum_variant)]
mod harn_protocol_generated;
pub mod method;
mod permission;
mod plan_document;
mod prompt_delivery;
mod prompt_error;
mod remote_session;
mod session_update_payload;
mod tool_call;
pub use acp::PermissionOptionKind;
pub use agent_event::{
    decode_agent_event, AgentEventInfo, HostCheckProgress, IterationProviderError, LlmCallLogInfo,
    ProviderAttemptsInfo, ReviewPhase, ReviewStage, RunUsageInfo, HOST_CHECK_PROGRESS_SCHEMA,
    PROVIDER_ATTEMPTS_CHECKPOINT_SCHEMA,
};
pub use connector_setup::{parse_connector_setup_event_line, read_connector_setup_event};
pub use context::{
    ContextTokenBreakdown, ContextTokenSegment, GuidanceFile, GuidanceResolution,
    CONTEXT_ASSEMBLY_RECEIPT_SCHEMA, CONTEXT_TOKEN_BREAKDOWN_SCHEMA,
};
pub use harn_protocol_generated::HarnAgentTerminalOwner;
pub use harn_protocol_generated::HarnSideEffectLevel;
pub use harn_protocol_generated::{
    ACPArtifactUpdateMetaHarn, ACPInferenceSpeedUpdateMetaHarn, ACPStanceTransitionUpdate,
    ACPStanceTransitionUpdateMeta, ACPTranscriptCompactedUpdateMetaHarn, ACPTypedSessionUpdate,
};
pub use harn_protocol_generated::{
    HarnActivityKind, HarnAgentTerminalClass, HarnAgentTerminalKind, HarnConnectorSetupErrorCode,
    HarnConnectorSetupEvent, HarnConnectorSetupInteraction, HarnConnectorSetupStage,
    HarnConnectorSetupStatus, HarnExternalActionActivityRecord, HarnExternalActionActivityStatus,
    HarnExternalActionActor, HarnExternalActionAuthenticationAssurance,
    HarnExternalActionAuthorizationMethod, HarnExternalActionAuthorizationRecord,
    HarnExternalActionDecider, HarnExternalActionDecision, HarnExternalActionDecisionOutcome,
    HarnExternalActionDisclosureReceipt, HarnExternalActionDisclosureSource,
    HarnExternalActionDispatchRecord, HarnExternalActionEnvironment, HarnExternalActionError,
    HarnExternalActionErrorKind, HarnExternalActionMoney, HarnExternalActionNextAction,
    HarnExternalActionOutcome, HarnExternalActionPassengerGender,
    HarnExternalActionPolicyEvaluation, HarnExternalActionPolicyEvaluationOutcome,
    HarnExternalActionPolicyLayer, HarnExternalActionProtectedFieldClass,
    HarnExternalActionReceipt, HarnExternalActionReceiptReconciliation,
    HarnExternalActionReceiptStatus, HarnExternalActionReconciliationRecord,
    HarnExternalActionReconciliationStatus, HarnExternalActionRequester,
    HarnExternalActionRetryLink, HarnLlmErrorCategory, HarnLlmErrorKind, HarnLlmErrorReason,
    HarnSessionPromptTurnRecap, HarnSessionRecapAvailability, HarnSessionRecapCompletionState,
    HarnSessionRecapCoverage, HarnSessionRecapCursor, HarnSessionRecapIteration,
    HarnSessionRecapPlanEventFact, HarnSessionRecapPlanEventKind, HarnSessionRecapPlanFact,
    HarnSessionRecapPlanStep, HarnSessionRecapPlanStepStatus, HarnSessionRecapProgressEntry,
    HarnSessionRecapProgressFact, HarnSessionRecapProgressPriority, HarnSessionRecapProgressStatus,
    HarnSessionRecapQuery, HarnSessionRecapSnapshot, HarnSessionRecapSource,
    HarnSessionRecapSourceEvent, HarnSessionRecapTerminalFact, HarnSessionRecapTextFact,
    HarnSessionRecapToolExchange, HarnSessionRecapToolState, HarnSessionRecapUnavailableReason,
    HarnSessionRecapVerificationFact, HarnSessionRecapVerificationStatus,
    HarnSessionTimelineCursor, HarnSessionTimelineLink, HarnSessionTimelineNode,
    HarnSessionTimelineQuery, HarnSessionTimelineReference, HarnSessionTimelineSnapshot,
    HarnSessionTimelineUpdate, HarnToolPermissionActivityRecord, HarnToolPermissionDecider,
    HarnToolPermissionGrantEvidence, HarnToolPermissionGrantExpiry, HarnToolPermissionGrantScope,
    HarnToolPermissionOutcome, HarnToolPermissionPolicyEvidence, HarnToolPermissionPolicyLayer,
    HarnToolPermissionPolicyOutcome, HarnToolPermissionRequester, HarnToolPermissionScope,
    HARN_SESSION_RECAP_QUERY_METHOD,
};
pub use harn_protocol_generated::{
    HarnCanonicalHistoryBoundaries, HarnCanonicalHistoryPosition, HarnCanonicalSessionBoundary,
};
/// Spelling-insensitive dedup key for a tool-call id (burin#2244). Harn's
/// provider transport announces each streaming tool call under
/// `tool-<provider_id>` (e.g. `tool-call_<hex>`), while the executed lifecycle
/// events carry the bare provider id (`call_<hex>`) — the SAME hex, so one
/// executed call arrives under two id spellings. Strip the `tool-`
/// announcement prefix so a call is counted (and, on the interactive timeline,
/// keyed) once; raw wire ids are preserved untouched on the event log.
pub fn tool_call_dedup_key(tool_call_id: &str) -> &str {
    tool_call_id.strip_prefix("tool-").unwrap_or(tool_call_id)
}

use harn_protocol_generated::HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_MUTATIONSTATUS;
pub use permission::{
    decode_permission_request, permission_cancelled_outcome, permission_refused_outcome,
    permission_selected_outcome, DecodedPermissionRequest, PermissionHoldReason,
    PermissionOptionFields, PermissionRequestDiagnostic, PermissionRequestDiagnosticKind,
    PermissionRequestFields,
};
pub use plan_document::plan_document_mutation_params;
pub use prompt_delivery::{
    cancel_request_params, is_request_cancelled, prompt_delivery_receipt, request_cancelled_reason,
    session_prompt_delivery_params, HarnTurnState, PromptDelivery,
};
pub use prompt_error::{HarnPromptErrorData, HarnPromptErrorSchema, HarnPromptFailureKind};
pub use remote_session::{
    load_session_supported, session_attach_params, session_load_params, session_new_params,
    SessionAttachRole, SessionGoalObservation, SESSION_GOAL_OBSERVATION_SCHEMA,
};
pub use session_update_payload::{
    decode_harn_extension, typed_payload_kind, HarnExtensionPayload,
    HARN_TYPED_SESSION_UPDATE_KINDS,
};
pub use tool_call::{
    command_census, error_category_is_stop_cutoff, tool_call_not_dispatched, CommandCensus,
    ToolCallLifecycle, ToolMutationStatus,
};

#[path = "harn_agents_protocol.generated.rs"]
mod harn_agents_protocol;
pub use harn_agents_protocol::AGENTS_PROTOCOL_VERSION;

/// A normalized, UI-facing event decoded from a raw ACP frame. This is the
/// shape the ratatui render layer will actually consume — it collapses the
/// JSON-RPC envelope + the `session/update` discriminator zoo into a small,
/// exhaustively-matchable enum. Unknown / not-yet-modeled frames fall through
/// to [`RenderEvent::Other`] so the spike never silently drops a frame.
#[derive(Debug, Clone)]
pub enum RenderEvent {
    /// A JSON-RPC response to one of our requests (`id` set, no `method`).
    Response { id: Value, result: Value },
    /// A JSON-RPC error response.
    Error {
        id: Value,
        code: i64,
        message: String,
        data: Option<Value>,
    },
    /// A server->client JSON-RPC *request* from the engine (frame carries both
    /// `method` and `id`). During a prompt turn harn issues these — first
    /// `host/capabilities`, then `host/call`, `session/request_permission`, and
    /// process/fs ops — and `.await`s our reply on the same channel it reads
    /// our requests from. The app must answer each one through its ACP client
    /// transport (see [`HostResponder`]) or the turn blocks forever.
    HostRequest {
        id: Value,
        method: String,
        params: Value,
    },
    /// `session/update` → `agent_message_chunk`. Visible assistant text delta.
    AgentMessageChunk { session_id: String, text: String },
    /// `session/update` → `agent_thought_chunk`. Reasoning/thinking delta.
    AgentThoughtChunk { session_id: String, text: String },
    /// `session/update` → `user_message` that `session/load` replays from the
    /// saved conversation (`_meta.harn.replayed`). A live prompt is already on
    /// screen from the local submit, so only the replayed form is modeled.
    ReplayedUserMessage {
        session_id: String,
        text: String,
        history_source_event_id: Option<String>,
    },
    /// `session/update` -> a live `user_message` echo carrying the canonical
    /// history id Harn gave the prompt. The prompt is already on screen;
    /// `message_id` is the caller identity the host sent with it, and the
    /// history id is what a rewind forks before.
    UserMessageAnchor {
        session_id: String,
        message_id: Option<String>,
        history_source_event_id: String,
    },
    /// `session/update` → `tool_call` (a new tool invocation began).
    ToolCall {
        session_id: String,
        tool_call_id: String,
        tool_name: String,
        raw_input: Option<Value>,
    },
    /// `session/update` → `tool_call_update` (status/output of a tool call).
    ToolCallUpdate {
        session_id: String,
        tool_call_id: String,
        tool_name: Option<String>,
        status: String,
        raw_input: Option<Value>,
        raw_output: Option<Value>,
        /// Harn's `ErrorCategory` for a failed call, read from
        /// `_meta.harn.errorCategory`. Harn owns the vocabulary (`tool_rejected`,
        /// `environment`, `timeout`, ...); the client carries it so a stop
        /// explanation can say why a call failed instead of guessing.
        error_category: Option<String>,
        /// Harn's account of whether the call changed the workspace, read
        /// from `_meta.harn.mutationStatus`. A call the person stopped has no
        /// result of its own, so this is the only typed statement of what it
        /// did.
        mutation_status: Option<ToolMutationStatus>,
    },
    /// `session/update` → `plan` (agent task plan). `plan` is ACP's portable
    /// entries projection; `document` is Harn's canonical revisioned artifact.
    Plan {
        session_id: String,
        plan: Value,
        document: Option<Value>,
    },
    /// `session/update` → Harn's `log` vendor extension. Harn keeps the
    /// structured payload under `_meta.harn` because canonical ACP has no log
    /// update; normalize it here so every Burin surface observes one shape.
    PipelineLog {
        session_id: String,
        level: String,
        message: String,
        fields: Option<Value>,
    },
    /// `session/update` → `worker_update` (delegated/background worker
    /// lifecycle). Harn-owned status/control semantics stay opaque here; the
    /// TUI only renders these facts and calls the existing control pipelines.
    WorkerUpdate {
        session_id: String,
        handle: String,
        name: String,
        task: String,
        mode: String,
        event: String,
        status: String,
        metadata: Value,
        audit: Option<Value>,
    },
    /// `session/update` -> `skill_activated`.
    SkillActivated {
        session_id: String,
        name: String,
        iteration: u64,
        reason: Option<String>,
    },
    /// `session/update` -> `skill_deactivated`.
    SkillDeactivated {
        session_id: String,
        name: String,
        iteration: u64,
    },
    /// `session/update` -> `skill_scope_tools`.
    SkillScopeTools {
        session_id: String,
        name: String,
        allowed_tools: Vec<String>,
    },
    /// `session/update` -> `stance_transition`. Harn's read-only stance emits
    /// these lifecycle events when it arms a restricted tool window or when an
    /// escape tool grants/denies write access.
    StanceTransition {
        session_id: String,
        phase: String,
        escape_tool: String,
        allowed_tools: Vec<String>,
        justification: Option<String>,
        consent: Option<String>,
        reason: Option<String>,
    },
    /// `session/update` -> live `state_update`: Harn opened or closed a turn
    /// that a delivery prompt started, which no request of ours spans.
    TurnState {
        session_id: String,
        state: HarnTurnState,
    },
    /// `session/update` with any other `sessionUpdate` discriminator we have
    /// not modeled yet. Carries the discriminator so the app can decide, and
    /// `payload` says what Harn's generated extension contract made of it —
    /// so a product surface reads identity off the typed payload instead of
    /// re-picking it, and an advertised extension that broke its contract is
    /// reported rather than dropped.
    SessionUpdateOther {
        session_id: String,
        kind: String,
        update: Value,
        payload: HarnExtensionPayload,
    },
    /// Any JSON-RPC notification that is not `session/update`.
    Notification { method: String, params: Value },
    /// The in-process engine thread terminated. `reason` is `Some(msg)` when it
    /// panicked, `None` on a clean stop — so the UI can surface an error and
    /// offer a restart instead of seeing only a silently-closed frame channel.
    EngineExited { reason: Option<String> },
    /// Could not be parsed as JSON, or did not match any known shape.
    Other(String),
}

/// Decode a single raw ACP frame string into a [`RenderEvent`].
///
/// The frame is one JSON-RPC object string as emitted by the engine on the
/// response channel. The discriminators here mirror
/// `crates/harn-serve/src/adapters/acp/mod.rs` (the `"sessionUpdate"` arms) and
/// `harn_vm::agent_events::AgentEvent` (the canonical event taxonomy).
pub fn decode_frame(raw: &str) -> RenderEvent {
    let Ok(value) = serde_json::from_str::<Value>(raw) else {
        return RenderEvent::Other(raw.to_string());
    };

    if let Ok(message) =
        serde_json::from_value::<acp::JsonRpcMessage<acp::Response<Value>>>(value.clone())
    {
        return match message.into_inner() {
            acp::Response::Result { id, result } => RenderEvent::Response {
                id: acp_value(&id),
                result,
            },
            acp::Response::Error { id, error } => RenderEvent::Error {
                id: acp_value(&id),
                code: i32::from(error.code).into(),
                message: error.message,
                data: error.data,
            },
        };
    }

    if let Ok(message) =
        serde_json::from_value::<acp::JsonRpcMessage<acp::Request<Value>>>(value.clone())
    {
        let request = message.into_inner();
        return RenderEvent::HostRequest {
            id: acp_value(&request.id),
            method: request.method.to_string(),
            params: request.params.unwrap_or(Value::Null),
        };
    }

    let Ok(message) =
        serde_json::from_value::<acp::JsonRpcMessage<acp::Notification<Value>>>(value)
    else {
        return RenderEvent::Other(raw.to_string());
    };
    let notification = message.into_inner();
    let params = notification.params.unwrap_or(Value::Null);
    match notification.method.as_ref() {
        method::SESSION_UPDATE => decode_session_update(params),
        // Synthetic frame emitted by `ChannelTransport` if the engine thread
        // panics (see its `spawn`), so engine death is observable in-band.
        "$/engineExited" => RenderEvent::EngineExited {
            reason: params
                .get("reason")
                .and_then(Value::as_str)
                .map(str::to_string),
        },
        other => RenderEvent::Notification {
            method: other.to_string(),
            params,
        },
    }
}

fn decode_session_update(params: Value) -> RenderEvent {
    let session_id = params
        .get("sessionId")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    let update = params.get("update").cloned().unwrap_or(Value::Null);
    let plan_document = update.get("harnPlanDocument").cloned();
    let kind = update
        .get("sessionUpdate")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();

    if kind == harn_protocol_generated::ACP_SESSION_UPDATE_USER_MESSAGE {
        let history_source_event_id = update
            .get("historySourceEventId")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
            .map(str::to_string);
        if is_replayed(&update) {
            return RenderEvent::ReplayedUserMessage {
                session_id,
                text: user_message_text(&update),
                history_source_event_id,
            };
        }
        if let Some(history_source_event_id) = history_source_event_id {
            return RenderEvent::UserMessageAnchor {
                session_id,
                message_id: update
                    .get("messageId")
                    .and_then(Value::as_str)
                    .map(str::to_string),
                history_source_event_id,
            };
        }
    }

    if let Ok(notification) = serde_json::from_value::<acp::SessionNotification>(params.clone()) {
        let session_id = notification.session_id.to_string();
        match notification.update {
            acp::SessionUpdate::AgentMessageChunk(chunk) => {
                return RenderEvent::AgentMessageChunk {
                    session_id,
                    text: content_chunk_text(chunk),
                };
            }
            acp::SessionUpdate::AgentThoughtChunk(chunk) => {
                return RenderEvent::AgentThoughtChunk {
                    session_id,
                    text: content_chunk_text(chunk),
                };
            }
            acp::SessionUpdate::ToolCall(tool_call) => {
                return RenderEvent::ToolCall {
                    session_id,
                    tool_call_id: tool_call.tool_call_id.to_string(),
                    tool_name: tool_call.title,
                    raw_input: tool_call.raw_input,
                };
            }
            acp::SessionUpdate::ToolCallUpdate(tool_call) => {
                return RenderEvent::ToolCallUpdate {
                    session_id,
                    tool_call_id: tool_call.tool_call_id.to_string(),
                    tool_name: tool_call.fields.title,
                    status: tool_call
                        .fields
                        .status
                        .map(|status| acp_value(&status).as_str().unwrap_or_default().to_string())
                        .unwrap_or_default(),
                    raw_input: tool_call.fields.raw_input,
                    raw_output: tool_call::with_update_dispatch_receipt(
                        tool_call::with_update_data(tool_call.fields.raw_output, &update),
                        &update,
                    ),
                    error_category: tool_call
                        .meta
                        .as_ref()
                        .and_then(|meta| meta.get("harn"))
                        .and_then(|harn| harn.get("errorCategory"))
                        .and_then(non_empty_string),
                    mutation_status: tool_call
                        .meta
                        .as_ref()
                        .and_then(|meta| meta.get("harn"))
                        .and_then(|harn| {
                            harn.get(HARN_TOOL_LIFECYCLE_EXTENSION_FIELD_MUTATIONSTATUS)
                        })
                        .and_then(Value::as_str)
                        .map(ToolMutationStatus::from_wire),
                };
            }
            acp::SessionUpdate::Plan(plan) => {
                return RenderEvent::Plan {
                    session_id,
                    plan: acp_value(&plan),
                    document: plan_document,
                };
            }
            _ => {
                return session_update_other(session_id, kind, update);
            }
        }
    }

    let typed = match decode_harn_extension(&update) {
        HarnExtensionPayload::Typed(typed) => typed,
        other => return session_update_other_with(session_id, kind, update, other),
    };
    match *typed {
        ACPTypedSessionUpdate::Log(log) => {
            let log = log.meta.harn;
            RenderEvent::PipelineLog {
                session_id,
                level: log.level,
                message: log.message,
                fields: log.fields,
            }
        }
        ACPTypedSessionUpdate::Worker(worker) => {
            let worker = worker.meta.harn;
            RenderEvent::WorkerUpdate {
                session_id,
                handle: worker.worker_id,
                name: worker.worker_name.unwrap_or_default(),
                task: worker.worker_task.unwrap_or_default(),
                mode: worker.worker_mode.unwrap_or_default(),
                event: worker.event,
                status: worker.status,
                metadata: worker.metadata,
                audit: worker.audit,
            }
        }
        ACPTypedSessionUpdate::SkillActivated(skill) => {
            let skill = skill.meta.harn;
            RenderEvent::SkillActivated {
                session_id,
                name: skill.skill_name,
                iteration: skill.iteration,
                reason: skill.reason,
            }
        }
        ACPTypedSessionUpdate::SkillDeactivated(skill) => {
            let skill = skill.meta.harn;
            RenderEvent::SkillDeactivated {
                session_id,
                name: skill.skill_name,
                iteration: skill.iteration.unwrap_or(0),
            }
        }
        ACPTypedSessionUpdate::SkillScopeTools(skill) => {
            let skill = skill.meta.harn;
            RenderEvent::SkillScopeTools {
                session_id,
                name: skill.skill_name,
                allowed_tools: skill.allowed_tools,
            }
        }
        ACPTypedSessionUpdate::StanceTransition(transition) => {
            let stance = transition.meta.harn;
            // Harn's schema leaves `escapeTool` optional because most phases
            // have none. A grant or denial without one is not a stance the UI
            // can explain, so it stays an unrendered update rather than a
            // transition attributed to no tool.
            let escape_tool = stance.escape_tool.clone().unwrap_or_default();
            if matches!(
                stance.phase.as_str(),
                "write_access_granted" | "write_access_denied"
            ) && escape_tool.is_empty()
            {
                return session_update_other_with(
                    session_id,
                    kind,
                    update,
                    HarnExtensionPayload::Typed(Box::new(ACPTypedSessionUpdate::StanceTransition(
                        ACPStanceTransitionUpdate {
                            session_update: transition.session_update,
                            meta: ACPStanceTransitionUpdateMeta { harn: stance },
                        },
                    ))),
                );
            }
            RenderEvent::StanceTransition {
                session_id,
                phase: stance.phase,
                escape_tool: stance.escape_tool.unwrap_or_default(),
                allowed_tools: stance.allowed_tools.unwrap_or_default(),
                justification: stance.justification,
                consent: stance.consent,
                reason: stance.reason,
            }
        }
        ACPTypedSessionUpdate::State(state) => {
            match prompt_delivery::harn_turn_state(&update, &state.state) {
                Some(state) => RenderEvent::TurnState { session_id, state },
                None => session_update_other_with(
                    session_id,
                    kind,
                    update,
                    HarnExtensionPayload::Typed(Box::new(ACPTypedSessionUpdate::State(state))),
                ),
            }
        }
        other => session_update_other_with(
            session_id,
            kind,
            update,
            HarnExtensionPayload::Typed(Box::new(other)),
        ),
    }
}

fn session_update_other_with(
    session_id: String,
    kind: String,
    update: Value,
    payload: HarnExtensionPayload,
) -> RenderEvent {
    RenderEvent::SessionUpdateOther {
        session_id,
        kind,
        update,
        payload,
    }
}

/// Forward an update no [`RenderEvent`] models, decoding Harn's typed
/// extension contract first. A canonical ACP variant can also be a Harn typed
/// extension (`available_commands_update` is both), so the payload is resolved
/// here rather than only on the extension path.
fn session_update_other(session_id: String, kind: String, update: Value) -> RenderEvent {
    let payload = decode_harn_extension(&update);
    session_update_other_with(session_id, kind, update, payload)
}

fn non_empty_string(value: &Value) -> Option<String> {
    value
        .as_str()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string)
}

fn is_replayed(update: &Value) -> bool {
    update
        .pointer("/_meta/harn/replayed")
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

/// The text blocks of a `user_message`'s `content` array, joined in order.
fn user_message_text(update: &Value) -> String {
    update
        .get("content")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|block| block.get("type").and_then(Value::as_str) == Some("text"))
        .filter_map(|block| block.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n")
}

fn content_chunk_text(chunk: acp::ContentChunk) -> String {
    let acp::ContentBlock::Text(text) = chunk.content else {
        return String::new();
    };
    text.meta
        .as_ref()
        .and_then(|meta| meta.get("harn"))
        .and_then(|harn| harn.get("visible_text"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or(text.text)
}

// ---- Host responder --------------------------------------------------------
//
// During a prompt turn the engine issues server->client JSON-RPC *requests*
// (a frame with both `method` and `id`) and blocks awaiting our reply on the
// channel it reads our own requests from (see harn-serve
// `crates/harn-serve/src/adapters/acp/transport.rs::run_acp_channel_server`:
// a frame with `id` but no `method` is routed into the engine's `pending`
// waiter map). The TS TUI answers the same requests in
// `tui/src/bridge/harn-host-server.ts::handleRequest`; this is the Rust peer.
//
// A [`HostResponder`] turns one inbound `(method, params)` into a
// [`HostResponse`]; the engine transport runs it and sends the JSON-RPC reply
// back on the request channel. The app supplies its own responder later (real
// editor/git/diagnostics facts); [`LocalHostResponder`] is a capability-free
// test fallback that implements just enough for a no-tool prompt turn to
// complete. The shipping TUI/headless path uses `BurinHostResponder` instead.

/// The reply a [`HostResponder`] produces for one inbound host request.
#[derive(Debug, Clone)]
pub enum HostResponse {
    /// JSON-RPC success `result`. `Value::Null` is a valid result — the harn
    /// pipeline's `host_call(...) ?? default` wrappers treat a null result as
    /// "capability not implemented, use the fallback", so returning null for
    /// an unimplemented `host/call` op is the faithful, non-fatal answer
    /// (matching the TS dispatcher's `default: return null`).
    Ok(Value),
    /// JSON-RPC `error` with a code + message. Use for a host request the
    /// responder genuinely cannot serve where a structured error (not a null
    /// result) is the correct signal — e.g. an unknown top-level method.
    Err { code: i64, message: String },
}

impl HostResponse {
    /// Build the JSON-RPC reply frame for request `id`.
    pub fn into_frame(self, id: Value) -> Value {
        let id = serde_json::from_value::<acp::RequestId>(id)
            .expect("request id must conform to JSON-RPC");
        let result = match self {
            HostResponse::Ok(result) => Ok(result),
            HostResponse::Err { code, message } => Err(acp::Error::new(
                i32::try_from(code).expect("JSON-RPC error code must fit i32"),
                message,
            )),
        };
        acp_value(&acp::JsonRpcMessage::wrap(acp::Response::new(id, result)))
    }
}

/// Answers the engine's server->client host requests. Implementors map one
/// `(method, params)` to a [`HostResponse`]. Kept synchronous and infallible
/// (errors are modeled in `HostResponse::Err`) so the transport pump stays
/// thin. Product event loops must dispatch responder work that can wait off
/// their UI thread.
pub trait HostResponder {
    fn respond(&self, method: &str, params: &Value) -> HostResponse;

    /// Take the turn's captured `runtime.set_result` payload, if the pipeline
    /// set one, clearing the slot. This is the SINGLE source of the turn's final
    /// reply text — the responder fills it as it dispatches the `runtime.set_result`
    /// host call, so both the headless driver and the interactive TUI read the
    /// identical post-dispatch value instead of re-parsing the `host/call` wire
    /// envelope (burin#3762). Responders that never capture a result return
    /// `None`.
    fn take_result(&self) -> Option<Value> {
        None
    }

    /// Directories outside the session's root to mount writable when the
    /// session opens or loads (ACP `additionalDirectories`). Asked once per
    /// bring-up, so the answer reflects the person's grants at that moment.
    fn session_additional_directories(&self) -> Vec<String> {
        Vec::new()
    }
}

/// JSON-RPC "method not found" code — what we return for a top-level host
/// method the responder doesn't recognize.
pub const JSONRPC_METHOD_NOT_FOUND: i64 = -32601;
pub const JSONRPC_INVALID_PARAMS: i64 = -32602;

/// Headless default [`HostResponder`]: implements the minimum to complete a
/// simple no-tool prompt turn against the in-process engine, and stubs/denies
/// the rest. Stateless; cheap to clone semantics are not needed since the
/// transport borrows it.
///
/// What a no-tool turn actually triggers (verified against harn v0.8.49
/// `crates/harn-serve/src/adapters/acp/builtins.rs::register_acp_builtins` and
/// `.../execute.rs::load_host_mcp_clients`), in order:
///   1. `host/capabilities` (params `{ "sessionId": ... }`) — advertise an
///      empty optional-host surface, because this fallback implements none.
///   2. `host/capabilities` (params `{}`) and any optional host probes — each
///      unavailable fact receives the same null fallback.
///   3. The pipeline's own `host/call`s as it runs (`runtime.pipeline_input`,
///      `workspace.project_root`,
///      `runtime.set_result`, `runtime.emit_response`, agent.* context ops,
///      ...). We return `null` for each; the pipeline's `?? default` wrappers
///      tolerate it.
///
/// `session/request_permission` only fires if the model calls a tool; we
/// auto-approve with the canonical #2639 nested outcome (the UI-routed path is
/// #1372).
#[derive(Debug, Default, Clone)]
pub struct LocalHostResponder;

impl LocalHostResponder {
    pub fn new() -> Self {
        Self
    }

    /// The capability manifest advertised on `host/capabilities`.
    ///
    /// This fallback does not implement any optional host capability, so the
    /// only truthful manifest is empty. In particular, the static manifest
    /// used by `harn check` is a compile-time ceiling across every Burin host,
    /// not a runtime surface and must never be advertised by this responder.
    pub fn capabilities() -> Value {
        json!({})
    }
}

impl HostResponder for LocalHostResponder {
    // Most default answers are static; permission decisions are the exception
    // because an automatic grant must echo an option offered in `params`.
    fn respond(&self, method: &str, params: &Value) -> HostResponse {
        match method {
            // Advertise the capability manifest. harn issues this twice during
            // setup (once with `sessionId`, once with `{}` for the MCP probe);
            // the params don't change the answer.
            "host/capabilities" => HostResponse::Ok(Self::capabilities()),

            // Echo an allow option actually offered by Harn. A malformed
            // request with no validated grant fails closed as cancelled.
            method::SESSION_REQUEST_PERMISSION => {
                let request = decode_permission_request(params);
                let outcome = request.resolve_or_cancel(|fields| {
                    fields
                        .preferred_allow_option_id()
                        .map(permission_selected_outcome)
                });
                HostResponse::Ok(outcome)
            }

            // Capability dispatch. We implement none of the host facts in the
            // headless default; returning a null *result* (not an error) is
            // the faithful answer — the pipeline's `host_call(...) ?? default`
            // wrappers treat null as "use the fallback", and bare
            // `host_call(...) ?? x` sites would *throw* on a JSON-RPC error.
            // This matches the TS dispatcher returning `null` by default.
            "host/call" => HostResponse::Ok(Value::Null),

            // `host_has(cap, op)` is answered VM-side from the cached manifest,
            // so harn rarely sends `host/has` over the wire; if it does, the
            // null/false answer is safe.
            "host/has" => HostResponse::Ok(Value::Bool(false)),

            // Minimal fs: a no-tool turn shouldn't touch these. Stub reads as
            // empty and deny writes with a structured error so an accidental
            // write surfaces instead of silently succeeding.
            "fs/read_text_file" => HostResponse::Ok(json!({ "content": "" })),
            "fs/write_text_file" => HostResponse::Err {
                code: JSONRPC_METHOD_NOT_FOUND,
                message: "fs/write_text_file not implemented by LocalHostResponder".to_string(),
            },

            // Terminal/process ops: deny — a no-tool turn never execs, and we
            // do not want the headless default silently running commands.
            m if m.starts_with("terminal/") => HostResponse::Err {
                code: JSONRPC_METHOD_NOT_FOUND,
                message: format!("{m} not implemented by LocalHostResponder"),
            },

            // `session/list` is occasionally probed; an empty list is benign.
            method::SESSION_LIST => HostResponse::Ok(json!([])),

            // Anything else: structured method-not-found.
            other => HostResponse::Err {
                code: JSONRPC_METHOD_NOT_FOUND,
                message: format!("host method '{other}' not implemented by LocalHostResponder"),
            },
        }
    }
}

// ---- ACP frame builders ---------------------------------------------------
//
// Public callers exchange `Value` with Harn's transport, but standard ACP
// payloads are built and validated by the official schema crate here.

pub(crate) fn acp_value(value: &impl Serialize) -> Value {
    serde_json::to_value(value).expect("official ACP schema values must serialize")
}

pub fn initialize_params() -> Value {
    // Harn gates legacy `user_message` and session-history updates too, but
    // they are not part of its typed extension payload list.
    let meta = serde_json::Map::from_iter([(
        "harn".to_owned(),
        json!({ "sessionUpdateExtensions": harn_protocol_generated::ACP_SESSION_UPDATES }),
    )]);
    let capabilities = acp::ClientCapabilities::new().meta(meta);
    acp_value(&acp::InitializeRequest::new(ProtocolVersion::V1).client_capabilities(capabilities))
}

/// Whether the initialized Harn runtime advertises image prompt support for the
/// configured LLM route (ACP `agentCapabilities.promptCapabilities.image`). The
/// TUI uses this to gate clipboard/`/image` attachment (#3219).
pub fn prompt_image_supported(initialize_result: &Value) -> bool {
    serde_json::from_value::<acp::InitializeResponse>(initialize_result.clone())
        .is_ok_and(|response| response.agent_capabilities.prompt_capabilities.image)
}

/// `session/set_mode` switches the ACP autonomy tier for a session. Headless
/// `--approve auto` uses `code` so Harn does not keep the default read-only
/// `ask` ceiling around the agent loop.
pub fn session_set_mode_params(session_id: &str, mode_id: &str) -> Value {
    acp_value(&acp::SetSessionModeRequest::new(
        session_id.to_string(),
        mode_id.to_string(),
    ))
}

// Harn accepts an empty content list, but rejects an empty text block. Remove
// only valid, exactly empty ACP text blocks; preserve other content and order.
pub(crate) fn without_empty_text_blocks(content: Vec<Value>) -> Vec<Value> {
    content
        .into_iter()
        .filter(|block| {
            block.get("text").and_then(Value::as_str) != Some("")
                || !matches!(
                    serde_json::from_value::<acp::ContentBlock>(block.clone()),
                    Ok(acp::ContentBlock::Text(text)) if text.text.is_empty()
                )
        })
        .collect()
}

/// `session/prompt` with text, or an empty content list when text is empty.
pub fn session_prompt_params(session_id: &str, text: &str) -> Value {
    session_prompt_content_params(
        session_id,
        vec![acp_value(&acp::ContentBlock::from(text.to_string()))],
    )
}

/// `session/prompt` with caller-supplied ACP content blocks.
pub fn session_prompt_content_params(session_id: &str, prompt: Vec<Value>) -> Value {
    let prompt = serde_json::from_value::<Vec<acp::ContentBlock>>(Value::Array(
        without_empty_text_blocks(prompt),
    ))
    .expect("prompt content must conform to ACP v1");
    acp_value(&acp::PromptRequest::new(session_id.to_string(), prompt))
}

/// `session/cancel` reads `sessionId` (string). Sent as a JSON-RPC
/// *notification* (no id) so harn's transport reader preempts the in-flight
/// `session/prompt` turn for that session: harn flips the session's
/// `cancelled` flag, aborts the running pipeline, and replies to the original
/// `session/prompt` with `{ stopReason: "cancelled" }`. See
/// `crates/harn-serve/src/adapters/acp/sessions.rs::preempt_session_interruption`.
pub fn session_cancel_params(session_id: &str) -> Value {
    acp_value(&acp::CancelNotification::new(session_id.to_string()))
}

/// Harn-owned redacted session timeline snapshot query.
pub fn session_timeline_query_params(session_id: &str) -> Value {
    json!({
        "sessionId": session_id,
        "limit": 1024,
    })
}

/// Query Harn's deterministic, typed projection for one durable session.
pub fn session_recap_query_params(session_id: &str) -> Value {
    json!({
        "sessionId": session_id,
        "runId": null,
        "turnId": null,
        "fromEventId": null,
        "limit": null,
    })
}

/// Harn-owned redacted session timeline append subscription.
pub fn session_timeline_subscribe_params(
    session_id: &str,
    subscription_id: &str,
    from_cursor: &Value,
) -> Value {
    json!({
        "sessionId": session_id,
        "subscriptionId": subscription_id,
        "fromCursor": from_cursor,
        "limit": 1024,
    })
}

/// Stop a Harn session timeline append subscription.
pub fn session_timeline_unsubscribe_params(subscription_id: &str) -> Value {
    json!({ "subscriptionId": subscription_id })
}

/// Decode `harn.session_timeline.update` notification params.
pub fn session_timeline_update(params: &Value) -> Option<(&str, &Value)> {
    let subscription_id = params.get("subscriptionId").and_then(Value::as_str)?;
    let update = params.get("update")?;
    Some((subscription_id, update))
}

/// `session/set_config_option` updates one session-scoped Harn config value.
pub fn session_set_config_option_params(session_id: &str, config_id: &str, value: &str) -> Value {
    acp_value(&acp::SetSessionConfigOptionRequest::new(
        session_id.to_string(),
        config_id.to_string(),
        value,
    ))
}

/// `session/fs_mode` switches Harn hostlib filesystem writes between
/// immediate disk writes and staged overlay writes for the active ACP session.
pub fn session_fs_mode_params(session_id: &str, mode: &str) -> Value {
    json!({
        "sessionId": session_id,
        "mode": mode,
    })
}

/// `session/fs_commit_staged` flushes pending staged filesystem writes for the
/// active ACP session. An empty path list commits every pending staged write.
pub fn session_fs_commit_staged_params(session_id: &str, paths: &[String]) -> Value {
    json!({
        "sessionId": session_id,
        "paths": paths,
    })
}

/// `session/fs_discard_staged` drops pending staged filesystem writes for the
/// active ACP session. An empty path list discards every pending staged write.
pub fn session_fs_discard_staged_params(session_id: &str, paths: &[String]) -> Value {
    json!({
        "sessionId": session_id,
        "paths": paths,
    })
}

/// `session/truncate` keeps the first `keep_first` transcript messages and
/// drops everything after them from the active ACP session.
pub fn session_truncate_params(session_id: &str, keep_first: usize, reason: &str) -> Value {
    json!({
        "sessionId": session_id,
        "keepFirst": keep_first,
        "reason": reason,
    })
}

/// `session/rollback` and `session/redo` operate on the active ACP session's
/// last completed turn checkpoint. The server owns transcript mutation and
/// file snapshot restore; the client only supplies the session id.
pub fn session_checkpoint_params(session_id: &str) -> Value {
    json!({ "sessionId": session_id })
}

/// `session/restore_tool_call` restores filesystem snapshots captured for one
/// tool call. An empty path list restores every captured path Harn can restore.
pub fn session_restore_tool_call_params(
    session_id: &str,
    tool_call_id: &str,
    paths: &[String],
) -> Value {
    json!({
        "sessionId": session_id,
        "toolCallId": tool_call_id,
        "paths": paths,
    })
}

/// One path Harn could not restore for a tool-call checkpoint.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolCallRestoreSkippedPath {
    pub path: String,
    pub reason: String,
}

/// Canonical result of restoring the filesystem snapshot identified by one
/// ACP `toolCallId`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolCallRestoreSummary {
    pub tool_call_id: String,
    #[serde(default)]
    pub restored_paths: Vec<String>,
    #[serde(default)]
    pub skipped_paths_with_reasons: Vec<ToolCallRestoreSkippedPath>,
}

pub fn decode_session_restore_tool_call_result(
    result: &Value,
) -> Result<ToolCallRestoreSummary, String> {
    let summary: ToolCallRestoreSummary = serde_json::from_value(result.clone())
        .map_err(|error| format!("invalid session/restore_tool_call result: {error}"))?;
    if summary.tool_call_id.is_empty() {
        return Err("invalid session/restore_tool_call result: empty toolCallId".to_string());
    }
    Ok(summary)
}

// ---- harn agent events (`_harn/agentEvent`) ------------------------------
//
// harn streams its `AgentEvent` taxonomy as `_harn/agentEvent` JSON-RPC
// notifications whose `params` carry `sessionId` + `kind` at the top level
// (see `emit_agent_event_ext`). Two kinds feed the spend-limit UX (burin#1480):
//
// * `iteration_end` — `params.iterationInfo` carries the loop's running
//   totals (`cost_usd`, `wall_clock_ms`) plus this iteration's `input_tokens`
//   / `output_tokens`. harn computes these from `agent_session_totals`
//   (`crates/harn-stdlib/src/stdlib/agent/loop.harn`), so this is the
//   single-source live-spend signal the HUD renders — no client recompute.
// * `budget_exhausted` — the loop hit a hard ceiling (the `@budget` /
//   `call_budget` cap, or `max_iterations`). `params.budgetKind` /
//   `params.costUsd` describe which cap fired and the final spend; the client
//   renders the blocking stop card off this.

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct ReviewChangesetCounts {
    pub files_structural: usize,
    pub files_reshaped_only: usize,
    pub files_unchanged: usize,
    pub files_degraded: usize,
    pub symbols_added: usize,
    pub symbols_removed: usize,
    pub symbols_moved: usize,
    pub symbols_renamed: usize,
    pub signatures_changed: usize,
    pub exported_signatures_changed: usize,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ReviewChangesetSymbol {
    pub name: String,
    pub kind: String,
    pub path: String,
    pub line: usize,
    pub signature: String,
    #[serde(default)]
    pub container: Option<String>,
    #[serde(default)]
    pub access_level: Option<String>,
    #[serde(default)]
    pub exported: Option<bool>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ReviewChangesetChange {
    pub kind: String,
    #[serde(default)]
    pub before: Option<ReviewChangesetSymbol>,
    #[serde(default)]
    pub after: Option<ReviewChangesetSymbol>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ReviewCandidateCaller {
    pub path: String,
    pub line: usize,
    pub signature: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ReviewCandidateCallers {
    pub symbol_name: String,
    pub relation: String,
    pub match_kind: String,
    pub precision: String,
    #[serde(default)]
    pub callers: Vec<ReviewCandidateCaller>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ReviewChangeset {
    pub schema: String,
    pub status: String,
    #[serde(default)]
    pub changes: Vec<ReviewChangesetChange>,
    #[serde(default)]
    pub candidate_callers: Vec<ReviewCandidateCallers>,
    pub counts: ReviewChangesetCounts,
}

/// The safe terminal details carried by a `budget_exhausted` agent event.
/// This is a plain wire projection, so the protocol crate stays Harn-free.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct BudgetExhaustedInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_iterations: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wall_clock_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit_value: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub projected_cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_cost_usd: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub projected_input_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub projected_output_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

#[cfg(test)]
mod tests;
