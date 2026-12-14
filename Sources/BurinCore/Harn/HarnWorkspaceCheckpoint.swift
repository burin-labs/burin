import Foundation

let harnVMBridgeLog = BurinLogger(subsystem: "com.burin.code", category: "HarnVMBridge")

/// One file in a Harn workspace checkpoint plan or restore receipt.
public struct HarnWorkspaceCheckpointEntry: Decodable, Equatable, Sendable {
    public enum Action: String, Decodable, Sendable {
        case restore, delete, recreate, refuse, skip, fail
    }

    public let path: String
    public let action: Action
    public let reason: String?

    public init(path: String, action: Action, reason: String? = nil) {
        self.path = path
        self.action = action
        self.reason = reason
    }
}

/// A call after the boundary whose effect a file restore cannot undo.
public struct HarnIrreversibleEffect: Decodable, Equatable, Sendable {
    public enum SideEffect: String, Decodable, Sendable {
        case network
        case desktopControl = "desktop_control"
    }

    public let callId: String
    public let invocation: Int
    public let sideEffect: SideEffect

    public init(callId: String, invocation: Int, sideEffect: SideEffect) {
        self.callId = callId
        self.invocation = invocation
        self.sideEffect = sideEffect
    }
}

public struct HarnWorkspaceCheckpointPlan: Decodable, Equatable, Sendable {
    public let boundaryId: String
    public let entries: [HarnWorkspaceCheckpointEntry]
    public let irreversible: [HarnIrreversibleEffect]

    public init(boundaryId: String, entries: [HarnWorkspaceCheckpointEntry], irreversible: [HarnIrreversibleEffect]) {
        self.boundaryId = boundaryId
        self.entries = entries
        self.irreversible = irreversible
    }
}

public struct HarnWorkspaceCheckpointReceipt: Decodable, Equatable, Sendable {
    public let boundaryId: String
    public let restored: [HarnWorkspaceCheckpointEntry]
    public let refused: [HarnWorkspaceCheckpointEntry]
    public let skipped: [HarnWorkspaceCheckpointEntry]
    public let failed: [HarnWorkspaceCheckpointEntry]
    public let irreversible: [HarnIrreversibleEffect]

    public init(
        boundaryId: String, restored: [HarnWorkspaceCheckpointEntry] = [], refused: [HarnWorkspaceCheckpointEntry] = [],
        skipped: [HarnWorkspaceCheckpointEntry] = [], failed: [HarnWorkspaceCheckpointEntry] = [],
        irreversible: [HarnIrreversibleEffect] = []
    ) {
        self.boundaryId = boundaryId
        self.restored = restored
        self.refused = refused
        self.skipped = skipped
        self.failed = failed
        self.irreversible = irreversible
    }
}

/// Harn's explicit "no checkpoint to use", never an empty success.
public struct HarnWorkspaceCheckpointUnavailable: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case noCheckpoint, unknownBoundary, captureFailed, callsInFlight, incompleteAttribution
        case workspaceRootChanged, notAGitWorktree, gitUnavailable
        /// The session load did not confirm checkpoint tracking.
        case trackingNotConfirmed
        /// The restore request failed after the fork was made; some files
        /// may have been written.
        case restoreInterrupted
        case other(String)

        private static let wire: [String: Reason] = [
            "no_checkpoint": .noCheckpoint, "unknown_boundary": .unknownBoundary,
            "capture_failed": .captureFailed, "calls_in_flight": .callsInFlight,
            "incomplete_attribution": .incompleteAttribution, "workspace_root_changed": .workspaceRootChanged,
            "not_a_git_worktree": .notAGitWorktree, "git_unavailable": .gitUnavailable
        ]

        init(wire value: String) { self = Self.wire[value] ?? .other(value) }
    }

    public let reason: Reason
    public let detail: String

    public init(reason: Reason, detail: String) {
        self.reason = reason
        self.detail = detail
    }
}

public enum HarnWorkspaceCheckpointAction: Sendable, Equatable {
    case plan(boundaryId: String)
    case restore(boundaryId: String)

    var wireName: String {
        switch self {
        case .plan: return "plan"
        case .restore: return "restore"
        }
    }

    var boundaryId: String {
        switch self {
        case .plan(let id), .restore(let id): return id
        }
    }
}

/// A rewind: fork before a message and, when `restore` is set, restore its
/// files only if the parent's plan still equals the one the person approved.
public struct HarnRewindRequest: Equatable, Sendable {
    public struct Restore: Equatable, Sendable {
        public let boundaryId: String
        public let approved: HarnWorkspaceCheckpointPlan

        public init(boundaryId: String, approved: HarnWorkspaceCheckpointPlan) {
            self.boundaryId = boundaryId
            self.approved = approved
        }
    }

    public let fork: HarnSessionForkRequest
    public let restore: Restore?

    public init(fork: HarnSessionForkRequest, restore: Restore?) {
        self.fork = fork
        self.restore = restore
    }
}

