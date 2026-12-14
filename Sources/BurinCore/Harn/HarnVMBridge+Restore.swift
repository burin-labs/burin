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

public struct HarnSessionTruncateSummary: Sendable, Equatable {
    public let keptMessageCount: Int
    public let removedMessageCount: Int
    public let newTipTurnId: String?

    public init(
        keptMessageCount: Int,
        removedMessageCount: Int,
        newTipTurnId: String?
    ) {
        self.keptMessageCount = keptMessageCount
        self.removedMessageCount = removedMessageCount
        self.newTipTurnId = newTipTurnId
    }
}

public struct HarnRestoreSummary: Sendable, Equatable {
    public let mode: RestoreMode
    public let files: HarnToolCallRestoreSummary?
    public let transcript: HarnSessionTruncateSummary?

    public init(
        mode: RestoreMode,
        files: HarnToolCallRestoreSummary?,
        transcript: HarnSessionTruncateSummary?
    ) {
        self.mode = mode
        self.files = files
        self.transcript = transcript
    }
}

extension HarnVMBridge {
    public func restoreToolCall(
        toolCallId: String,
        mode: RestoreMode,
        paths: [String] = [],
        keepFirstMessageCount: Int? = nil
    ) async throws -> HarnRestoreSummary? {
        let trimmedToolCallId = toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRunning, let sessionId, !trimmedToolCallId.isEmpty else {
            return nil
        }
        let keepFirst: Int?
        if mode.truncatesConversation {
            guard let keepFirstMessageCount else {
                return nil
            }
            keepFirst = keepFirstMessageCount
        } else {
            keepFirst = nil
        }

        var files: HarnToolCallRestoreSummary?
        if mode.restoresFiles {
            let response = try await sendRequest(
                method: HarnCheckpointContract.restoreToolCallMethod,
                params: HarnCheckpointContract.restoreToolCallParams(
                    sessionId: sessionId,
                    toolCallId: trimmedToolCallId,
                    paths: paths
                )
            )
            files = try HarnCheckpointContract.restoreToolCallSummary(from: response)
        }

        var transcript: HarnSessionTruncateSummary?
        if let keepFirst {
            let response = try await sendRequest(
                method: ACPAgentMethod.sessionTruncate.rawValue,
                params: .object([
                    "sessionId": .string(sessionId),
                    "keepFirst": .int(keepFirst),
                    "reason": .string("restore_tool_call")
                ])
            )
            transcript = Self.sessionTruncateSummary(from: response)
        }

        return HarnRestoreSummary(mode: mode, files: files, transcript: transcript)
    }

    private static func sessionTruncateSummary(from value: ACPValue) -> HarnSessionTruncateSummary {
        let fields = value.objectValue ?? [:]
        return HarnSessionTruncateSummary(
            keptMessageCount: fields["keptTurnCount"]?.intValue ?? 0,
            removedMessageCount: fields["removedTurnCount"]?.intValue ?? 0,
            newTipTurnId: fields["newTipTurnId"]?.stringValue
        )
    }

}
