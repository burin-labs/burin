//
//  HarnVMBridge+Restore.swift
//  BurinCore
//
//  Typed wrappers for Harn restore ACP primitives.
//

import Foundation

public struct HarnRestoreSkippedPath: Sendable, Equatable {
    public let path: String
    public let reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

public struct HarnToolCallRestoreSummary: Sendable, Equatable {
    public let toolCallId: String
    public let restoredPaths: [String]
    public let skippedPathsWithReasons: [HarnRestoreSkippedPath]

    public init(
        toolCallId: String,
        restoredPaths: [String],
        skippedPathsWithReasons: [HarnRestoreSkippedPath]
    ) {
        self.toolCallId = toolCallId
        self.restoredPaths = restoredPaths
        self.skippedPathsWithReasons = skippedPathsWithReasons
    }
}

public enum HarnCheckpointContractError: Error, Sendable, Equatable {
    case malformedRestoreResult
}

/// Harn owns checkpoint identity and grouping. Hosts project this one request
/// shape and perform only their native review presentation and persistence.
public enum HarnCheckpointContract {
    public static let restoreToolCallMethod = "session/restore_tool_call"

    public static func restoreToolCallParams(
        sessionId: String,
        toolCallId: String,
        paths: [String]
    ) -> ACPValue {
        .object([
            "sessionId": .string(sessionId),
            "toolCallId": .string(toolCallId),
            "paths": .array(paths.map(ACPValue.string))
        ])
    }

    public static func restoreToolCallSummary(from value: ACPValue) throws -> HarnToolCallRestoreSummary {
        guard let fields = value.objectValue,
              let toolCallId = fields["toolCallId"]?.stringValue,
              !toolCallId.isEmpty,
              let restoredValues = fields["restoredPaths"]?.arrayValue,
              let skippedValues = fields["skippedPathsWithReasons"]?.arrayValue else {
            throw HarnCheckpointContractError.malformedRestoreResult
        }
        let restoredPaths = restoredValues.compactMap(\.stringValue)
        let skippedPathsWithReasons = skippedPaths(skippedValues)
        guard restoredPaths.count == restoredValues.count,
              skippedPathsWithReasons.count == skippedValues.count else {
            throw HarnCheckpointContractError.malformedRestoreResult
        }
        return HarnToolCallRestoreSummary(
            toolCallId: toolCallId,
            restoredPaths: restoredPaths,
            skippedPathsWithReasons: skippedPathsWithReasons
        )
    }

    private static func skippedPaths(_ values: [ACPValue]) -> [HarnRestoreSkippedPath] {
        values.compactMap { item in
            guard let fields = item.objectValue,
                  let path = fields["path"]?.stringValue,
                  let reason = fields["reason"]?.stringValue else {
                return nil
            }
            return HarnRestoreSkippedPath(
                path: path,
                reason: reason
            )
        }
    }
}

extension HarnVMBridge {
    /// Nil when Harn is no longer running; nothing was sent then.
    public func restoreToolCall(toolCallId: String) async throws -> HarnToolCallRestoreSummary? {
        guard isRunning, let sessionId else { return nil }
        let response = try await sendRequest(
            method: HarnCheckpointContract.restoreToolCallMethod,
            params: HarnCheckpointContract.restoreToolCallParams(sessionId: sessionId, toolCallId: toolCallId, paths: [])
        )
        return try HarnCheckpointContract.restoreToolCallSummary(from: response)
    }
}
