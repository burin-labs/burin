//
//  DaemonProtocol.swift
//  BurinCore
//
//  Shared types for the workspace daemon: a long-lived process that holds
//  LSP servers and the project index, communicating via a Unix domain socket.
//
//  Protocol: JSON Lines over Unix socket. Each message is a single JSON object
//  followed by a newline. Requests have an "id" and "method", responses echo
//  the "id" back with a "result" or "error".
//

import Foundation

// MARK: - Daemon state on disk

/// Written to .burin/daemon/state.json when the daemon starts.
/// Clients read this to find the socket and verify the daemon is alive.
public struct DaemonState: Codable {
    public let pid: Int32
    public let socketPath: String
    public let projectRoot: String
    public let startedAt: Date
    public let languages: [String]  // active LSP language IDs

    public init(pid: Int32, socketPath: String, projectRoot: String, startedAt: Date, languages: [String]) {
        self.pid = pid
        self.socketPath = socketPath
        self.projectRoot = projectRoot
        self.startedAt = startedAt
        self.languages = languages
    }
}

// MARK: - Request/Response

public struct DaemonRequest: Codable {
    public let id: String
    public let method: String
    public let params: [String: ACPValue]?

    public init(id: String, method: String, params: [String: ACPValue]? = nil) {
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct DaemonResponse: Codable {
    public let id: String
    public let result: ACPValue?
    public let error: String?

    public init(id: String, result: ACPValue? = nil, error: String? = nil) {
        self.id = id
        self.result = result
        self.error = error
    }
}

// MARK: - Methods

public enum DaemonMethod {
    /// Ping — returns "pong"
    public static let ping = "ping"

    /// Shutdown the daemon
    public static let shutdown = "shutdown"

    /// Get daemon status (uptime, active languages, memory)
    public static let status = "status"

    /// Block until the daemon finishes its initial scan + index build. Clients
    /// call this right after `ping` so the first real RPC doesn't eat a
    /// multi-second wait inside `workspace/call`.
    public static let ready = "ready"

    /// Block until the daemon's LSP warmup task has finished. Returns even if
    /// some servers failed (their issues are surfaced via `status.lsp_issues`).
    /// Separate from `ready` so the TUI can render a usable chat surface
    /// while LSPs are still spinning up — and re-poll status when it returns.
    public static let lspReady = "lsp_ready"

    /// Invoke a typed capability op against the workspace service.
    public static let workspaceCall = "workspace/call"

    /// Notify the workspace service that a file changed on disk.
    public static let fileChanged = "workspace/file_changed"

    /// Return the generated provider/alias/model catalog as JSON. Backed by
    /// BurinCore.ProviderRegistry so every frontend sees the same view.
    public static let providersList = "providers/list"

    /// Return the slash-command catalog as JSON. Backed by
    /// BurinCore.SlashCommandRegistry.
    public static let commandsList = "commands/list"
}

// MARK: - Paths

public struct DaemonPaths {
    public let projectRoot: String

    public init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    public var daemonDir: String {
        (projectRoot as NSString).appendingPathComponent(".burin/daemon")
    }

    public var stateFile: String {
        (daemonDir as NSString).appendingPathComponent("state.json")
    }

    public var socketPath: String {
        let data = Data(projectRoot.utf8)
        let hash = String(ContentHasher.hash(data), radix: 16)
        return ("/tmp" as NSString).appendingPathComponent("burin-daemon-\(hash).sock")
    }

    public var logFile: String {
        (daemonDir as NSString).appendingPathComponent("daemon.log")
    }

    public var lockFile: String {
        (daemonDir as NSString).appendingPathComponent("daemon.lock")
    }

    /// Read the daemon state from disk. Returns nil if no daemon is running.
    public func readState() -> DaemonState? {
        guard let data = FileManager.default.contents(atPath: stateFile) else { return nil }
        return try? JSONDecoder().decode(DaemonState.self, from: data)
    }

    /// Check if a daemon is running (PID alive + socket exists).
    public func isRunning() -> Bool {
        guard let state = readState() else { return false }
        // Check if process is still alive
        return kill(state.pid, 0) == 0
    }

    /// Clean up daemon state files.
    public func cleanup() {
        try? FileManager.default.removeItem(atPath: stateFile)
        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: lockFile)
    }
}
