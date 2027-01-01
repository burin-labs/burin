//
//  AgentDelegate.swift
//  BurinCore
//
//  Protocol for receiving agent loop events.
//  BurinApp's ConversationManager implements this for GUI sessions.
//

import Foundation

/// Events emitted by the AgentRunner during a turn. All methods have default no-op implementations.
public protocol AgentDelegate: AnyObject, Sendable {
    // MARK: - Streaming text

    /// A text delta arrived from the LLM
    func agentDidReceiveTextDelta(_ delta: String, nodeId: UUID)

    /// A thinking/reasoning delta arrived
    func agentDidReceiveThinkingDelta(_ delta: String, nodeId: UUID)

    // MARK: - Tool calls

    /// A tool call started streaming
    func agentDidStartToolCall(id: String, name: String, nodeId: UUID)

    /// Tool input JSON accumulated
    func agentDidAccumulateToolInput(_ partial: String, nodeId: UUID)

    /// Tool call input complete, about to execute
    func agentDidCompleteToolInput(id: String, name: String, input: [String: Any], nodeId: UUID)

    /// A tool produced a live output line (streaming commands)
    func agentDidReceiveToolProgress(_ line: String, toolNodeId: UUID)

    /// A tool call finished executing
    func agentDidFinishToolCall(id: String, name: String, result: String, isError: Bool, nodeId: UUID)

    // MARK: - Loop lifecycle

    /// A new LLM turn started (iteration N)
    func agentDidStartIteration(_ iteration: Int)

    /// The LLM finished streaming (before tool execution)
    func agentDidReceiveWebSearchResult(url: String, title: String, snippet: String)

    /// The agent loop completed
    func agentDidComplete(summary: String?)

    /// The agent loop was cancelled
    func agentDidCancel()

    /// The agent encountered a fatal error
    func agentDidFail(error: String)

    /// A new assistant text node was created; returns its UUID for further updates
    func agentDidCreateTextNode() -> UUID

    /// Bind displayed messages to the history identity supplied by Harn.
    func agentDidBindHistoryAnchor(_ anchor: HarnHistoryAnchor, nodeId: UUID)
    func agentDidBindUserHistoryAnchor(_ anchor: HarnHistoryAnchor, messageId: String)

    /// An assistant text node received its last delta
    func agentDidFinishTextNode(_ nodeId: UUID)

    /// A new thinking node was created; returns its UUID
    func agentDidCreateThinkingNode(initialText: String) -> UUID

    /// A new tool call node was created; returns its UUID
    func agentDidCreateToolNode(name: String) -> UUID

    /// Progress update
    func agentDidUpdateProgress(_ progress: AgentProgress)

    /// Warning message to show to the user
    func agentDidReceiveWarning(_ message: String)

    /// A Harn pipeline log line at warn or error level, carrying its structured
    /// diagnostic code. Hosts classify it by code (`TranscriptNoticeClass`) to
    /// decide whether it earns a row at the reader's transcript density.
    func agentDidReceiveNotice(_ notice: TranscriptNotice)

    /// A typed Harn agent event was surfaced to the host. Return `true` when
    /// the host consumed the event and does not need the legacy warning banner.
    func agentDidReceiveHarnAgentEvent(_ event: HarnAgentEventParams) -> Bool

    /// Harn produced the semantic summary rendered above ordinary review hunks.
    func agentReviewChangesetUpdated(_ changeset: HarnReviewChangeset)

    /// Redirect URI to hand to Harn when an MCP OAuth flow is initiated
    /// from this client. GUI surfaces use an app URL scheme; terminal
    /// surfaces can return nil and let Harn use its loopback default.
    func agentMCPAuthorizationRedirectURI() -> String?

    /// Harn returned a browser authorization URL for an MCP server. Hosts
    /// should surface this as a clickable link and may open it automatically.
    func agentDidReceiveMCPAuthorizationLink(_ authorization: HarnMCPAuthorizationLink)

    /// Harn completed a previously registered MCP OAuth callback.
    func agentDidCompleteMCPAuthorization(_ completion: HarnMCPOAuthCallbackCompletion)

