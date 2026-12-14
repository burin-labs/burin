import Foundation
import BurinCore

/// Each turn's steps from the agent loop through runtime launch, session, and prompt,
/// so a turn that never starts its command names the step it stopped at.
final class TurnLifecycleRecorder: @unchecked Sendable {
    private static let categories: Set<String> = ["AgentLoop", "WorkspaceRuntime", "TurnLifecycle"]
    private let lock = NSLock()
    private let started = ContinuousClock.now
    private var lines: [String] = []
    private var token: BurinLogSinkToken?

    init() {
        token = BurinLogger.registerSink { [weak self] subsystem, category, _, message in
            guard subsystem == "com.burin.code", Self.categories.contains(category), let self else { return }
            let elapsed = (ContinuousClock.now - self.started).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            self.lock.withLock { self.lines.append(String(format: "+%.2fs [%@] %@", seconds, category, message)) }
        }
    }

    func recent(_ count: Int = 40) -> String {
        lock.withLock { lines.suffix(count).joined(separator: "\n") }
    }
}
