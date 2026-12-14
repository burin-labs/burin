import Foundation
import BurinHostCoreBindings

struct HarnMonitorRoots: Sendable {
    let environment: [String: String]
    let cwd: URL?

    init(environment: [String: String], cwd: URL?) {
        let names: Set<String> = ["HOME", "HARN_PROJECT_ROOT", "HARN_STATE_DIR", "HARN_RUN_DIR",
                                  "HARN_WORKTREE_DIR", "HARN_EXT_SIGNALS_DIR"]
        self.environment = environment.filter { names.contains($0.key) }
        self.cwd = cwd
    }
}

extension HarnVMBridge {
    /// Bind monitor acceptance to the roots captured by this actual runtime.
    public func makeMonitorSession(projectRoot: String, intervalSeconds: UInt32) throws -> NativeMonitorSession? {
        guard let sessionId, let roots = monitorRoots,
              let paths = Self.runtimePaths(projectRoot: projectRoot, environment: roots.environment) else { return nil }
        let home = roots.environment["HOME"] ?? NSHomeDirectory()
        let inbox = roots.environment["HARN_EXT_SIGNALS_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? URL(fileURLWithPath: home).appendingPathComponent(".harn/signals").path
        let inboxURL = URL(fileURLWithPath: inbox, relativeTo: roots.cwd).standardizedFileURL
        return try NativeMonitorSession(projectRoot: paths.projectRoot, stateRoot: paths.stateRoot,
                                        inboxDir: inboxURL.path, sessionId: sessionId,
                                        intervalSeconds: intervalSeconds)
    }
}