    /// Harn emitted a first-class reminder lifecycle event. Hosts render
    /// this on a distinct lane from user, assistant, thinking, and tool
    /// output.
    func agentDidEmitReminder(_ reminder: ReminderEntry)

    /// Harn emitted a rich artifact (chart / diagram / table) via the
    /// canonical `artifact` session/update variant. Hosts render the live
    /// spec on a distinct lane (GUI sidebar / TUI fallback); the shared
    /// transcript store already holds the upserted row.
    func agentDidEmitArtifact(_ artifact: ArtifactEntry)

    /// Harn emitted a typed persona handoff artifact. GUI surfaces use this
    /// to populate the handoff inbox while the shared transcript store
    /// renders the timeline row.
    func agentDidReceiveHandoff(_ event: HandoffEventEntry)

    /// Harn emitted a `channel_emit_receipt` session/update event — one
    /// channel `emit(...)` call landed on the audit stream. Hosts render
    /// this as a channels-row transcript card (issue #962) and forward
    /// it to the inspector.
    func agentDidObserveChannelEmit(_ receipt: ChannelEmitReceipt)

    /// Harn emitted a `channel_match_receipt` session/update event — a
    /// registered binding fired in response to a prior emit. Hosts pair
    /// it visually with the originating emit card.
    func agentDidObserveChannelMatch(_ receipt: ChannelMatchReceipt)

    /// Harn emitted a `drain_decision` session/update event — the
    /// settlement agent committed to an action on one unsettled item.
    /// Hosts render this as a drain-decision transcript card with
    /// Override / Undo affordances (issue #960).
    func agentDidObserveDrainDecision(_ decision: DrainDecision)

    /// Harn delivered a previously-injected user message at the next
    /// agent-loop boundary (`session/update` `user_message`). Hosts should
    /// look up the local optimistic bubble by `messageId` and flip its
    /// pending state to `delivered`. Default implementation is a no-op so
    /// host types can opt in incrementally.
    func agentDidDeliverInjectedUserMessage(messageId: String, content: String?)

    /// An exploration query started
    func agentDidStartExploration(_ query: String, kind: String)

    /// An exploration query finished
    func agentDidFinishExploration(_ query: String, snippetCount: Int)

    // MARK: - User questions

    /// The agent wants to ask the user a clarification question.
    /// Return the user's answer, or nil if the user declines / environment doesn't support it.
    /// Host: prompts on stdin. IDE: shows a modal input.
    func agentDidAskQuestion(_ question: AgentQuestionRequest) async -> String?

    /// Whether a person can answer `agentDidAskQuestion` now. The pipeline asks
    /// only then; elsewhere an unclear request goes ahead without a question.
    func agentCanAskQuestion() async -> Bool

    /// Rich permission request emitted by Harn's approval-policy evaluator.
    /// Hosts should render `policyDecision` metadata when present and may
    /// return rewritten args for approval edits.
    func agentShouldExecuteTool(_ request: PermissionApprovalRequest) async -> AgentToolApprovalDecision

    /// A call Harn held only because the folder is untrusted. The host asks the
    /// person once whether to trust the folder; trusting records it and answers
    /// the call as a trusted folder would. Hosts with no person refuse.
    func agentShouldTrustWorkspace(for request: PermissionApprovalRequest) async -> AgentToolApprovalDecision

    /// True once when a person just allowed this tool and exact command on its
    /// card, so its command gate shows no second card. Hosts with no person have none.
    func agentConsumeCardApproval(tool: String, command: String) async -> Bool

    /// The call ended, so a yes it never spent on its gate must not outlive it.
    func agentReleaseCardApproval(toolCallId: String) async

    // MARK: - Plan mode

