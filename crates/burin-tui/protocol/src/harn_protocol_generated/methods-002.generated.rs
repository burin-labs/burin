
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHitlRequestUpdateMetaHarn {
    #[serde(rename = "requestId")]
    pub request_id: String,
    pub kind: String,
    pub payload: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHitlRequestUpdateMeta {
    pub harn: ACPHitlRequestUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHitlRequestUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPHitlRequestUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHitlResolvedUpdateMetaHarn {
    #[serde(rename = "requestId")]
    pub request_id: String,
    pub kind: String,
    pub outcome: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHitlResolvedUpdateMeta {
    pub harn: ACPHitlResolvedUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPHitlResolvedUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPHitlResolvedUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPInferenceSpeedUpdateMetaHarn {
    #[serde(rename = "callId")]
    pub call_id: String,
    pub provider: String,
    pub model: String,
    pub phase: String,
    #[serde(rename = "isFinal")]
    pub is_final: bool,
    #[serde(rename = "elapsedMs")]
    pub elapsed_ms: u64,
    #[serde(rename = "outputTokens")]
    pub output_tokens: u64,
    #[serde(rename = "tokenSource")]
    pub token_source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "outputTokensPerSecond")]
    pub output_tokens_per_second: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "timeToFirstTokenMs")]
    pub time_to_first_token_ms: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPInferenceSpeedUpdateMeta {
    pub harn: ACPInferenceSpeedUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPInferenceSpeedUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPInferenceSpeedUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPLiveSessionClientUpdateMetaHarn {
    pub action: String,
    pub state: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPLiveSessionClientUpdateMeta {
    pub harn: ACPLiveSessionClientUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPLiveSessionClientUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPLiveSessionClientUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPLogUpdateMetaHarn {
    pub message: String,
    pub level: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(deserialize_with = "deserialize_present_session_update_value")]
    pub fields: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPLogUpdateMeta {
    pub harn: ACPLogUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPLogUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPLogUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPProgressUpdateMetaHarn {
    pub message: String,
    pub phase: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(deserialize_with = "deserialize_present_session_update_value")]
    pub data: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "pendingCount")]
    pub pending_count: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "pendingWrites")]
    pub pending_writes: Option<Vec<Value>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "totalBytes")]
    pub total_bytes: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPProgressUpdateMeta {
    pub harn: ACPProgressUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPProgressUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPProgressUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPReminderEmittedUpdateMetaHarnReminder {
    #[serde(rename = "reminderId")]
    pub reminder_id: String,
    pub tags: Vec<String>,
    pub body: String,
    #[serde(rename = "roleHint")]
    pub role_hint: String,
    #[serde(rename = "renderedRole")]
    pub rendered_role: String,
    pub source: String,
    #[serde(rename = "ttlTurns")]
    pub ttl_turns: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub authority: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPReminderEmittedUpdateMetaHarn {
    pub reminder: ACPReminderEmittedUpdateMetaHarnReminder,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPReminderEmittedUpdateMeta {
    pub harn: ACPReminderEmittedUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPReminderEmittedUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPReminderEmittedUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillActivatedUpdateMetaHarn {
    #[serde(rename = "skillName")]
    pub skill_name: String,
    pub iteration: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillActivatedUpdateMeta {
    pub harn: ACPSkillActivatedUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillActivatedUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPSkillActivatedUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillDeactivatedUpdateMetaHarn {
    #[serde(rename = "skillName")]
    pub skill_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub iteration: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillDeactivatedUpdateMeta {
    pub harn: ACPSkillDeactivatedUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillDeactivatedUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPSkillDeactivatedUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillNarrowUpdateMetaHarn {
    #[serde(rename = "removedTools")]
    pub removed_tools: Vec<String>,
    #[serde(rename = "remainingTools")]
    pub remaining_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(deserialize_with = "deserialize_present_session_update_value")]
    #[serde(rename = "keptToolDetails")]
    pub kept_tool_details: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(deserialize_with = "deserialize_present_session_update_value")]
    pub policy: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(deserialize_with = "deserialize_present_session_update_value")]
    #[serde(rename = "removedToolDetails")]
    pub removed_tool_details: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillNarrowUpdateMeta {
    pub harn: ACPSkillNarrowUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillNarrowUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPSkillNarrowUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillScopeToolsUpdateMetaHarn {
    #[serde(rename = "skillName")]
    pub skill_name: String,
    #[serde(rename = "allowedTools")]
    pub allowed_tools: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillScopeToolsUpdateMeta {
    pub harn: ACPSkillScopeToolsUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPSkillScopeToolsUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPSkillScopeToolsUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPStanceTransitionUpdateMetaHarn {
    pub phase: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "allowedTools")]
    pub allowed_tools: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub consent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "escapeTool")]
    pub escape_tool: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub justification: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPStanceTransitionUpdateMeta {
    pub harn: ACPStanceTransitionUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPStanceTransitionUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPStanceTransitionUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPStateUpdateMetaHarn {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPStateUpdateMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harn: Option<ACPStateUpdateMetaHarn>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPStateUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    pub state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "_meta")]
    pub meta: Option<ACPStateUpdateMeta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(deserialize_with = "deserialize_present_session_update_value")]
    pub error: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "stopReason")]
    pub stop_reason: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPToolSearchQueryUpdateMetaHarn {
    #[serde(rename = "toolUseId")]
    pub tool_use_id: String,
    pub name: String,
    pub query: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strategy: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPToolSearchQueryUpdateMeta {
    pub harn: ACPToolSearchQueryUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPToolSearchQueryUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPToolSearchQueryUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPToolSearchResultUpdateMetaHarn {
    #[serde(rename = "toolUseId")]
    pub tool_use_id: String,
    pub promoted: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strategy: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPToolSearchResultUpdateMeta {
    pub harn: ACPToolSearchResultUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPToolSearchResultUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPToolSearchResultUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPTranscriptCompactedUpdateMetaHarn {
    pub mode: String,
    pub strategy: String,
    #[serde(rename = "snapshotAssetId")]
    pub snapshot_asset_id: Option<String>,
    pub reason: String,
    #[serde(rename = "receiptId")]
    pub receipt_id: String,
    #[serde(rename = "schemaVersion")]
    pub schema_version: u64,
    #[serde(rename = "engineStrategy")]
    pub engine_strategy: String,
    #[serde(rename = "requestedStrategy")]
    pub requested_strategy: Option<String>,
    #[serde(rename = "resolvedThresholdTokens")]
    pub resolved_threshold_tokens: Option<u64>,
    #[serde(rename = "thresholdSource")]
    pub threshold_source: Option<String>,
    #[serde(rename = "hardLimitTokens")]
    pub hard_limit_tokens: Option<u64>,
    #[serde(rename = "archivedMessages")]
    pub archived_messages: u64,
    #[serde(rename = "estimatedTokensBefore")]
    pub estimated_tokens_before: u64,
    #[serde(rename = "estimatedTokensAfter")]
    pub estimated_tokens_after: u64,
    #[serde(rename = "instructionMode")]
    pub instruction_mode: Option<String>,
    #[serde(rename = "instructionSource")]
    pub instruction_source: Option<String>,
    #[serde(rename = "compactionPolicy")]
    pub compaction_policy: Value,
    pub recap: Value,
    #[serde(rename = "sourceMeasurement")]
    pub source_measurement: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPTranscriptCompactedUpdateMeta {
    pub harn: ACPTranscriptCompactedUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPTranscriptCompactedUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPTranscriptCompactedUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPTranscriptProjectedUpdateMetaHarn {
    pub policy: String,
    pub reason: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "droppedCount")]
    pub dropped_count: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "keptCount")]
    pub kept_count: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "prefixHash")]
    pub prefix_hash: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "providerSafetyBlocked")]
    pub provider_safety_blocked: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "reclaimedTokens")]
    pub reclaimed_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "redactedCount")]
    pub redacted_count: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "redactionPointers")]
    pub redaction_pointers: Option<Vec<Value>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "rootsConsulted")]
    pub roots_consulted: Option<Vec<Value>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPTranscriptProjectedUpdateMeta {
    pub harn: ACPTranscriptProjectedUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPTranscriptProjectedUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPTranscriptProjectedUpdateMeta,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPWorkerUpdateMetaHarn {
    #[serde(rename = "workerId")]
    pub worker_id: String,
    pub event: String,
    pub status: String,
    pub terminal: bool,
    pub metadata: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(deserialize_with = "deserialize_present_session_update_value")]
    pub audit: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replayed: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "workerMode")]
    pub worker_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "workerName")]
    pub worker_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "workerTask")]
    pub worker_task: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPWorkerUpdateMeta {
    pub harn: ACPWorkerUpdateMetaHarn,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ACPWorkerUpdate {
    #[serde(rename = "sessionUpdate")]
    pub session_update: String,
    #[serde(rename = "_meta")]
    pub meta: ACPWorkerUpdateMeta,
}

#[derive(Clone, Copy)]
enum SessionUpdateRule {
    Required,
    MinLen(u64),
    Minimum(i64),
    NonBlank,
    Choices(&'static [&'static str]),
    Present(&'static [(&'static str, SessionUpdateRule)]),
    When(
        &'static [&'static str],
        &'static [(&'static str, SessionUpdateRule)],
    ),
    RequiredForPhase,
}

