//
//  HarnAgentEventParams+Projection.swift
//  BurinCore
//
//  Burin's reading of Harn's generated `_harn/agentEvent` binding: product
//  wording, banners, trace metadata, and the checkpoints Burin owns.
//

import Foundation

private let agentEventLogger = BurinLogger(subsystem: "com.burin.code", category: "HarnAgentEventParams")

extension HarnAgentEventParams {
    /// Decode notification params, or `nil` when they are not an agent event
    /// this binding names. A drop is logged: a pinned Harn should never send one.
    public init?(_ params: ACPValue?) {
        guard let params, params.objectValue != nil else { return nil }
        do {
            self = try JSONDecoder().decode(HarnAgentEventParams.self, from: JSONEncoder().encode(params))
        } catch {
            agentEventLogger.warning("Dropped an agent event the Harn binding could not decode: \(error)")
            return nil
        }
    }

    /// Every params member, including those of a body Harn does not type.
    public var metadata: [String: ACPValue] { fields }

    public var iteration: Int? { fields["iteration"]?.intValue }

    public var feedbackKind: String? {
        guard case .feedbackInjected(let body) = payload else { return nil }
        return body.feedbackKind
    }

    public var stopReason: String? {
        guard case .finalWrapup(let body) = payload else { return nil }
        return body.stopReason
    }

    /// A stuck-loop signal's requested repair (`escalate`, `handoff`, …).
    public var action: String? { fields["action"]?.stringValue.trimmedNonEmpty }

    public var terminal: Bool { fields["terminal"]?.boolValue ?? false }

    public var message: String? {
        switch payload {
        case .feedbackInjected(let body): return body.content
        case .boundaryFailure(let body): return body.detail
        case .progressReported(let body): return body.message
        case .budgetExhausted(let body):
            return TurnStopNotices.budgetCeilingSentence(
                kind: body.limit ?? body.budgetKind,
                maxIterations: body.maxIterations,
                limitValue: body.limitValue,
                spentUsd: body.sessionCostUsd ?? body.costUsd,
                wallClockMs: body.wallClockMs
            )
        case .loopStuck:
            return fields["message"]?.stringValue ?? fields["reason"]?.stringValue
                ?? fields["detail"]?.stringValue
        default: return nil
        }
    }

    public var toolCallAudit: HarnAgentEventToolCallAudit? {
        guard case .toolCallAudit(let body) = payload else { return nil }
        return body
    }

    public var mcpAuthRequired: HarnAgentEventMcpAuthRequired? {
        guard case .mcpAuthRequired(let body) = payload else { return nil }
        return body
    }

    /// The body of a `typed_checkpoint`, whose schema Burin or Harn names.
    var checkpoint: [String: ACPValue]? {
        guard case .typedCheckpoint(let body) = payload else { return nil }
        return body.checkpoint.objectValue
    }

    public var skillStates: [SkillStateSnapshot]? {
        guard let checkpoint, checkpoint["schema"]?.stringValue == "burin.skill_state.v1" else { return nil }
        return (checkpoint["states"]?.arrayValue ?? []).compactMap { SkillStateSnapshot(value: $0) }
    }

    public var contextSnapshot: HarnContextSnapshot? {
        checkpoint.flatMap { HarnContextSnapshot(checkpoint: $0) }
    }

    public var guidanceResolution: HarnGuidanceResolution? {
        checkpoint.flatMap { HarnGuidanceResolution(checkpoint: $0) }
    }

    public var reviewChangeset: HarnReviewChangeset? {
        checkpoint.flatMap { HarnReviewChangeset(checkpoint: $0) }
    }

    public var permissionActivity: HarnToolPermissionActivityRecord? {
        guard let checkpoint,
              checkpoint["schema"]?.stringValue == HarnProtocolConstants.toolPermissionActivitySchema,
              let data = try? JSONEncoder().encode(ACPValue.object(checkpoint))
        else { return nil }
        return try? decodeToolPermissionActivity(from: data)
    }

    /// The completion gate's decision, when this checkpoint carries its receipt.
    public var completionReceipt: HarnCompletionReceiptVerdict? {
        checkpoint.flatMap { HarnCompletionReceiptVerdict(checkpoint: $0) }
    }

