import Foundation

extension HarnVMBridge {
    func isCurrentTurn(_ turnID: UUID?) -> Bool {
        if keepsRuntimeAlive, turnID == nil { return false }
        return turnAdmission.accepts(turnID)
    }

    /// Lets what the request does ask, right before it, whether the reply still runs.
    func carryOut(
        _ request: ACPRequest, turnID: UUID?, handler: (ACPRequest) async throws -> ACPValue
    ) async throws -> ACPValue {
        let admission = turnAdmission
        let isWanted: @Sendable () -> Bool = { admission.isWanted(turnID) }
        return try await HostRequest.$isWanted.withValue(isWanted) { try await handler(request) }
    }

    private func matchesSession(_ incoming: String?) -> Bool {
        guard let incoming, !incoming.isEmpty, let sessionId, !sessionId.isEmpty else { return false }
        return incoming == sessionId
    }

    private func matchesPrompt(_ params: ACPValue?) -> Bool {
        guard let expected = activePromptMessageId, !expected.isEmpty,
              let value = params?.objectValue?["promptCorrelation"],
              let data = try? JSONEncoder().encode(value),
              let correlation = try? JSONDecoder().decode(HarnACPPromptCorrelation.self, from: data)
        else { return false }
        return correlation.messageId == expected
    }

    private func isSessionGlobalUpdate(_ method: String, _ params: ACPValue?) -> Bool {
        guard method == ACPAgentNotification.sessionUpdate.rawValue,
              params?.objectValue?["promptCorrelation"] == nil,
              let kind = params?.objectValue?["update"]?.objectValue?["sessionUpdate"]?.stringValue,
              let update = HarnACPSessionUpdate(rawValue: kind) else { return false }
        switch update {
        case .availableCommandsUpdate, .currentModeUpdate, .configOptionUpdate, .sessionInfoUpdate, .liveSessionClient:
            return true
        default:
            return false
        }
    }

    func acceptsRequest(_ request: ACPRequest, turnID: UUID?) -> Bool {
        guard keepsRuntimeAlive else { return true }
        guard isCurrentTurn(turnID) else { return false }
        let incoming = request.params?.objectValue?["sessionId"]?.stringValue
        switch request.method {
        case "host/capabilities", "host/has":
            // Only initialize has unbound process declarations. A declaration
            // emitted by a prompt retains that prompt's session and identity.
            let fields = request.params?.objectValue
            if fields?["sessionId"] == nil, fields?["promptCorrelation"] == nil {
                return sessionId == nil
            }
            return matchesSession(incoming) && matchesPrompt(request.params)
        case HarnHostServer.gitHubLoginQuestionMethod:
            // Asked while the chat opens, so there is no session yet.
            return sessionId == nil
        default:
            // Harn binds its owning session at the shared HostBridge.call
            // boundary, including legacy builtin and skill delegates.
            return matchesSession(incoming) && matchesPrompt(request.params)
        }
    }

    func acceptsNotification(method: String, params: ACPValue?) -> Bool {
        // A single-use runtime also carries helper sessions. Once the host
        // knows its session, only that session can update the parent transcript.
        if !keepsRuntimeAlive && sessionId == nil { return true }
        // Process diagnostics have no session presentation or authority.
        if method == "log" || method == "progress" { return true }
        guard turnAdmission.currentID != nil else { return false }
        let incoming = params?.objectValue?["sessionId"]?.stringValue
        if method == HarnProtocolConstants.harnAgentEventMethod {
            return matchesSession(incoming) && matchesPrompt(params)
        }
        if ACPAgentNotification(rawValue: method) != nil {
            return matchesSession(incoming) && (isSessionGlobalUpdate(method, params) || matchesPrompt(params))
        }
        switch method {
        case "flow/slice_proposed", "flow/slice_updated", "flow/slice_withdrawn", "harn.hitl.requested":
            // Harn's shared host envelope owner stamps these existing
            // extensions too. Missing identity is never inherited from a turn.
            return matchesSession(incoming) && matchesPrompt(params)
        case HarnHostServer.gitHubLoginUsedMethod:
            // Sent by the program that holds the login, so it names no session.
            return true
        default:
            return false
        }
    }
}