public enum HarnRewindOutcome: Equatable, Sendable {
    /// The parent's plan no longer matches the approved one. Nothing was forked.
    case planChanged(HarnWorkspaceCheckpointOutcome)
    /// Harn forked, but the conversation could not be opened. Files untouched.
    case notOpened(forkSessionId: String)
    /// The fork is open. `restore` is the file outcome when one was asked for.
    case rewound(forkSessionId: String, inheritedHistory: Bool, restore: HarnWorkspaceCheckpointOutcome?)
}

/// What a checkpoint action returned, validated once at the ACP seam.
public enum HarnWorkspaceCheckpointOutcome: Equatable, Sendable {
    case planned(HarnWorkspaceCheckpointPlan)
    case restored(HarnWorkspaceCheckpointReceipt)
    case unavailable(HarnWorkspaceCheckpointUnavailable)

    /// Decode a plan or restore result; `isPlan` picks the success shape.
    static func decode(_ value: ACPValue, isPlan: Bool) throws -> Self {
        let data = try JSONEncoder().encode(value)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        struct Availability: Decodable {
            let available: Bool
            let reason: String?
            let detail: String?
        }
        let availability = try decoder.decode(Availability.self, from: data)
        guard availability.available else {
            return .unavailable(.init(
                reason: .init(wire: availability.reason ?? ""), detail: availability.detail ?? ""
            ))
        }
        return isPlan
            ? .planned(try decoder.decode(HarnWorkspaceCheckpointPlan.self, from: data))
            : .restored(try decoder.decode(HarnWorkspaceCheckpointReceipt.self, from: data))
    }

    /// The fork response's `workspaceCheckpoint` field: nil when inherited.
    static func forkHistory(_ value: ACPValue?) -> HarnWorkspaceCheckpointUnavailable? {
        guard let object = value?.objectValue else {
            return .init(reason: .trackingNotConfirmed, detail: "session/fork returned no workspaceCheckpoint result")
        }
        if object["available"]?.boolValue == true { return nil }
        return .init(reason: .init(wire: object["reason"]?.stringValue ?? ""), detail: object["detail"]?.stringValue ?? "")
    }
}

extension HarnVMBridge {
    static let workspaceCheckpointTrackingKey = "workspaceCheckpointTracking"

    static func confirmsWorkspaceCheckpointTracking(_ sessionResult: ACPValue) -> Bool {
        sessionResult.objectValue?[workspaceCheckpointTrackingKey]?.boolValue == true
    }

    /// Adopt a session/new, load or fork result. Returns whether Harn
    /// confirmed checkpoint tracking; a missing confirmation means off.
    @discardableResult
    func adoptSession(_ result: ACPValue, id: String? = nil) -> Bool {
        let adopted = id ?? result.objectValue?["sessionId"]?.stringValue
        serialQueue.sync { sessionId = adopted }
        let tracking = Self.confirmsWorkspaceCheckpointTracking(result)
        if !tracking, let adopted {
            harnVMBridgeLog.warning("session \(adopted) has no workspace checkpoint tracking; file rewind is unavailable")
        }
        return tracking
    }

    /// Start the runtime for checkpoint work between turns, with no prompt.
    private func beginBetweenTurns(
        pipelinePath: String, projectRoot: String, agentMode: String?
    ) async throws -> (cwd: String, policy: HarnSessionEnvironmentPolicy) {
        let sessionCWD = try Self.agentWorkspaceRoot(projectRoot: projectRoot, environment: config.extraEnvironment)
        try serialQueue.sync {
            try turnAdmission.begin()
            sessionId = nil
        }
        startTimeout()
        let policy = try await initializeRuntime(pipelinePath: pipelinePath, mode: agentMode, workspaceRoot: sessionCWD)
        return (sessionCWD, policy)
    }

    /// Run one checkpoint action in a fresh runtime. A load that does not
    /// confirm tracking sends nothing further.
    func runWorkspaceCheckpoint(
        _ action: HarnWorkspaceCheckpointAction, sessionId savedSessionId: String,
        pipelinePath: String, projectRoot: String, agentMode: String?
    ) async throws -> HarnWorkspaceCheckpointOutcome {
        let runtime = try await beginBetweenTurns(pipelinePath: pipelinePath, projectRoot: projectRoot, agentMode: agentMode)
        guard try await loadForCheckpoint(savedSessionId, runtime: runtime) else { return Self.trackingNotConfirmed }
        return try await sendWorkspaceCheckpoint(action, sessionId: savedSessionId)
    }

