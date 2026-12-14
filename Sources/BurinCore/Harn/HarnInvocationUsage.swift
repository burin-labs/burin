import Foundation

/// Binds a durable session's latest usage to the invocation that just ran.
/// A loaded or forked session can still project its preceding invocation when
/// the next prompt fails before Harn writes `agent_run_started`.
public final class HarnInvocationUsage: Sendable {
    public struct Measurement: Sendable {
        public let executionID: String
        public let usage: HarnRunViewUsage
    }

    private struct State {
        var sessionID: String?
        var previousExecutionID: String?
        var prepared = false
        var measurement: Measurement?
    }

    private let state = MutexBox(initialState: State())
    private let loader: HarnRunSessionViewLoader
    private let projectRoot: String

    public init(projectRoot: String, loader: HarnRunSessionViewLoader = HarnRunSessionViewLoader()) {
        self.projectRoot = projectRoot
        self.loader = loader
    }

    public var measurement: Measurement? { state.withLock { $0.measurement } }

    func beginAttempt() { state.withLock { $0 = State() } }

    /// Called after the actual session identity is acknowledged and before any
    /// prompt can execute. Forks must inspect the selected child, not its parent tip.
    func prepare(sessionID: String, sessionStart: HarnSessionStart) async {
        let previous: HarnRunView?
        if sessionStart == .new {
            previous = nil
        } else {
            guard let view = try? await loader.runViewFromSessionAsync(
                sessionID: sessionID, projectRoot: projectRoot, timeoutSeconds: 3
            ) else { return }
            previous = view
        }
        state.withLock {
            $0.sessionID = sessionID
            $0.previousExecutionID = previous?.evidence.executionId
            $0.prepared = true
        }
    }

    /// Missing or unchanged identity means unavailable usage, never a reported zero.
    /// It reads the session store through a separate `harn` process, so a host calls it
    /// after handing the runtime back, never while the next prompt waits on it.
    public func settle(sessionID: String?) async {
        let baseline = state.withLock { $0 }
        guard baseline.prepared, let sessionID, sessionID == baseline.sessionID,
              let view = try? await loader.runViewFromSessionAsync(
                sessionID: sessionID, projectRoot: projectRoot, timeoutSeconds: 3
              ), let executionID = view.evidence.executionId, !executionID.isEmpty,
              executionID != baseline.previousExecutionID else { return }
        state.withLock { $0.measurement = Measurement(executionID: executionID, usage: view.usage) }
    }
}