    public var traceCallId: String {
        let sid = sessionId.isEmpty ? "unknown" : sessionId
        return "agent-loop:\(sid):\(iteration ?? -1)"
    }

    /// This event as a review-window transition, or `nil` when it is not one.
    public var reviewActivity: HarnReviewActivity? {
        switch payload {
        case .reservedTerminalVerify(let record):
            // The whole verifier lifecycle rides one kind, discriminated by `phase`.
            let mapped: HarnReviewPhase
            switch record["phase"]?.stringValue {
            case "verify_started": mapped = .started
            case "verify_passed": mapped = .passed
            case "verify_failed": mapped = .failed
            case "grant": mapped = .retrying
            // A phase this client predates is not guessed into one.
            default: return nil
            }
            return HarnReviewActivity(
                stage: .verifier,
                phase: mapped,
                detail: record["terminal_status"]?.stringValue
            )
        // The judge's opening half carries no verdict yet.
        case .judgeStarted:
            return HarnReviewActivity(stage: .judge, phase: .started, detail: nil)
        case .judgeDecision(let body):
            // A deterministic completion check costs the user no wall clock;
            // this surface explains waiting, so it stays in diagnostics.
            guard body.source != "deterministic" else { return nil }
            // `continue` vetoed the finish and sent the agent back for another
            // turn, which must not read as a plain pass.
            return HarnReviewActivity(
                stage: .judge,
                phase: body.verdict == "continue" ? .retrying : .passed,
                detail: body.nextStep ?? body.reason
            )
        default:
            return nil
        }
    }

    public var displayTitle: String {
        switch kind {
        case .agentLoopStallWarning: return "Agent loop stalled"
        case .anchorChanged: return "Workspace changed"
        case .boundaryFailure: return "Agent boundary failure"
        case .budgetCircuitBreaker: return "Agent budget circuit breaker"
        case .budgetExhausted: return "Agent budget exhausted"
        case .cacheHit, .semanticCacheHit: return "Cache hit"
        case .cacheMiss, .semanticCacheMiss: return "Cache miss"
        case .capabilityGap: return "Model capability gap"
        case .codeLibrarianQueryNlFallback: return "Code search fallback"
        case .compositionStart: return "Composition started"
        case .compositionChildCall: return "Composition child call"
        case .compositionChildResult: return "Composition child result"
        case .compositionFinish: return "Composition completed"
        case .compositionError: return "Composition failed"
        case .controlOutcome: return "Control outcome"
        case .daemonWatchdogTripped: return "Agent watchdog tripped"
        // One product phrase: the wire `feedbackKind` stays on the event, and
        // the user's own steering arrives through this kind too.
        case .feedbackInjected: return "Mid-task guidance"
        case .finalWrapup: return "Final wrap-up"
        case .hostAttachment: return "Host attachment"
        case .hostToolResult: return "Host tool result"
        case .iterationStart:
            return iteration.map { "Agent iteration \($0 + 1) started" } ?? "Agent iteration started"
        case .iterationEnd:
            return iteration.map { "Agent iteration \($0 + 1) ended" } ?? "Agent iteration ended"
        case .judgeDecision: return "Judge decision"
        case .judgeStarted: return "Judge started"
        case .llmCallLog: return "Model call"
        case .llmFallbackAttempt: return "Model fallback"
        case .llmRoutingDecision: return "Model routing decision"
        case .llmShadowDiff: return "Model shadow comparison"
        case .loopCheckpoint: return "Loop checkpoint"
        case .loopControlDecision: return "Loop control decision"
        case .loopStuck:
            if action == "escalate" || action == "escalated" { return "Stuck repair escalated" }
            if action == "handoff" || terminal { return "Stuck repair handoff" }
            return "Agent loop appears stuck"
        case .mcpAuthRequired: return "MCP authorization required"
        case .mcpCatalogChanged: return "MCP catalog changed"
        case .mcpNotification: return "MCP notification"
        case .missingToolCallVerdict: return "Missing tool call check"
        case .modelJob: return "Model job"
        case .orchestrationDecision: return "Orchestration decision"
        case .packThinkingStripped: return "Hidden reasoning removed"
        case .progressReported: return "Progress reported"
        case .providerUsage: return "Provider usage"
        case .purposeLabel: return "Purpose heading"
        case .repairOutputContractApplied: return "Repair output contract applied"
        case .requireSuccessfulToolsViolation: return "Required tool failed"
        case .reservedTerminalVerify: return "Reserved terminal verify"
        case .selfConsistencyTie: return "Self-consistency tie"
        case .sessionClosed: return "Session closed"
        case .sessionHealth: return "Session health"
        case .subagentJoin: return "Delegated worker joined"
        case .subagentStop: return "Delegated worker stopped"
        case .toolBatchDisposition: return "Tool batch decision"
        case .toolCallAudit:
            guard let audit = toolCallAudit else { return "Tool audit" }
            let name = audit.toolName.isEmpty ? "tool" : audit.toolName
            return audit.summary.trimmedNonEmpty.map { "\(name): \($0)" } ?? name
        case .toolFormatOverride: return "Tool format override"
        case .turnPhaseChanged: return "Turn phase changed"
        case .typedCheckpoint: return "Checkpoint"
        // Kinds Harn is removing, which must not be named here so this compiles
        // with or without them. The repin that removes the last one drops this.
        default: return "Agent event"
        }
    }

