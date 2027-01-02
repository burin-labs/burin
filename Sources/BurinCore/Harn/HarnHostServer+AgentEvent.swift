//
//  HarnHostServer+AgentEvent.swift
//  BurinCore
//
//  Routes Harn's `_harn/agentEvent` ACP extension into shared trace and
//  transcript surfaces.
//

import Foundation

private let contextSnapshotLogger = BurinLogger(
    subsystem: "com.burin.code",
    category: "ContextSnapshot"
)

private let activityHistoryLogger = BurinLogger(
    subsystem: "com.burin.code",
    category: "ActivityHistory"
)

extension HarnHostServer {
    func handleAgentEvent(params: ACPValue?) {
        guard let event = HarnAgentEventParams(params) else { return }
        switch event.kind {
        case .anchorChanged:
            if let change = HarnWorkspaceAnchorChange(event) {
                rebindProjectScopedRegistrations(projectRoot: change.current.primary)
                onWorkspaceAnchorChanged?(change)
            }
        case .iterationStart, .iterationEnd:
            recordIterationTrace(event)
        case .compositionStart,
             .compositionChildCall,
             .compositionChildResult,
             .compositionFinish,
             .compositionError:
            applyCompositionEvent(event)
        case .toolCallAudit:
            applyToolCallAudit(event)
        case .boundaryFailure, .feedbackInjected, .budgetCircuitBreaker, .budgetExhausted,
             .loopStuck, .daemonWatchdogTripped:
            if case .budgetExhausted(let stop) = event.payload { recordBudgetStop(stop) }
            surfaceAgentEventBanner(event)
        case .judgeDecision, .judgeStarted, .reservedTerminalVerify:
            applyReviewActivity(event)
        case .progressReported:
            applyProgressReported(event)
        case .turnPhaseChanged:
            if case .turnPhaseChanged(let turn) = event.payload {
                showTurnPhase(turn)
            }
        // Diagnostics and presentation metadata: a purpose heading only groups
        // tool calls and health is observational.
        case .codeLibrarianQueryNlFallback, .agentLoopStallWarning,
             .cacheHit, .cacheMiss, .semanticCacheHit, .semanticCacheMiss, .capabilityGap,
             .llmCallLog, .llmFallbackAttempt, .llmRoutingDecision, .llmShadowDiff, .providerUsage,
             .loopCheckpoint, .missingToolCallVerdict, .finalWrapup, .orchestrationDecision,
             .packThinkingStripped, .requireSuccessfulToolsViolation, .selfConsistencyTie, .modelJob,
             .subagentJoin, .subagentStop, .toolBatchDisposition,
             .loopControlDecision, .controlOutcome, .hostAttachment,
             .hostToolResult, .purposeLabel,
             .repairOutputContractApplied, .sessionClosed, .sessionHealth,
             .toolFormatOverride, .mcpNotification:
            break
        case .typedCheckpoint:
            handleTypedCheckpoint(event)
            applyReviewActivity(event)
        case .mcpCatalogChanged:
            applyMCPCatalogChange(event)
        case .mcpAuthRequired:
            handleMCPAuthRequired(event)
        // Kinds Harn is removing, which must not be named here so this compiles
        // with or without them. The repin that removes the last one drops this.
        default:
            break
        }
    }

    /// The status line may show a check in progress without revealing its draft.
    private func showTurnPhase(_ turn: HarnAgentEventTurnPhaseChanged) {
        let description: String
        switch turn.phase {
        case "generating": description = Self.turnRunningDescription
        case "verifying": description = "Checking the answer..."
        case "idle": description = "Waiting for a message"
        default: return
        }
        pipelineBridge.pipelineDidProgress(description: description, current: nil, total: nil)
    }

    /// Projects an agent iteration's start or end onto the pipeline trace as
    /// one `agent_iteration` LLM call.
    private func recordIterationTrace(_ event: HarnAgentEventParams) {
        if event.kind == .iterationStart {
            pipelineBridge.recordCallStart(
                callId: event.traceCallId,
                callType: "llm",
                name: "agent_iteration",
                script: nil,
                metadata: event.traceMetadata
            )
        } else {
            pipelineBridge.recordCallEnd(
                callId: event.traceCallId,
                callType: "llm",
                name: "agent_iteration",
                script: nil,
                durationMs: event.traceDurationMs,
                status: event.traceCallStatus,
                metadata: event.traceMetadata
            )
        }
    }

    private func applyMCPCatalogChange(_ event: HarnAgentEventParams) {
        if case .mcpCatalogChanged(let change) = event.payload {
            handleMCPCatalogChanged(change)
        }
    }

    private func applyProgressReported(_ event: HarnAgentEventParams) {
        guard case .progressReported(let progress) = event.payload,
              progress.entries.arrayValue?.isEmpty != false,
              let message = progress.message else { return }
        handleProgress(message: message, phase: "narration")
    }