fn validate_session_update(
    value: &Value,
    rules: &[(&str, SessionUpdateRule)],
) -> Result<(), String> {
    for (path, rule) in rules {
        let field = value.pointer(path);
        let reason = match rule {
            SessionUpdateRule::Required if field.is_none() => Some("is required"),
            SessionUpdateRule::MinLen(minimum)
                if field
                    .and_then(Value::as_str)
                    .is_some_and(|text| (text.chars().count() as u64) < *minimum) =>
            {
                Some("is too short")
            }
            SessionUpdateRule::Minimum(minimum)
                if field
                    .and_then(Value::as_f64)
                    .is_some_and(|number| number < *minimum as f64) =>
            {
                Some("is below its minimum")
            }
            SessionUpdateRule::NonBlank
                if field
                    .and_then(Value::as_str)
                    .is_some_and(|text| text.trim().is_empty()) =>
            {
                Some("must not be blank")
            }
            SessionUpdateRule::Choices(choices)
                if field
                    .and_then(Value::as_str)
                    .is_some_and(|text| !choices.contains(&text)) =>
            {
                Some("has an unknown value")
            }
            SessionUpdateRule::Present(children) if field.is_some() => {
                validate_session_update(value, children)?;
                None
            }
            SessionUpdateRule::When(choices, children)
                if field
                    .and_then(Value::as_str)
                    .is_some_and(|text| choices.contains(&text)) =>
            {
                validate_session_update(value, children)?;
                None
            }
            SessionUpdateRule::RequiredForPhase if field.is_none() => {
                Some("is required for this phase")
            }
            _ => None,
        };
        if let Some(reason) = reason {
            let path = path
                .trim_start_matches('/')
                .replace('/', ".")
                .replace("~1", "/")
                .replace("~0", "~");
            return Err(format!("session update {path} {reason}"));
        }
    }
    Ok(())
}

