import Foundation
import LSPClient

/// Git discovery must not start Apple's developer-tools installer.
public enum GitExecutableResolver {
    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        resolve(
            searchDirectories: ExecutableResolver.pathEntries(environment["PATH"])
                + ExecutableResolver.commonSearchDirectories(environment: environment),
            developerToolsAvailable: { processDeveloperTools.available() }
        )
    }

    private static let processDeveloperTools = DeveloperToolsAnswer { developerToolsAvailable() }

    /// Every Git lookup asks this when `/usr/bin/git` comes first, so a found
    /// toolchain is remembered for the process instead of spawning
    /// `xcode-select` per lookup. A missing one is asked again, so tools
    /// installed while Burin runs are picked up.
    final class DeveloperToolsAnswer: @unchecked Sendable {
        private let probe: () -> Bool?
        private let found = MutexBox(initialState: false)

        init(probe: @escaping () -> Bool?) {
            self.probe = probe
        }

        func available() -> Bool {
            if found.withLock({ $0 }) { return true }
            // Probe outside the lock: waiting on the child can run the caller's
            // run loop, which may re-enter a Git lookup on this thread.
            guard probe() == true else { return false }
            found.withLock { $0 = true }
            return true
        }
    }

    public static func resolve(
        searchDirectories: [String],
        developerToolsAvailable: () -> Bool,
        fileManager: FileManager = .default
    ) -> String? {
        for directory in searchDirectories {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent(
                ExecutableResolver.executableName("git")
            )
            guard fileManager.isExecutableFile(atPath: candidate.path) else { continue }
            #if os(macOS)
            if candidate.resolvingSymlinksInPath().path == "/usr/bin/git", !developerToolsAvailable() {
                continue
            }
            #endif
            return candidate.path
        }
        return nil
    }

    public static func developerToolsAvailable() -> Bool? {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? ChildProcessLaunch.launch(process)) != nil else { return nil }
        process.waitUntilExit()
        return process.terminationStatus == 0
        #else
        return nil
        #endif
    }
}
