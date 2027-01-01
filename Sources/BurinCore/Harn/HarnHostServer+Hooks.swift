//
//  HarnHostServer+Hooks.swift
//  BurinCore
//
//  Shared lifecycle-hook helpers for host-side tool dispatch and Harn runtime callbacks.
//

import Foundation

extension HarnHostServer {
    func executeLifecycleHook(
        event: HookEvent,
        toolName: String? = nil,
        toolInput: [String: Any]? = nil,
        toolResponse: [String: Any]? = nil,
        extraPayload: [String: Any] = [:],
        candidatePaths: [String] = [],
        restrictions: HookCommandRestrictions? = nil
    ) async -> HookExecutionResponse {
        let mergedRestrictions = mergedHookRestrictions(
            toolName: toolName,
            explicit: restrictions
        )

        var payload: [String: Any] = [
            "session_id": hookSessionID,
            "transcript_path": hookTranscriptPath,
            "cwd": environment.projectRoot,
            "permission_mode": environment.agentMode.rawValue.lowercased(),
            "hook_event_name": event.rawValue
        ]
        if let toolName, !toolName.isEmpty {
            payload["tool_name"] = toolName
        }
        if let toolInput {
            payload["tool_input"] = toolInput
        }
        if let toolResponse {
            payload["tool_response"] = toolResponse
        }
        for (key, value) in extraPayload {
            payload[key] = value
        }

        var request = HookExecutionRequest(
            event: event,
            toolName: toolName,
            candidatePaths: candidatePaths.isEmpty ? extractHookCandidatePaths(from: payload) : candidatePaths,
            payload: payload,
            restrictions: mergedRestrictions
        )
        request.isWanted = HostRequest.isWanted
        let response = await environment.executeHook(request)
        accumulateHookTelemetry(event: event, telemetry: response.telemetry)
        return response
    }

    func handleRuntimeExecuteHook(params: ACPValue) async -> ACPValue {
        guard let eventName = params.objectValue?["event"]?.stringValue,
              let event = HookEvent(rawValue: eventName) else {
            return .object([
                "blocked": .bool(false),
                "message": .string("missing or invalid hook event"),
                "warnings": .array([.string("missing or invalid hook event")])
            ])
        }

        let toolName = params.objectValue?["tool_name"]?.stringValue
        let toolInput = acpObjectToDict(params.objectValue?["tool_input"]?.objectValue)
        let toolResponse = acpObjectToDict(params.objectValue?["tool_response"]?.objectValue)
        let extraPayload = acpObjectToDict(params.objectValue?["payload"]?.objectValue)
        let candidatePaths = (params.objectValue?["paths"]?.arrayValue ?? []).compactMap(\.stringValue)
        let restrictions = decodeHookRestrictions(params.objectValue?["restrictions"]?.objectValue)

        let response = await executeLifecycleHook(
            event: event,
            toolName: toolName,
            toolInput: toolInput.isEmpty ? nil : toolInput,
            toolResponse: toolResponse.isEmpty ? nil : toolResponse,
            extraPayload: extraPayload,
            candidatePaths: candidatePaths,
            restrictions: restrictions
        )

        return .object([
            "blocked": .bool(response.blockedMessage != nil),
            "message": .string(response.blockedMessage ?? ""),
            "reminders": .array(response.reminders.compactMap { ACPValue(jsonEncodable: $0) }),
            "warnings": .array(response.warnings.map { .string($0) }),
            "telemetry": .object([
                "matched_count": .int(response.telemetry.matchedCount),
                "fired_count": .int(response.telemetry.firedCount),
                "blocked_count": .int(response.telemetry.blockedCount)
            ])
        ])
    }

    func hookStatsACPValue() -> ACPValue {
        var perEvent: [String: ACPValue] = [:]
        var totalMatched = 0
        var totalFired = 0
        var totalBlocked = 0

        for (event, snapshot) in hookTelemetryByEvent {
            perEvent[event.rawValue] = .object([
                "matched_count": .int(snapshot.matchedCount),
                "fired_count": .int(snapshot.firedCount),
                "blocked_count": .int(snapshot.blockedCount)
            ])
            totalMatched += snapshot.matchedCount
            totalFired += snapshot.firedCount
            totalBlocked += snapshot.blockedCount
        }

        return .object([
            "matched_count": .int(totalMatched),
            "fired_count": .int(totalFired),
            "blocked_count": .int(totalBlocked),
            "per_event": .object(perEvent)
        ])
    }

    private func accumulateHookTelemetry(event: HookEvent, telemetry: HookTelemetrySnapshot) {
        foldHookTelemetry(event: event) { prior in
            HookTelemetrySnapshot(
                matchedCount: prior.matchedCount + telemetry.matchedCount,
                firedCount: prior.firedCount + telemetry.firedCount,
                blockedCount: prior.blockedCount + telemetry.blockedCount
            )
        }
    }

    private func mergedHookRestrictions(
        toolName: String?,
        explicit: HookCommandRestrictions?
    ) -> HookCommandRestrictions? {
        let explicitAllowedTools = explicit?.allowedTools ?? []
        let allowedTools = explicitAllowedTools.isEmpty
            ? (toolName.map { [$0] } ?? [])
            : explicitAllowedTools
        let runtimeWritePaths = runtimeToolGuard?.allowedWritePaths.sorted() ?? []
        let mergedWritePaths = !runtimeWritePaths.isEmpty
            ? runtimeWritePaths
            : (explicit?.allowedWritePaths ?? [])
        let sideEffectLevel = explicit?.sideEffectLevel ?? defaultHookSideEffectLevel(toolName: toolName)

        guard !allowedTools.isEmpty || !mergedWritePaths.isEmpty || sideEffectLevel != nil else {
            return nil
        }
        return HookCommandRestrictions(
            allowedTools: allowedTools,
            allowedWritePaths: mergedWritePaths,
            sideEffectLevel: sideEffectLevel
        )
    }

    private func defaultHookSideEffectLevel(toolName: String?) -> String? {
        guard let toolName,
              case .success(let facts) = ToolPolicy.facts(for: toolName) else { return nil }
        return facts.sideEffect.rawValue
    }

    private func extractHookCandidatePaths(from payload: [String: Any]) -> [String] {
        Array(Set(HookPayloadPaths.candidates(from: payload))).sorted()
    }

    private func decodeHookRestrictions(_ object: [String: ACPValue]?) -> HookCommandRestrictions? {
        guard let object else { return nil }
        let allowedTools = (object["allowed_tools"]?.arrayValue ?? []).compactMap(\.stringValue)
        let allowedWritePaths = (object["allowed_write_paths"]?.arrayValue ?? []).compactMap(\.stringValue)
        let sideEffectLevel = object["side_effect_level"]?.stringValue
        return HookCommandRestrictions(
            allowedTools: allowedTools,
            allowedWritePaths: allowedWritePaths,
            sideEffectLevel: sideEffectLevel
        )
    }
}
