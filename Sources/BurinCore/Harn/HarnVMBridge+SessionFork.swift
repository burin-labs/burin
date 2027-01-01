import Foundation
import CollaborationEngine

/// A mutually exclusive history choice for an ACP turn. Resume loads the
/// selected durable branch and never creates an empty replacement on refusal.
public enum HarnSessionStart: Sendable, Equatable {
    case new
    case resume(String)
    case fork(HarnSessionForkRequest)

    var traceLabel: String {
        switch self {
        case .new: "new"
        case .resume: "resume"
        case .fork: "fork"
        }
    }
}

public enum HarnSessionForkSelection: Sendable, Equatable {
    case beginning
    case tip
    case beforeSourceEvent(String)
    case afterSourceEvent(String)
}

public enum HarnSessionForkError: Error, LocalizedError {
    case unacknowledgedSelection

    public var errorDescription: String? {
        "This conversation entry has not been saved by the runtime. Reopen the saved conversation before branching from it."
    }
}

extension HarnVMBridge {
    func closeSessionForContinuation(_ sessionId: String) async throws -> HarnACPSessionContinuation? {
        let result = try await sendRequest(method: ACPAgentMethod.sessionClose.rawValue,
                                          params: .object(["sessionId": .string(sessionId)]), timeout: 5)
        return try? JSONDecoder().decode(HarnACPSessionContinuation.self, from: JSONEncoder().encode(result))
    }

    func resumeSession(_ sessionId: String, cwd: String, environmentPolicy: HarnSessionEnvironmentPolicy) async throws -> ACPValue {
        guard !sessionId.isEmpty else { throw HarnSessionForkError.unacknowledgedSelection }
        loadingParentSession.withLock { $0 = sessionId }
        defer { loadingParentSession.withLock { $0 = nil } }
        let loaded = try await loadSession(sessionId, cwd: cwd, environmentPolicy: environmentPolicy)
        // ACP session/load acknowledges the requested identity without
        // returning it in the standard response shape.
        var result: [String: ACPValue] = ["sessionId": .string(sessionId)]
        result[Self.workspaceCheckpointTrackingKey] = loaded.objectValue?[Self.workspaceCheckpointTrackingKey]
        return .object(result)
    }

    /// Every load in a trusted folder opts into workspace checkpoints. Each native turn runs in a
    /// new session, so Harn resumes the boundaries an earlier one recorded.
    private func loadSession(
        _ sessionId: String, cwd: String, environmentPolicy: HarnSessionEnvironmentPolicy
    ) async throws -> ACPValue {
        var params: [String: ACPValue] = [
            "sessionId": .string(sessionId),
            "cwd": .string(cwd),
            "environmentPolicy": environmentPolicy.acpValue,
            "workspaceCheckpoint": .bool(Self.mayTrackCheckpoints(in: cwd))
        ]
        if let receipt = serialQueue.sync(execute: {
            closedSessionContinuation.flatMap { $0.sessionId == sessionId ? $0.receipt : nil }
        }) {
            let continuation = try JSONDecoder().decode(ACPValue.self, from: JSONEncoder().encode(receipt))
            params.merge(continuation.objectValue ?? [:]) { _, new in new }
        }
        return try await sendRequest(method: ACPAgentMethod.sessionLoad.rawValue, params: .object(params))
    }

    static func forkBoundary(
        for request: HarnSessionForkRequest,
        history: HarnCanonicalHistoryBoundaries
    ) throws -> HarnCanonicalSessionBoundary {
        guard history.tip.sessionId == request.sourceSessionId else {
            throw HarnSessionForkError.unacknowledgedSelection
        }
        switch request.selection {
        case .beginning:
            return HarnCanonicalSessionBoundary(
                schema: history.tip.schema, sessionId: request.sourceSessionId,
                eventId: nil, recordHash: nil
            )
        case .tip:
            return history.tip
        case .beforeSourceEvent(let sourceEventId), .afterSourceEvent(let sourceEventId):
            let matches = history.positions.filter { $0.sourceEventId == sourceEventId }
            guard matches.count == 1 else { throw HarnSessionForkError.unacknowledgedSelection }
            if case .beforeSourceEvent = request.selection {
                return matches[0].beforeBoundary
            }
            return matches[0].boundary
        }
    }

    /// Every native turn starts a new server. Restore the canonical parent
    /// before forking; a missing or refused parent must remain an error.
    func loadAndForkSession(
        _ request: HarnSessionForkRequest,
        cwd: String,
        environmentPolicy: HarnSessionEnvironmentPolicy
    ) async throws -> ACPValue {
        loadingParentSession.withLock { $0 = request.sourceSessionId }
        defer { loadingParentSession.withLock { $0 = nil } }
        // Loading replays the parent's notifications. The UI already owns
        // that history, so it must not append the replay to the child's turn.
        _ = try await loadSession(request.sourceSessionId, cwd: cwd, environmentPolicy: environmentPolicy)
        return try await forkLoadedSession(request, environmentPolicy: environmentPolicy)
    }

    /// Fork an already loaded parent at the boundary Harn acknowledges for
    /// the selection. `inheritWorkspaceCheckpoint` copies its file history.
    func forkLoadedSession(
        _ request: HarnSessionForkRequest,
        environmentPolicy: HarnSessionEnvironmentPolicy,
        inheritWorkspaceCheckpoint: Bool = false
    ) async throws -> ACPValue {
        let acknowledged = try await sendRequest(
            method: HarnACPDispatchedMethod.harnSessionHistoryBoundaries.rawValue,
            params: .object(["sessionId": .string(request.sourceSessionId)])
        )
        let history = try JSONDecoder().decode(
            HarnCanonicalHistoryBoundaries.self, from: JSONEncoder().encode(acknowledged)
        )
        let boundary = try Self.forkBoundary(for: request, history: history)
        var params: [String: ACPValue] = [
            "sessionId": .string(request.sourceSessionId),
            "canonicalBoundary": try JSONDecoder().decode(ACPValue.self, from: JSONEncoder().encode(boundary)),
            "environmentPolicy": environmentPolicy.acpValue
        ]
        if let branchName = request.branchName, !branchName.isEmpty {
            params["branch_name"] = .string(branchName)
        }
        if inheritWorkspaceCheckpoint { params["inheritWorkspaceCheckpoint"] = .bool(true) }
        return try await sendRequest(method: "session/fork", params: .object(params))
    }

    /// Every session a notification names, in any envelope Harn emits: the
    /// top level or a nested `session/update` `update`, under either key
    /// spelling. It does not depend on the event kind, so a kind this build
    /// cannot decode is still attributed to its session.
    static func notificationSessionIds(_ params: ACPValue?) -> Set<String> {
        guard let root = params?.objectValue else { return [] }
        let envelopes = [root, root["update"]?.objectValue].compactMap { $0 }
        return Set(envelopes.flatMap { envelope in
            ["sessionId", "session_id"].compactMap { envelope[$0]?.stringValue }.filter { !$0.isEmpty }
        })
    }
}