    private func handleTypedCheckpoint(_ event: HarnAgentEventParams) {
        if event.guidanceResolution != nil {
            _ = delegate.agentDidReceiveHarnAgentEvent(event)
        }
        if let activity = event.permissionActivity {
            do {
                _ = try ExternalActionLedger.shared.recordPermission(activity)
            } catch {
                activityHistoryLogger.error("Failed to persist a permission decision")
                surfaceActivityPersistenceFailure()
            }
        }
        if let states = event.skillStates {
            delegate.agentSkillStatesUpdated(states)
        }
        if let changeset = event.reviewChangeset {
            delegate.agentReviewChangesetUpdated(changeset)
        }
        if let receipt = event.completionReceipt {
            recordCompletionReceipt(receipt)
        }
        if let snapshot = event.contextSnapshot {
            do {
                try HarnContextSnapshotStore().write(snapshot, workspaceRoot: environment.projectRoot)
            } catch {
                contextSnapshotLogger.warning(
                    "Failed to persist Harn context snapshot: \(error.localizedDescription)"
                )
            }
        }
    }

    private func surfaceActivityPersistenceFailure() {
        let message = "Burin could not save a permission decision to Activity. Stop consequential work and review local storage."
        pipelineBridge.mutateWarningFromHost(message, source: .host)
        delegate.agentDidReceiveWarning(message)
        recordTranscriptEntry(role: "system", content: message)
    }

    /// A connected MCP server announced its advertised tools/resources/prompts
    /// changed. Hand the cue to the host (which re-fetches the catalog so the
    /// new tools become usable this session without a restart) and record a
    /// concise system entry so the change is visible in the transcript. The
    /// underlying `mcp_notification` relay still runs on the Harn side, so the
    /// agent loop sees the raw message too.
    private func handleMCPCatalogChanged(_ change: HarnAgentEventMcpCatalogChanged) {
        let server = change.server.trimmedNonEmpty
        let reason = change.reason.trimmedNonEmpty ?? "list_changed"
        onMCPCatalogChanged?(server, reason)
        let message = server.map { "MCP catalog changed for \($0) (\(reason))." }
            ?? "MCP catalog changed (\(reason))."
        recordTranscriptEntry(role: "system", content: message)
    }

    private func handleMCPAuthRequired(_ event: HarnAgentEventParams) {
        guard let auth = event.mcpAuthRequired else { return }
        guard !auth.resource.isEmpty else {
            surfaceMCPAuthorizationMessage("MCP authorization required for \(auth.serverNameForDisplay).")
            return
        }
        Task { [weak self] in
            await self?.startMCPAuthorization(auth)
        }
    }

    private func startMCPAuthorization(_ auth: HarnAgentEventMcpAuthRequired) async {
        guard let vmBridge else {
            surfaceMCPAuthorizationMessage(
                "MCP authorization required for \(auth.serverNameForDisplay), but the Harn session is no longer active."
            )
            return
        }
        let scope = auth.scope.trimmedNonEmpty
        do {
            var params: [String: ACPValue] = ["url": .string(auth.resource)]
            if let scope {
                params["scope"] = .string(scope)
            }
            let redirectURI = delegate.agentMCPAuthorizationRedirectURI()?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let redirectURI, !redirectURI.isEmpty {
                params["redirectUri"] = .string(redirectURI)
            }
            let response = try await vmBridge.sendRequest(method: "mcp/authorize", params: .object(params))
            guard let object = response.objectValue,
                  let authorizeURL = object["authorizeUrl"]?.stringValue,
                  let state = object["state"]?.stringValue,
                  !authorizeURL.isEmpty,
                  !state.isEmpty else {
                throw HarnVMError.rpcError(
                    code: -32603,
                    message: "mcp/authorize response did not include authorizeUrl and state",
                    data: nil
                )
            }
            await registerMCPCallback(auth: auth, state: state)
            let authorization = HarnMCPAuthorizationLink(
                server: auth.server,
                resource: object["resource"]?.stringValue ?? auth.resource,
                scope: scope,
                authorizeURL: authorizeURL,
                state: state
            )
            delegate.agentDidReceiveMCPAuthorizationLink(authorization)
            recordTranscriptEntry(role: "system", content: "MCP authorization required for \(auth.serverNameForDisplay).")
        } catch {
            surfaceMCPAuthorizationMessage(
                "MCP authorization failed for \(auth.serverNameForDisplay): \(error.localizedDescription)"
            )
        }
    }

