//
//  HarnVMBridge+ToolControl.swift
//  BurinCore
//

import Foundation

public enum ToolCallCancellationResult: Sendable, Equatable {
    case cancelled
    case alreadyCancelled
    case notFound
    case unavailable
    case unknown(String)

    public var displayLabel: String {
        switch self {
        case .cancelled: return "cancelled"
        case .alreadyCancelled: return "already cancelled"
        case .notFound: return "not found"
        case .unavailable: return "unavailable"
        case .unknown(let status): return status
        }
    }

    static func fromWireStatus(_ status: String) -> Self {
        switch status {
        case "cancelled": return .cancelled
        case "already_cancelled": return .alreadyCancelled
        case "not_found": return .notFound
        default: return .unknown(status)
        }
    }
}

extension HarnVMBridge {
    @discardableResult
    public func cancelToolCallResult(
        toolCallId: String,
        handleID: String? = nil,
        reason: String = "User cancelled from Burin"
    ) async throws -> ToolCallCancellationResult {
        let trimmedToolCallId = toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, let sessionId, !trimmedToolCallId.isEmpty else {
            return .unavailable
        }
        var params: [String: ACPValue] = [
                "sessionId": .string(sessionId),
                "toolCallId": .string(trimmedToolCallId),
                "reason": .string(reason)
        ]
        if let handleID {
            let trimmed = handleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .unavailable }
            params["handleId"] = .string(trimmed)
        }
        let response = try await sendRequest(
            method: ACPAgentMethod.sessionCancelToolCall.rawValue,
            params: .object(params)
        )
        guard case .object(let fields) = response,
              case .string(let status)? = fields["status"] else {
            return .unknown("missing_status")
        }
        return ToolCallCancellationResult.fromWireStatus(status)
    }
}