    /// One process per rewind: load the parent, re-plan, fork with its file
    /// history, let the host open the fork, and only then restore files,
    /// against the fork when it inherited the history and the parent otherwise.
    func runRewind(
        _ request: HarnRewindRequest, pipelinePath: String, projectRoot: String, agentMode: String?,
        openFork: @escaping @MainActor @Sendable (String) async -> Bool
    ) async throws -> HarnRewindOutcome {
        let runtime = try await beginBetweenTurns(pipelinePath: pipelinePath, projectRoot: projectRoot, agentMode: agentMode)
        let parent = request.fork.sourceSessionId
        let tracking = try await loadForCheckpoint(parent, runtime: runtime)
        if let restore = request.restore {
            let current = tracking
                ? try await sendWorkspaceCheckpoint(.plan(boundaryId: restore.boundaryId), sessionId: parent)
                : Self.trackingNotConfirmed
            guard current == .planned(restore.approved) else { return .planChanged(current) }
        }
        let forked = try await forkLoadedSession(request.fork, environmentPolicy: runtime.policy, inheritWorkspaceCheckpoint: true)
        guard let child = forked.objectValue?["sessionId"]?.stringValue, !child.isEmpty else {
            throw HarnSessionForkError.unacknowledgedSelection
        }
        let history = HarnWorkspaceCheckpointOutcome.forkHistory(forked.objectValue?["workspaceCheckpoint"])
        if let history {
            harnVMBridgeLog.info("fork \(child) has no checkpoint history: \(history.reason) \(history.detail)")
        }
        guard await openFork(child) else { return .notOpened(forkSessionId: child) }
        guard let restore = request.restore else {
            return .rewound(forkSessionId: child, inheritedHistory: history == nil, restore: nil)
        }
        // The fork exists and is open; a failed restore is reported, never thrown.
        let outcome: HarnWorkspaceCheckpointOutcome
        do {
            outcome = try await sendWorkspaceCheckpoint(
                .restore(boundaryId: restore.boundaryId), sessionId: history == nil ? child : parent
            )
        } catch {
            harnVMBridgeLog.error("rewind restore interrupted: \(error.localizedDescription)")
            outcome = .unavailable(.init(reason: .restoreInterrupted, detail: error.localizedDescription))
        }
        return .rewound(forkSessionId: child, inheritedHistory: history == nil, restore: outcome)
    }

    private static let trackingNotConfirmed = HarnWorkspaceCheckpointOutcome.unavailable(.init(
        reason: .trackingNotConfirmed, detail: "session/load did not confirm workspaceCheckpointTracking"
    ))

    private func loadForCheckpoint(
        _ savedSessionId: String, runtime: (cwd: String, policy: HarnSessionEnvironmentPolicy)
    ) async throws -> Bool {
        let loaded = try await resumeSession(savedSessionId, cwd: runtime.cwd, environmentPolicy: runtime.policy)
        return adoptSession(loaded, id: savedSessionId)
    }

    private func sendWorkspaceCheckpoint(
        _ action: HarnWorkspaceCheckpointAction, sessionId: String
    ) async throws -> HarnWorkspaceCheckpointOutcome {
        let result = try await sendRequest(
            method: HarnACPDispatchedMethod.sessionWorkspaceCheckpoint.rawValue,
            params: .object([
                "sessionId": .string(sessionId),
                "action": .string(action.wireName),
                "boundaryId": .string(action.boundaryId)
            ])
        )
        let outcome = try HarnWorkspaceCheckpointOutcome.decode(result, isPlan: action == .plan(boundaryId: action.boundaryId))
        if case .unavailable(let unavailable) = outcome {
            harnVMBridgeLog.info("workspace checkpoint \(action.wireName) unavailable: \(unavailable.reason) \(unavailable.detail)")
        }
        return outcome
    }
}

extension HarnAgentTurn {
    /// Plan or restore between turns: start the runtime, run one checkpoint
    /// action, and stop the process. No prompt.
    public func workspaceCheckpoint(
        _ action: HarnWorkspaceCheckpointAction, sessionId: String,
        pipelinePath: String, projectRoot: String, agentMode: String?
    ) async throws -> HarnWorkspaceCheckpointOutcome {
        try await betweenTurns {
            try await bridge.runWorkspaceCheckpoint(
                action, sessionId: sessionId, pipelinePath: pipelinePath, projectRoot: projectRoot, agentMode: agentMode
            )
        }
    }

    /// Rewind between turns in one runtime process; see `runRewind`.
    public func rewind(
        _ request: HarnRewindRequest, pipelinePath: String, projectRoot: String, agentMode: String?,
        openFork: @escaping @MainActor @Sendable (String) async -> Bool
    ) async throws -> HarnRewindOutcome {
        try await betweenTurns {
            try await bridge.runRewind(
                request, pipelinePath: pipelinePath, projectRoot: projectRoot, agentMode: agentMode, openFork: openFork
            )
        }
    }

    private func betweenTurns<T>(_ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        defer { bridge.finishTurn() }
        do {
            let result = try await body()
            bridge.close()
            _ = await bridge.waitForExit(timeout: 10)
            return result
        } catch {
            bridge.close()
            _ = await bridge.waitForExit(timeout: 10)
            throw error
        }
    }
}
