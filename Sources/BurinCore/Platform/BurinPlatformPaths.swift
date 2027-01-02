import BurinHostCoreBindings
import Foundation
import LSPClient

public enum BurinPlatformPaths {
    public static var homeDirectory: String {
        homeDirectory(environment: ProcessInfo.processInfo.environment)
    }

    public static func homeDirectory(environment: [String: String]) -> String {
        LSPClient.PlatformEnvironment.homeDirectory(environment: environment)
            ?? FileManager.default.homeDirectoryForCurrentUser.path
    }

    public static var userConfigDirectory: String {
        let environment = ProcessInfo.processInfo.environment
        #if os(Windows)
        if let appData = environment["APPDATA"], !appData.isEmpty {
            return (appData as NSString).appendingPathComponent("Burin")
        }
        #endif
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return (xdg as NSString).appendingPathComponent("burin")
        }
        return (homeDirectory as NSString).appendingPathComponent(".config/burin")
    }

    /// Environment flag a test sets when it genuinely needs the developer's real
    /// `~/.burin` rather than the isolated per-process root.
    ///
    /// The sibling of `SystemCredentialAccessPolicy.testOptInEnvironmentKey`: the
    /// test-process term is a targeted redirect, and this turns it back off.
    public static let realBurinHomeTestOptInEnvironmentKey = "BURIN_TEST_BURIN_HOME"

    /// Which root ``burinDirectory`` resolves to, and why.
    ///
    /// The verdict is a pure function of explicit inputs so the production
    /// branch can be asserted from inside a test process, where every ambient
    /// signal already reads as "test".
    public enum BurinHomeDecision: Equatable {
        /// `BURIN_HOME` named the root outright. Always wins, on every surface.
        case explicitOverride(String)
        /// A test process that named no root: an isolated per-process root.
        case testProcessSandbox
        /// The user's real `~/.burin`.
        case userHome
    }

    /// Decide which root owns this process's Burin state.
    ///
    /// `BURIN_HOME` keeps its existing precedence, so the hermetic redirect the
    /// first-run gauntlet and the Harn pipelines already rely on stays the one
    /// way to name a root explicitly. The test-process term sits after it: a
    /// test that has already isolated itself is left alone, and a test that has
    /// not is redirected instead of reaching the developer's real state.
    public static func burinHomeDecision(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName
    ) -> BurinHomeDecision {
        if let override = environment["BURIN_HOME"], !override.isEmpty {
            return .explicitOverride(override)
        }
        guard SystemCredentialAccessPolicy.isTestProcess(
            environment: environment,
            processName: processName
        ) else {
            return .userHome
        }
        if BurinEnvironmentFlag.isEnabled(
            realBurinHomeTestOptInEnvironmentKey,
            environment: environment
        ) {
            return .userHome
        }
        return .testProcessSandbox
    }

    /// The isolated root a test process resolves to.
    ///
    /// Keyed by process id so concurrent test binaries — several worktrees on
    /// one machine — never share state, and stable within a process so every
    /// call site that binds a path once binds the same one.
    public static func testProcessSandboxDirectory(
        temporaryDirectory: String,
        processIdentifier: Int32
    ) -> String {
        let root = (temporaryDirectory as NSString).appendingPathComponent("burin-test-home")
        return (root as NSString).appendingPathComponent(String(processIdentifier))
    }

    /// This process's sandbox root, resolved and created once.
    ///
    /// Callers that reached the real `~/.burin` found an existing directory, so
    /// the redirect provisions one rather than handing back a path whose parent
    /// is missing.
    private static let ambientTestProcessSandboxDirectory: String = {
        let path = testProcessSandboxDirectory(
            temporaryDirectory: NSTemporaryDirectory(),
            processIdentifier: ProcessInfo.processInfo.processIdentifier
        )
        try? FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: true
        )
        return path
    }()

    public static var burinDirectory: String {
        burinDirectory(environment: ProcessInfo.processInfo.environment)
    }

    public static func burinDirectory(
        environment: [String: String],
        processName: String = ProcessInfo.processInfo.processName
    ) -> String {
        switch burinHomeDecision(environment: environment, processName: processName) {
        case .explicitOverride(let override):
            return override
        case .testProcessSandbox:
            return ambientTestProcessSandboxDirectory
        case .userHome:
            return (homeDirectory(environment: environment) as NSString)
                .appendingPathComponent(".burin")
        }
    }

    /// Where looking upwards for a file's project ends, and where trust covers
    /// only the folder itself.
    public static func projectSearchBoundaries(
        home: String = homeDirectory, burinHome: String = burinDirectory
    ) -> [String] {
        BurinHostCoreBindings.foldersThatAreNoProject(
            temporary: FileManager.default.temporaryDirectory.path, home: home, burinHome: burinHome
        )
    }

    /// Burin-owned root for user-scoped learned agent context.
    ///
    /// The embedded Harn runtime stores its session database beneath this
    /// directory, isolated from a standalone Harn installation's state.
    public static var userStateDirectory: String {
        burinFile("agent-context")
    }

    public static func userStateDirectory(environment: [String: String]) -> String {
        burinFile("agent-context", environment: environment)
    }

    public static var pathListSeparator: String {
        LSPClient.PlatformEnvironment.pathListSeparator
    }

    public static var executableSuffix: String {
        #if os(Windows)
        return ".exe"
        #else
        return ""
        #endif
    }

    public static func expandHome(in path: String) -> String {
        if path == "$HOME" || path == "~" {
            return homeDirectory
        }
        if path.hasPrefix("$HOME/") {
            return homeDirectory + String(path.dropFirst("$HOME".count))
        }
        if path.hasPrefix("~/") {
            return homeDirectory + String(path.dropFirst("~".count))
        }
        return path
    }

    public static func burinFile(_ relativePath: String) -> String {
        (burinDirectory as NSString).appendingPathComponent(relativePath)
    }

    public static func burinFile(_ relativePath: String, environment: [String: String]) -> String {
        (burinDirectory(environment: environment) as NSString).appendingPathComponent(relativePath)
    }
}