fn deserialize_present_session_update_value<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<Value>, D::Error> {
    Value::deserialize(deserializer).map(Some)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(untagged)]
pub enum ACPTypedSessionUpdate {
    Artifact(ACPArtifactUpdate),
    AvailableCommands(ACPAvailableCommandsUpdate),
    FsWatch(ACPFsWatchUpdate),
    Handoff(ACPHandoffUpdate),
    HitlRequest(ACPHitlRequestUpdate),
    HitlResolved(ACPHitlResolvedUpdate),
    InferenceSpeed(ACPInferenceSpeedUpdate),
    LiveSessionClient(ACPLiveSessionClientUpdate),
    Log(ACPLogUpdate),
    Progress(ACPProgressUpdate),
    ReminderEmitted(ACPReminderEmittedUpdate),
    SkillActivated(ACPSkillActivatedUpdate),
    SkillDeactivated(ACPSkillDeactivatedUpdate),
    SkillNarrow(ACPSkillNarrowUpdate),
    SkillScopeTools(ACPSkillScopeToolsUpdate),
    StanceTransition(ACPStanceTransitionUpdate),
    State(ACPStateUpdate),
    ToolSearchQuery(ACPToolSearchQueryUpdate),
    ToolSearchResult(ACPToolSearchResultUpdate),
    TranscriptCompacted(ACPTranscriptCompactedUpdate),
    TranscriptProjected(ACPTranscriptProjectedUpdate),
    Worker(ACPWorkerUpdate),
}

type SessionUpdateDecoder = fn(Value) -> Result<ACPTypedSessionUpdate, serde_json::Error>;