    /// The agent emitted a structured plan via the `emit_plan` tool in plan mode.
    /// `plan` is the parsed JSON payload (schema-compatible with `first_order_plan`:
    /// `mode | direction | targets | grounding | tasks | verification | unknowns | ready`).
    /// `rawText` is the canonical JSON encoding the host can replay through any plan
    /// parser. The host renders it in a plan-approval surface (IDE plan card, TUI plan
    /// preview, host inline approval). Returns `true` if the plan was accepted into a
    /// pending-approval slot, `false` otherwise — the agent's `emit_plan` tool result
    /// reflects the boolean. Default: a no-op that accepts every plan.
    func agentDidEmitPlan(plan: [String: Any], rawText: String) async -> Bool

    // MARK: - Debug trace

    /// A builtin was dispatched from the VM
    func agentDidPerformBuiltinCall(name: String, args: String, result: String, durationSeconds: Double)

    /// A host_call was dispatched
    func agentDidPerformHostCall(name: String, args: String, result: String, durationSeconds: Double)

    // MARK: - Call lifecycle (delegate-driven LLM progress)

    /// A call (LLM, tool, or builtin) has started.
    func agentDidStartCall(
        callId: String, callType: String, name: String, script: String?, metadata: [String: Any]
    )

    // swiftlint:disable:next function_parameter_count
    func agentDidEndCall(
        callId: String, callType: String, name: String, script: String?,
        durationMs: Int, status: String, metadata: [String: Any]
    )

    /// Harn's speed measurement of one model call, live or settled.
    func agentDidMeasureInferenceSpeed(_ speed: HarnACPInferenceSpeedUpdateMetaHarn)

    // MARK: - Skills & Tool Vault
    //
    // Harn's session/update stream emits three skill lifecycle events
    // (`skill_activated`, `skill_deactivated`, `skill_scope_tools`) and
    // two tool-search transcript events (`tool_search_query`,
    // `tool_search_result`). The bridge routes both flat and nested
    // ACP payloads through this same delegate surface, so host and IDE
    // consumers stay aligned on skill activation and tool-promotion UI.

    /// Harn matched and activated a skill for this turn. `reason` is a
    /// free-form string describing why the skill was activated (e.g.
    /// "metadata match", "path auto-trigger").
    func agentSkillActivated(name: String, iteration: Int, reason: String?)

    /// Harn deactivated a previously-active skill (e.g. because a new
    /// turn picked a different skill, or the loop ended).
    func agentSkillDeactivated(name: String, iteration: Int)

    /// Harn narrowed the visible tool vocabulary for the active skill.
    /// `allowedTools` is the schema-visible tool-name list post-filter.
    func agentSkillScopeTools(skillName: String, allowedTools: [String])

    /// Harn emitted the per-turn skill activation/load-state checkpoint.
    /// This includes skills that were shown, omitted, eligible, or later
    /// loaded, so UIs can explain both positive and negative skill routing.
    func agentSkillStatesUpdated(_ states: [SkillStateSnapshot])

    /// The model called the synthetic `__harn_tool_search` tool (or an
    /// Anthropic-native `server_tool_use` block) to find tools by
    /// keyword. `strategy` is the ranking strategy ("bm25" etc.);
    /// `mode` is `"client"` for in-VM BM25 or `"anthropic"` for the
    /// native provider-side path.
    func agentToolSearchQuery(query: String, strategy: String?, mode: String?)

    /// Harn finished a tool-search run. `promoted` is the list of
    /// tool names just promoted into the next turn's contract prompt.
    func agentToolSearchResult(promoted: [String], strategy: String?, mode: String?)
}

// MARK: - Default implementations (no-ops)