    private func registerMCPCallback(auth: HarnAgentEventMcpAuthRequired, state: String) async {
        await HarnMCPOAuthCallbackRegistry.shared.register(state: state) { [weak self] redirectURL in
            guard let self, let vmBridge = self.vmBridge else {
                throw HarnVMError.cancelled
            }
            do {
                let response = try await vmBridge.sendRequest(
                    method: "mcp/oauth_callback",
                    params: .object(["redirectUrl": .string(redirectURL)])
                )
                guard let object = response.objectValue,
                      object["ok"]?.boolValue == true else {
                    throw HarnVMError.rpcError(
                        code: -32603,
                        message: "mcp/oauth_callback response did not confirm completion",
                        data: nil
                    )
                }
                let completion = HarnMCPOAuthCallbackCompletion(
                    state: state,
                    server: auth.server,
                    resource: object["resource"]?.stringValue ?? auth.resource,
                    expiresAt: object["expiresAt"]?.mcpUnixDateValue
                )
                self.delegate.agentDidCompleteMCPAuthorization(completion)
                self.recordTranscriptEntry(
                    role: "system",
                    content: "MCP authorization completed for \(auth.serverNameForDisplay)."
                )
                return completion
            } catch {
                self.surfaceMCPAuthorizationMessage(
                    "MCP authorization failed for \(auth.serverNameForDisplay): \(error.localizedDescription)"
                )
                throw error
            }
        }
    }

    private func surfaceMCPAuthorizationMessage(_ message: String) {
        pipelineBridge.mutateWarningFromHost(message, source: .host)
        delegate.agentDidReceiveWarning(message)
        recordTranscriptEntry(role: "system", content: message)
    }

    private func surfaceAgentEventBanner(_ event: HarnAgentEventParams) {
        guard let banner = event.bannerMessage, !banner.isEmpty else { return }
        pipelineBridge.mutateWarningFromHost(banner, source: .host)
        if !delegate.agentDidReceiveHarnAgentEvent(event) {
            delegate.agentDidReceiveWarning(banner)
        }
        recordTranscriptEntry(role: "system", content: banner)
    }

    /// Fan a `tool_call_audit` event to the host delegate, then onto the
    /// matching transcript row when a store is attached.
    ///
    /// The delegate delivery is not gated on a banner or a store: audit
    /// events have no banner (they ride the tool-call row), and a host
    /// that never attached a store still has to see that a tool ran
    /// (bc#6678). Renderers keep reading the store when they have one.
    private func applyToolCallAudit(_ event: HarnAgentEventParams) {
        _ = delegate.agentDidReceiveHarnAgentEvent(event)
        guard let audit = event.toolCallAudit, !audit.toolCallId.isEmpty else { return }
        guard let store = transcriptStore else { return }
        let patch = ToolCallPatch(
            audit: ToolCallAudit(
                summary: audit.summary,
                kind: audit.kind,
                consentDecision: audit.consentDecision,
                layers: audit.layers
            )
        )
        store.apply(.updateToolCall(toolCallId: audit.toolCallId, patch: patch))
    }

    /// Drive the agent phase from Harn's verifier/judge window (bc#6934), and
    /// leave the outcome in the transcript.
    ///
    /// Plain product vocabulary: the user is told the tests are running or the
    /// work is being checked, never `reserved_terminal_verify`. The raw kinds
    /// stay in the event stream for diagnostics.
    private func applyReviewActivity(_ event: HarnAgentEventParams) {
        guard let review = event.reviewActivity else { return }
        switch review.phase {
        case .started:
            let detail: String
            switch review.stage {
            case .verifier: detail = "Running your tests"
            case .judge: detail = "Checking the work"
            }
            pipelineBridge.reviewDidChange(started: true, detail: detail)
        case .passed, .failed, .retrying, .notRun:
            pipelineBridge.reviewDidChange(started: false, detail: "")
            let summary = reviewSummary(review)
            recordTranscriptEntry(role: "system", content: summary)
        }
    }

    private func reviewSummary(_ review: HarnReviewActivity) -> String {
        var summary: String
        switch (review.stage, review.phase) {
        case (.verifier, .passed): summary = "Checks passed."
        case (.verifier, .failed): summary = "Checks did not pass."
        case (.verifier, .retrying):
            summary = "Checks did not pass — the agent gets another turn to fix it."
        case (.judge, .passed): summary = "Reviewed the work: finished."
        case (.judge, .failed): summary = "Reviewed the work: not finished."
        case (.judge, .retrying):
            summary = "Reviewed the work: not finished yet — the agent is continuing."
        case (_, .notRun): summary = "The review did not run."
        // `started` labels the running phase and never reaches this summary.
        case (_, .started): summary = "Reviewing the work."
        }
        if let detail = review.detail, !detail.isEmpty {
            summary += " \(detail)"
        }
        return summary
    }

    private func applyCompositionEvent(_ event: HarnAgentEventParams) {
        guard let entry = event.compositionRunEntry else { return }
        transcriptStore?.apply(.upsertCompositionRun(entry))
        if entry.status.isTerminal {
            let status = entry.status == .failed ? "failed" : "completed"
            let label = entry.language.isEmpty ? "composition" : "\(entry.language) composition"
            recordTranscriptEntry(role: "composition", content: "\(label) (\(status))")
        }
    }
}

private extension ACPValue {
    var mcpUnixDateValue: Date? {
        guard let seconds = intValue else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