    /// The warning line for a kind that interrupts the user, else `nil`.
    public var bannerMessage: String? {
        switch kind {
        case .boundaryFailure, .feedbackInjected, .budgetCircuitBreaker, .budgetExhausted,
             .loopStuck, .daemonWatchdogTripped:
            return [displayTitle, message].compactMap(\.trimmedNonEmpty).joined(separator: ": ")
        default:
            return nil
        }
    }

    public var compositionRunEntry: CompositionRunEntry? {
        switch payload {
        case .compositionStart(let body): return Self.compositionRun(body, status: .running)
        case .compositionFinish(let body): return Self.compositionRun(body, status: .completed)
        case .compositionError(let body): return Self.compositionRun(body, status: .failed)
        case .compositionChildCall(let body):
            guard !body.runId.isEmpty else { return nil }
            let child = CompositionChildOperationEntry(
                runID: body.runId,
                toolCallID: body.toolCallId,
                toolName: body.toolName,
                operationIndex: body.operationIndex,
                annotationKind: body.annotations.objectValue?["kind"]?.stringValue
                    .flatMap(ACPToolKind.init(rawValue:)),
                requestedSideEffectLevel: body.requestedSideEffectLevel,
                policyContext: body.policyContext,
                rawInput: body.rawInput
            )
            return CompositionRunEntry(runID: body.runId, children: [child])
        case .compositionChildResult(let body):
            guard !body.runId.isEmpty else { return nil }
            let child = CompositionChildOperationEntry(
                runID: body.runId,
                toolCallID: body.toolCallId,
                toolName: body.toolName,
                operationIndex: body.operationIndex,
                status: body.status,
                rawOutput: body.rawOutput,
                error: body.error,
                errorCategory: body.errorCategory ?? "",
                executor: Self.executor(body.executor),
                durationMs: body.durationMs.map { UInt64(max(0, $0)) },
                executionDurationMs: body.executionDurationMs.map { UInt64(max(0, $0)) }
            )
            return CompositionRunEntry(runID: body.runId, children: [child])
        default:
            return nil
        }
    }