#[rustfmt::skip]
const ARTIFACT_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/artifactId", SessionUpdateRule::Required),
            ("/_meta/harn/artifactId", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/metadata", SessionUpdateRule::Required),
            ("/_meta/harn/provenance", SessionUpdateRule::Required),
            ("/_meta/harn/sizeBytes", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/spec", SessionUpdateRule::Required),
            ("/_meta/harn/title", SessionUpdateRule::Required),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const AVAILABLE_COMMANDS_UPDATE_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/availableCommands", SessionUpdateRule::Required),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const FS_WATCH_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/events", SessionUpdateRule::Required),
            ("/_meta/harn/subscriptionId", SessionUpdateRule::Required),
            ("/_meta/harn/subscriptionId", SessionUpdateRule::MinLen(1)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const HANDOFF_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/artifactId", SessionUpdateRule::Required),
            ("/_meta/harn/artifactId", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/handoff", SessionUpdateRule::Required),
            ("/_meta/harn/handoffId", SessionUpdateRule::Required),
            ("/_meta/harn/handoffId", SessionUpdateRule::MinLen(1)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const HITL_REQUEST_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/kind", SessionUpdateRule::Required),
            ("/_meta/harn/payload", SessionUpdateRule::Required),
            ("/_meta/harn/requestId", SessionUpdateRule::Required),
            ("/_meta/harn/requestId", SessionUpdateRule::MinLen(1)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const HITL_RESOLVED_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/kind", SessionUpdateRule::Required),
            ("/_meta/harn/outcome", SessionUpdateRule::Required),
            ("/_meta/harn/requestId", SessionUpdateRule::Required),
            ("/_meta/harn/requestId", SessionUpdateRule::MinLen(1)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const INFERENCE_SPEED_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/callId", SessionUpdateRule::Required),
            ("/_meta/harn/callId", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/elapsedMs", SessionUpdateRule::Required),
            ("/_meta/harn/elapsedMs", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/isFinal", SessionUpdateRule::Required),
            ("/_meta/harn/model", SessionUpdateRule::Required),
            ("/_meta/harn/outputTokens", SessionUpdateRule::Required),
            ("/_meta/harn/outputTokens", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/outputTokensPerSecond", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/phase", SessionUpdateRule::Required),
            ("/_meta/harn/phase", SessionUpdateRule::Choices(&["awaiting_first_token", "reasoning", "responding", "calling_tool", "complete"])),
            ("/_meta/harn/provider", SessionUpdateRule::Required),
            ("/_meta/harn/timeToFirstTokenMs", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/tokenSource", SessionUpdateRule::Required),
            ("/_meta/harn/tokenSource", SessionUpdateRule::Choices(&["estimated", "provider", "server"])),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const LIVE_SESSION_CLIENT_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/action", SessionUpdateRule::Required),
            ("/_meta/harn/action", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/state", SessionUpdateRule::Required),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const LOG_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/level", SessionUpdateRule::Required),
            ("/_meta/harn/message", SessionUpdateRule::Required),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const PROGRESS_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/message", SessionUpdateRule::Required),
            ("/_meta/harn/pendingCount", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/phase", SessionUpdateRule::Required),
            ("/_meta/harn/totalBytes", SessionUpdateRule::Minimum(0)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const REMINDER_EMITTED_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/reminder", SessionUpdateRule::Required),
            ("/_meta/harn/reminder", SessionUpdateRule::Present(&[
                ("/_meta/harn/reminder/body", SessionUpdateRule::Required),
                ("/_meta/harn/reminder/reminderId", SessionUpdateRule::Required),
                ("/_meta/harn/reminder/reminderId", SessionUpdateRule::MinLen(1)),
                ("/_meta/harn/reminder/renderedRole", SessionUpdateRule::Required),
                ("/_meta/harn/reminder/renderedRole", SessionUpdateRule::Choices(&["system", "developer", "user"])),
                ("/_meta/harn/reminder/roleHint", SessionUpdateRule::Required),
                ("/_meta/harn/reminder/roleHint", SessionUpdateRule::Choices(&["system", "developer", "user_block", "ephemeral_cache"])),
                ("/_meta/harn/reminder/source", SessionUpdateRule::Required),
                ("/_meta/harn/reminder/source", SessionUpdateRule::Choices(&["stdlib_provider", "hook", "bridge", "in_pipeline", "inherited"])),
                ("/_meta/harn/reminder/tags", SessionUpdateRule::Required),
                ("/_meta/harn/reminder/ttlTurns", SessionUpdateRule::Required),
            ])),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const SKILL_ACTIVATED_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/iteration", SessionUpdateRule::Required),
            ("/_meta/harn/iteration", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/skillName", SessionUpdateRule::Required),
            ("/_meta/harn/skillName", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/skillName", SessionUpdateRule::NonBlank),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const SKILL_DEACTIVATED_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/iteration", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/skillName", SessionUpdateRule::Required),
            ("/_meta/harn/skillName", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/skillName", SessionUpdateRule::NonBlank),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const SKILL_NARROW_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/remainingTools", SessionUpdateRule::Required),
            ("/_meta/harn/removedTools", SessionUpdateRule::Required),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const SKILL_SCOPE_TOOLS_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/allowedTools", SessionUpdateRule::Required),
            ("/_meta/harn/skillName", SessionUpdateRule::Required),
            ("/_meta/harn/skillName", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/skillName", SessionUpdateRule::NonBlank),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const STANCE_TRANSITION_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/phase", SessionUpdateRule::Required),
            ("/_meta/harn/phase", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/phase", SessionUpdateRule::NonBlank),
            ("/_meta/harn/phase", SessionUpdateRule::When(&["write_access_granted", "write_access_denied"], &[
                ("/_meta/harn/escapeTool", SessionUpdateRule::RequiredForPhase),
                ("/_meta/harn/escapeTool", SessionUpdateRule::Required),
                ("/_meta/harn/escapeTool", SessionUpdateRule::MinLen(1)),
                ("/_meta/harn/escapeTool", SessionUpdateRule::NonBlank),
            ])),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const STATE_UPDATE_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/sessionUpdate", SessionUpdateRule::Required),
    ("/state", SessionUpdateRule::Required),
    ("/state", SessionUpdateRule::Choices(&["running", "idle"])),
];

#[rustfmt::skip]
const TOOL_SEARCH_QUERY_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/name", SessionUpdateRule::Required),
            ("/_meta/harn/name", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/query", SessionUpdateRule::Required),
            ("/_meta/harn/toolUseId", SessionUpdateRule::Required),
            ("/_meta/harn/toolUseId", SessionUpdateRule::MinLen(1)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const TOOL_SEARCH_RESULT_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/promoted", SessionUpdateRule::Required),
            ("/_meta/harn/toolUseId", SessionUpdateRule::Required),
            ("/_meta/harn/toolUseId", SessionUpdateRule::MinLen(1)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const TRANSCRIPT_COMPACTED_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/archivedMessages", SessionUpdateRule::Required),
            ("/_meta/harn/archivedMessages", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/compactionPolicy", SessionUpdateRule::Required),
            ("/_meta/harn/engineStrategy", SessionUpdateRule::Required),
            ("/_meta/harn/estimatedTokensAfter", SessionUpdateRule::Required),
            ("/_meta/harn/estimatedTokensAfter", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/estimatedTokensBefore", SessionUpdateRule::Required),
            ("/_meta/harn/estimatedTokensBefore", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/hardLimitTokens", SessionUpdateRule::Required),
            ("/_meta/harn/hardLimitTokens", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/instructionMode", SessionUpdateRule::Required),
            ("/_meta/harn/instructionSource", SessionUpdateRule::Required),
            ("/_meta/harn/mode", SessionUpdateRule::Required),
            ("/_meta/harn/reason", SessionUpdateRule::Required),
            ("/_meta/harn/recap", SessionUpdateRule::Required),
            ("/_meta/harn/receiptId", SessionUpdateRule::Required),
            ("/_meta/harn/requestedStrategy", SessionUpdateRule::Required),
            ("/_meta/harn/resolvedThresholdTokens", SessionUpdateRule::Required),
            ("/_meta/harn/resolvedThresholdTokens", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/schemaVersion", SessionUpdateRule::Required),
            ("/_meta/harn/schemaVersion", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/snapshotAssetId", SessionUpdateRule::Required),
            ("/_meta/harn/sourceMeasurement", SessionUpdateRule::Required),
            ("/_meta/harn/strategy", SessionUpdateRule::Required),
            ("/_meta/harn/thresholdSource", SessionUpdateRule::Required),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const TRANSCRIPT_PROJECTED_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/droppedCount", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/keptCount", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/policy", SessionUpdateRule::Required),
            ("/_meta/harn/reason", SessionUpdateRule::Required),
            ("/_meta/harn/reclaimedTokens", SessionUpdateRule::Minimum(0)),
            ("/_meta/harn/redactedCount", SessionUpdateRule::Minimum(0)),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

#[rustfmt::skip]
const WORKER_UPDATE_RULES: &[(&str, SessionUpdateRule)] = &[
    ("/_meta", SessionUpdateRule::Required),
    ("/_meta", SessionUpdateRule::Present(&[
        ("/_meta/harn", SessionUpdateRule::Required),
        ("/_meta/harn", SessionUpdateRule::Present(&[
            ("/_meta/harn/event", SessionUpdateRule::Required),
            ("/_meta/harn/event", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/event", SessionUpdateRule::NonBlank),
            ("/_meta/harn/metadata", SessionUpdateRule::Required),
            ("/_meta/harn/status", SessionUpdateRule::Required),
            ("/_meta/harn/status", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/status", SessionUpdateRule::NonBlank),
            ("/_meta/harn/terminal", SessionUpdateRule::Required),
            ("/_meta/harn/workerId", SessionUpdateRule::Required),
            ("/_meta/harn/workerId", SessionUpdateRule::MinLen(1)),
            ("/_meta/harn/workerId", SessionUpdateRule::NonBlank),
        ])),
    ])),
    ("/sessionUpdate", SessionUpdateRule::Required),
];

impl<'de> Deserialize<'de> for ACPTypedSessionUpdate {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = Value::deserialize(deserializer)?;
        let (rules, decode): (&[(&str, SessionUpdateRule)], SessionUpdateDecoder) =
            match value.get("sessionUpdate").and_then(Value::as_str) {
                Some("artifact") => (ARTIFACT_RULES, |value| {
                    serde_json::from_value(value).map(Self::Artifact)
                }),
                Some("available_commands_update") => (AVAILABLE_COMMANDS_UPDATE_RULES, |value| {
                    serde_json::from_value(value).map(Self::AvailableCommands)
                }),
                Some("fs_watch") => (FS_WATCH_RULES, |value| {
                    serde_json::from_value(value).map(Self::FsWatch)
                }),
                Some("handoff") => (HANDOFF_RULES, |value| {
                    serde_json::from_value(value).map(Self::Handoff)
                }),
                Some("hitl_request") => (HITL_REQUEST_RULES, |value| {
                    serde_json::from_value(value).map(Self::HitlRequest)
                }),
                Some("hitl_resolved") => (HITL_RESOLVED_RULES, |value| {
                    serde_json::from_value(value).map(Self::HitlResolved)
                }),
                Some("inference_speed") => (INFERENCE_SPEED_RULES, |value| {
                    serde_json::from_value(value).map(Self::InferenceSpeed)
                }),
                Some("live_session_client") => (LIVE_SESSION_CLIENT_RULES, |value| {
                    serde_json::from_value(value).map(Self::LiveSessionClient)
                }),
                Some("log") => (LOG_RULES, |value| {
                    serde_json::from_value(value).map(Self::Log)
                }),
                Some("progress") => (PROGRESS_RULES, |value| {
                    serde_json::from_value(value).map(Self::Progress)
                }),
                Some("reminder_emitted") => (REMINDER_EMITTED_RULES, |value| {
                    serde_json::from_value(value).map(Self::ReminderEmitted)
                }),
                Some("skill_activated") => (SKILL_ACTIVATED_RULES, |value| {
                    serde_json::from_value(value).map(Self::SkillActivated)
                }),
                Some("skill_deactivated") => (SKILL_DEACTIVATED_RULES, |value| {
                    serde_json::from_value(value).map(Self::SkillDeactivated)
                }),
                Some("skill_narrow") => (SKILL_NARROW_RULES, |value| {
                    serde_json::from_value(value).map(Self::SkillNarrow)
                }),
                Some("skill_scope_tools") => (SKILL_SCOPE_TOOLS_RULES, |value| {
                    serde_json::from_value(value).map(Self::SkillScopeTools)
                }),
                Some("stance_transition") => (STANCE_TRANSITION_RULES, |value| {
                    serde_json::from_value(value).map(Self::StanceTransition)
                }),
                Some("state_update") => (STATE_UPDATE_RULES, |value| {
                    serde_json::from_value(value).map(Self::State)
                }),
                Some("tool_search_query") => (TOOL_SEARCH_QUERY_RULES, |value| {
                    serde_json::from_value(value).map(Self::ToolSearchQuery)
                }),
                Some("tool_search_result") => (TOOL_SEARCH_RESULT_RULES, |value| {
                    serde_json::from_value(value).map(Self::ToolSearchResult)
                }),
                Some("transcript_compacted") => (TRANSCRIPT_COMPACTED_RULES, |value| {
                    serde_json::from_value(value).map(Self::TranscriptCompacted)
                }),
                Some("transcript_projected") => (TRANSCRIPT_PROJECTED_RULES, |value| {
                    serde_json::from_value(value).map(Self::TranscriptProjected)
                }),
                Some("worker_update") => (WORKER_UPDATE_RULES, |value| {
                    serde_json::from_value(value).map(Self::Worker)
                }),
                _ => return Err(serde::de::Error::custom("unknown typed session update")),
            };
        validate_session_update(&value, rules).map_err(serde::de::Error::custom)?;
        decode(value).map_err(serde::de::Error::custom)
    }
}

pub const HARN_PREPARED_SESSION_SCHEMA: &str = "harn.prepared_session.v1";
pub const HARN_PREPARED_SESSION_STATES: &[&str] = &[
    "needs_approval",
    "ready",
    "blocked",
    "active",
    "delta",
    "stopped",
    "pivoted",
    "terminal",
];
pub const HARN_PREPARED_SESSION_COMMANDS: &[&str] = &[
    "approval_decision",
    "attach",
    "turn",
    "request_delta",
    "stop",
    "pivot",
    "finish",
];
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPreparedSessionApprovalDecision {
    pub request_id: String,
    pub batch_fingerprint: String,
    pub approved: bool,
    pub decider: String,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPreparedSessionBinding {
    pub session_id: String,
    pub workspace_fingerprint: String,
    pub runtime: Value,
    pub consumer: Value,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPreparedRuntimeAttachment {
    pub session_id: String,
    pub workspace_fingerprint: String,
    pub runtime: Value,
    pub consumer: Value,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPreparedSessionLease {
    pub schema: String,
    pub session_id: String,
    pub session_fingerprint: String,
    pub plan_fingerprint: String,
    pub binding: HarnPreparedSessionBinding,
    pub intent: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval: Option<HarnPreparedSessionApprovalDecision>,
    pub issued_at_ms: u64,
    pub expires_at_ms: u64,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPreparedSessionUpdate {
    pub state: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub batch: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lease: Option<HarnPreparedSessionLease>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diagnostics: Option<Vec<Value>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<Value>,
}

pub const HARN_SESSION_RECAP_QUERY_METHOD: &str = "harn.session_recap.query";
pub const HARN_SESSION_RECAP_SCHEMA_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapCompletionState {
    Open,
    Complete,
    Incomplete,
    Unassigned,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapToolState {
    Open,
    Completed,
    Failed,
    Incomplete,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapPlanStepStatus {
    Pending,
    InProgress,
    Completed,
    Blocked,
    Cancelled,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapPlanEventKind {
    Created,
    Updated,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapProgressStatus {
    Pending,
    InProgress,
    Completed,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapProgressPriority {
    High,
    Medium,
    Low,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapVerificationStatus {
    Passed,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HarnSessionRecapUnavailableReason {
    JournalUnavailable,
    SessionMissing,
    ProjectionFailed,
    AdmissionTerminal,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapQuery {
    pub session_id: String,
    pub run_id: Option<String>,
    pub turn_id: Option<String>,
    pub from_event_id: Option<u64>,
    pub limit: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapCursor {
    pub last_event_id: Option<u64>,
    pub next_event_id: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapCoverage {
    pub scanned: usize,
    pub matched: usize,
    pub pending: usize,
    pub unassigned: usize,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapSourceEvent {
    pub event_id: u64,
    pub record_hash: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapSource {
    pub first_event_id: Option<u64>,
    pub last_event_id: Option<u64>,
    pub events: Vec<HarnSessionRecapSourceEvent>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapTextFact {
    pub text: String,
    pub source_event_id: u64,
    pub message_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapVerificationFact {
    pub schema: String,
    pub status: HarnSessionRecapVerificationStatus,
    pub verified_paths: Vec<String>,
    pub source_event_id: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapToolExchange {
    pub tool_call_id: String,
    pub tool_name: Option<String>,
    pub state: HarnSessionRecapToolState,
    pub call_observed: bool,
    pub result_observed: bool,
    pub input: Option<Value>,
    pub output: Option<Value>,
    pub verification: Option<HarnSessionRecapVerificationFact>,
    pub source_event_ids: Vec<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapPlanStep {
    pub id: String,
    pub content: String,
    pub status: HarnSessionRecapPlanStepStatus,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapPlanEventFact {
    pub kind: HarnSessionRecapPlanEventKind,
    pub event_id: String,
    pub input_revision_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapPlanFact {
    pub document_id: String,
    pub revision_id: String,
    pub title: String,
    pub summary: String,
    pub steps: Vec<HarnSessionRecapPlanStep>,
    pub event: Option<HarnSessionRecapPlanEventFact>,
    pub source_event_id: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapProgressEntry {
    pub content: String,
    pub status: HarnSessionRecapProgressStatus,
    pub priority: Option<HarnSessionRecapProgressPriority>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapProgressFact {
    pub message: Option<String>,
    pub entries: Vec<HarnSessionRecapProgressEntry>,
    pub replace: bool,
    pub source_event_id: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapTerminalFact {
    pub state: HarnSessionRecapCompletionState,
    pub final_status: Option<String>,
    pub stop_reason: Option<String>,
    pub kind: Option<String>,
    pub owner: Option<String>,
    pub reason: Option<String>,
    pub source_event_id: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapIteration {
    pub iteration: Option<i64>,
    pub state: HarnSessionRecapCompletionState,
    pub assistant_text: Vec<HarnSessionRecapTextFact>,
    pub tools: Vec<HarnSessionRecapToolExchange>,
    pub plans: Vec<HarnSessionRecapPlanFact>,
    pub progress: Vec<HarnSessionRecapProgressFact>,
    pub source_event_ids: Vec<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionPromptTurnRecap {
    pub turn_id: String,
    pub run_id: String,
    pub state: HarnSessionRecapCompletionState,
    pub prompts: Vec<HarnSessionRecapTextFact>,
    pub iterations: Vec<HarnSessionRecapIteration>,
    pub terminal: Option<HarnSessionRecapTerminalFact>,
    pub source_event_ids: Vec<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HarnSessionRecapSnapshot {
    pub schema_version: u32,
    pub session_id: String,
    pub query: HarnSessionRecapQuery,
    pub cursor: HarnSessionRecapCursor,
    pub coverage: HarnSessionRecapCoverage,
    pub source: HarnSessionRecapSource,
    pub content_hash: String,
    pub projection_hash: String,
    pub turns: Vec<HarnSessionPromptTurnRecap>,
    #[serde(default)]
    pub extensions: std::collections::BTreeMap<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case", deny_unknown_fields)]
pub enum HarnSessionRecapAvailability {
    Available {
        snapshot: Box<HarnSessionRecapSnapshot>,
    },
    Unavailable {
        reason: HarnSessionRecapUnavailableReason,
    },
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanAuthor {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanSource {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub uri: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanStep {
    pub id: String,
    pub content: String,
    pub status: String,
    pub priority: Option<Value>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanApproval {
    pub state: HarnPlanApprovalState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approved_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reviewer: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reviewers: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanArtifact {
    #[serde(rename = "_type")]
    pub type_name: String,
    pub schema_version: String,
    pub id: String,
    pub tool: String,
    pub title: String,
    pub summary: String,
    pub steps: Vec<HarnPlanStep>,
    pub assumptions: Vec<String>,
    pub open_questions: Vec<String>,
    pub verification_commands: Vec<String>,
    pub approval: HarnPlanApproval,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HarnPlanRevision {
    pub revision_id: String,
    pub markdown: String,
    pub plan: HarnPlanArtifact,
    pub author: HarnPlanAuthor,
    pub source: HarnPlanSource,
    pub created_at: String,
    pub operation: HarnPlanRevisionOperation,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_revision_id: Option<String>,
}