public extension AgentDelegate {
    func agentDidReceiveTextDelta(_ delta: String, nodeId: UUID) {}
    func agentDidReceiveThinkingDelta(_ delta: String, nodeId: UUID) {}
    func agentDidStartToolCall(id: String, name: String, nodeId: UUID) {}
    func agentDidAccumulateToolInput(_ partial: String, nodeId: UUID) {}
    func agentDidCompleteToolInput(id: String, name: String, input: [String: Any], nodeId: UUID) {}
    func agentDidReceiveToolProgress(_ line: String, toolNodeId: UUID) {}
    func agentDidFinishToolCall(id: String, name: String, result: String, isError: Bool, nodeId: UUID) {}
    func agentDidStartIteration(_ iteration: Int) {}
    func agentDidReceiveWebSearchResult(url: String, title: String, snippet: String) {}
    func agentDidComplete(summary: String?) {}
    func agentDidCancel() {}
    func agentDidFail(error: String) {}
    func agentDidCreateTextNode() -> UUID { UUID() }
    func agentDidBindHistoryAnchor(_ anchor: HarnHistoryAnchor, nodeId: UUID) {}
    func agentDidBindUserHistoryAnchor(_ anchor: HarnHistoryAnchor, messageId: String) {}
    func agentDidFinishTextNode(_ nodeId: UUID) {}
    func agentDidCreateThinkingNode(initialText: String) -> UUID { UUID() }
    func agentDidCreateToolNode(name: String) -> UUID { UUID() }
    func agentDidUpdateProgress(_ progress: AgentProgress) {}
    func agentDidReceiveWarning(_ message: String) {}
    func agentDidReceiveNotice(_ notice: TranscriptNotice) {}
    func agentDidReceiveHarnAgentEvent(_ event: HarnAgentEventParams) -> Bool { false }
    func agentReviewChangesetUpdated(_ changeset: HarnReviewChangeset) {}
    func agentMCPAuthorizationRedirectURI() -> String? { nil }
    func agentDidReceiveMCPAuthorizationLink(_ authorization: HarnMCPAuthorizationLink) {}
    func agentDidCompleteMCPAuthorization(_ completion: HarnMCPOAuthCallbackCompletion) {}
    func agentDidEmitReminder(_ reminder: ReminderEntry) {}
    func agentDidEmitArtifact(_ artifact: ArtifactEntry) {}
    func agentDidReceiveHandoff(_ event: HandoffEventEntry) {}
    func agentDidObserveChannelEmit(_ receipt: ChannelEmitReceipt) {}
    func agentDidObserveChannelMatch(_ receipt: ChannelMatchReceipt) {}
    func agentDidObserveDrainDecision(_ decision: DrainDecision) {}
    func agentDidDeliverInjectedUserMessage(messageId: String, content: String?) {}
    func agentDidStartExploration(_ query: String, kind: String) {}
    func agentDidFinishExploration(_ query: String, snippetCount: Int) {}
    func agentDidAskQuestion(_ question: AgentQuestionRequest) async -> String? { nil }
    func agentCanAskQuestion() async -> Bool { false }
    func agentShouldExecuteTool(_ request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        AgentToolApprovalDecision(approved: true)
    }
    func agentShouldTrustWorkspace(for request: PermissionApprovalRequest) async -> AgentToolApprovalDecision {
        AgentToolApprovalDecision(approved: false, reason: PermissionPolicyStore.untrustedFolderRefusal)
    }
    func agentConsumeCardApproval(tool: String, command: String) async -> Bool { false }
    func agentReleaseCardApproval(toolCallId: String) async {}
    func agentDidEmitPlan(plan: [String: Any], rawText: String) async -> Bool { true }
    func agentDidPerformBuiltinCall(name: String, args: String, result: String, durationSeconds: Double) {}
    func agentDidPerformHostCall(name: String, args: String, result: String, durationSeconds: Double) {}
    func agentDidStartCall(
        callId: String, callType: String, name: String, script: String?, metadata: [String: Any]
    ) {}
    // swiftlint:disable:next function_parameter_count
    func agentDidEndCall(
        callId: String, callType: String, name: String, script: String?,
        durationMs: Int, status: String, metadata: [String: Any]
    ) {}
    func agentDidMeasureInferenceSpeed(_ speed: HarnACPInferenceSpeedUpdateMetaHarn) {}
    func agentSkillActivated(name: String, iteration: Int, reason: String?) {}
    func agentSkillDeactivated(name: String, iteration: Int) {}
    func agentSkillScopeTools(skillName: String, allowedTools: [String]) {}
    func agentSkillStatesUpdated(_ states: [SkillStateSnapshot]) {}
    func agentToolSearchQuery(query: String, strategy: String?, mode: String?) {}
    func agentToolSearchResult(promoted: [String], strategy: String?, mode: String?) {}
}