    public var traceMetadata: [String: Any] {
        var out: [String: Any] = [
            "agent_event_kind": kind.rawValue,
            "session_id": sessionId
        ]
        if let iteration { out["iteration"] = iteration }
        if let feedbackKind { out["feedback_kind"] = feedbackKind }
        if let stopReason { out["stop_reason"] = stopReason }
        if let action { out["action"] = action }
        if terminal { out["terminal"] = terminal }
        if let message { out["message"] = message }
        if let audit = toolCallAudit {
            out["tool_call_id"] = audit.toolCallId
            out["tool_name"] = audit.toolName
            if let summary = audit.summary { out["audit_summary"] = summary }
            if let kindLabel = audit.kind { out["audit_kind"] = kindLabel }
            if let consent = audit.consentDecision { out["audit_consent"] = consent }
            if !audit.layers.isEmpty { out["audit_layers"] = audit.layers }
        }
        if let info = iterationEndInfo {
            if let rule = info.inferenceBoundaryRule { out["inference_boundary_rule"] = rule }
            if let skipReason = info.skipReason { out["skip_reason"] = skipReason }
            if let status = info.providerStatus { out["provider_status"] = status }
            if let skipped = info.dispatchSkipped { out["dispatch_skipped"] = skipped }
            if let error = info.providerErrorMessage { out["error"] = error }
            if let category = info.providerErrorCategory { out["error_category"] = category }
            if let reason = info.providerErrorReason { out["error_reason"] = reason }
            if let provider = info.providerErrorProvider { out["error_provider"] = provider }
            if let tokens = info.inputTokens, tokens > 0 { out["input_tokens"] = tokens }
            if let tokens = info.outputTokens, tokens > 0 { out["output_tokens"] = tokens }
            if let responseMs = info.responseMs { out["response_ms"] = responseMs }
        }
        return out
    }
}

/// The three composition run envelopes share one wire shape.
private protocol HarnCompositionRunBody {
    var runId: String { get }
    var language: String { get }
    var snippetHash: String { get }
    var bindingManifestHash: String { get }
    var requestedSideEffectCeiling: String { get }
    var stdout: String? { get }
    var stderr: String? { get }
    var artifacts: [HarnACPValue] { get }
    var result: HarnACPValue { get }
    var failureCategory: String? { get }
    var error: String? { get }
    var durationMs: Int? { get }
    var metadata: HarnACPValue { get }
}

extension HarnAgentEventCompositionStart: HarnCompositionRunBody {}
extension HarnAgentEventCompositionFinish: HarnCompositionRunBody {}
extension HarnAgentEventCompositionError: HarnCompositionRunBody {}

private extension HarnAgentEventParams {
    static func compositionRun(_ body: some HarnCompositionRunBody, status: CompositionRunStatus) -> CompositionRunEntry? {
        guard !body.runId.isEmpty else { return nil }
        return CompositionRunEntry(
            runID: body.runId,
            language: body.language,
            snippetHash: body.snippetHash,
            bindingManifestHash: body.bindingManifestHash,
            requestedSideEffectCeiling: body.requestedSideEffectCeiling,
            status: status,
            stdout: body.stdout,
            stderr: body.stderr,
            artifacts: body.artifacts,
            result: body.result,
            failureCategory: body.failureCategory ?? "",
            error: body.error,
            durationMs: body.durationMs.map { UInt64(max(0, $0)) },
            metadata: body.metadata
        )
    }

    static func executor(_ value: ACPValue) -> ACPToolExecutor? {
        switch value {
        case .string(let raw):
            return executorKind(raw)
        case .object(let obj):
            guard let kind = obj["kind"]?.stringValue else { return nil }
            if kind == "mcp_server", let serverName = obj["serverName"]?.stringValue {
                return .mcpServer(name: serverName)
            }
            return executorKind(kind)
        default:
            return nil
        }
    }

    static func executorKind(_ raw: String) -> ACPToolExecutor {
        switch raw {
        case "harn_builtin": return .harnBuiltin
        case "host_bridge": return .hostBridge
        case "provider_native": return .providerNative
        default: return .unknown(raw)
        }
    }
}

/// `std/llm/tool_middleware` audit metadata. `summary` is the canonical
/// user-facing one-liner: the model's required reason or a rendered fallback.
extension HarnAgentEventToolCallAudit {
    public var summary: String? { audit.objectValue?["summary"]?.stringValue }
    public var kind: String? { audit.objectValue?["kind"]?.stringValue }
    public var consentDecision: String? {
        audit.objectValue?["consent"]?.objectValue?["decision"]?.stringValue
    }
    public var layers: [String] {
        (audit.objectValue?["layers"]?.arrayValue ?? []).compactMap { $0.objectValue?["name"]?.stringValue }
    }
}

extension HarnAgentEventMcpAuthRequired {
    public var serverNameForDisplay: String { displayServerName(server) }
}
