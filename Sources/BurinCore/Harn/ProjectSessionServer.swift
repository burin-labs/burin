import Foundation
import LSPClient

/// The private Harn server this app reads and edits saved sessions through:
/// at most one per project, started by the first request that needs it.
///
/// It is reachable only from this Mac, on a random port, with a random key.
/// It stops when idle, when asked to, and whenever this app goes away, however
/// that happens: a small shell holds a pipe from the app and stops the server
/// when the pipe closes.
public actor ProjectSessionServer {
    public static let shared = ProjectSessionServer()

    public struct Launch: Sendable {
        public let projectRoot: String
        public let pipelinePath: String
        public let harnBinaryPath: String
        public let privacyProfile: PrivacyProfile

        public init(projectRoot: String, pipelinePath: String, harnBinaryPath: String, privacyProfile: PrivacyProfile) {
            self.projectRoot = projectRoot
            self.pipelinePath = pipelinePath
            self.harnBinaryPath = harnBinaryPath
            self.privacyProfile = privacyProfile
        }
    }

    private struct Server {
        let launch: Launch
        let process: Process
        let lifeline: Pipe
        let client: LocalAgentServerClient
        let use: ServerUse
    }

    private let idleLimit: TimeInterval
    /// Long, because the first run of a newly installed Harn is slow on a busy
    /// Mac. A server that exits ends the wait at once.
    private let readyLimit: TimeInterval
    private var running: [String: Server] = [:]
    private var starting: [String: (id: UUID, task: Task<LocalAgentServerClient, Error>)] = [:]

    public init(idleLimit: TimeInterval = 120, readyLimit: TimeInterval = 30) {
        self.idleLimit = idleLimit
        self.readyLimit = readyLimit
    }

    /// A client for the project's sessions. A server the person started for
    /// this project is reused when it runs the same Harn under the same
    /// privacy limits; it is never stopped from here.
    public func client(for launch: Launch) async throws -> LocalAgentServerClient {
        let root = launch.projectRoot
        if let server = running[root] {
            if server.process.isRunning, server.launch.privacyProfile == launch.privacyProfile {
                server.use.touch()
                return server.client
            }
            stop(projectRoot: root)
        }
        if let pending = starting[root] { return try await pending.task.value }
        let id = UUID()
        let task = Task { try await self.attachOrStart(launch) }
        starting[root] = (id, task)
        defer { if starting[root]?.id == id { starting[root] = nil } }
        return try await task.value
    }

    /// Stop the server started here for a project, also one still starting.
    /// The next request starts another.
    public func stop(projectRoot: String) {
        starting.removeValue(forKey: projectRoot)?.task.cancel()
        running.removeValue(forKey: projectRoot).map { Self.close($0.lifeline) }
    }

    public func stopAll() {
        for root in Set(running.keys).union(starting.keys) { stop(projectRoot: root) }
    }

    /// The shell each running server lives under, by project.
    var processIDs: [String: Int32] {
        running.filter(\.value.process.isRunning).mapValues(\.process.processIdentifier)
    }

    var startingProjects: Set<String> { Set(starting.keys) }

    private func attachOrStart(_ launch: Launch) async throws -> LocalAgentServerClient {
        if let existing = await Self.existingServer(for: launch) { return existing }
        return try await start(launch)
    }

    private static func existingServer(for launch: Launch) async -> LocalAgentServerClient? {
        guard let handle = try? await ExternalHarnRuntime().attachIfHealthy(
            workspaceRoot: launch.projectRoot, requiring: launch.privacyProfile
        ), handle.state.harnBinaryPath == launch.harnBinaryPath,
        // The same file, unchanged since the server started, is the same version.
        let changed = (try? FileManager.default.attributesOfItem(atPath: launch.harnBinaryPath))?[.modificationDate] as? Date,
        changed < handle.state.startedAt else { return nil }
        return handle.client
    }

    private func start(_ launch: Launch) async throws -> LocalAgentServerClient {
        let host = "127.0.0.1"
        guard let port = (0..<16).lazy.map({ _ in Int.random(in: 49_152...65_535) })
            .first(where: { ExternalHarnRuntime.isPortAvailable(host: host, port: $0) }),
            let baseURL = URL(string: "http://\(host):\(port)") else {
            throw ExternalHarnRuntimeError.launchFailed("no free port")
        }
        let key = UUID().uuidString + UUID().uuidString
        let plan = ExternalHarnRuntime.LaunchPlan(
            workspaceRoot: launch.projectRoot, pipelinePath: launch.pipelinePath,
            harnBinaryPath: launch.harnBinaryPath, bindHost: host, apiKey: key, privacyProfile: launch.privacyProfile
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", Self.supervisor, "burin-session-server",
            launch.harnBinaryPath, "serve", "api", "--bind", "\(host):\(port)", launch.pipelinePath
        ]
        // The project is named in the environment. Harn looks for configuration
        // from the folder it runs in, and a project's own must not load here.
        process.currentDirectoryURL = URL(fileURLWithPath: launch.pipelinePath).deletingLastPathComponent()
        // The key travels here and nowhere else: arguments are public.
        process.environment = ProcessInfo.processInfo.environment.merging(
            ExternalHarnRuntime.harnLaunchEnvironment(for: plan), uniquingKeysWith: { _, prepared in prepared }
        )
        let lifeline = Pipe()
        _ = fcntl(lifeline.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        process.standardInput = lifeline
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // The closing pipe stops it, so the exit reaper must not kill the shell
        // that is waiting to do so.
        try ChildProcessLaunch.launch(process, lifetime: .outlivesHost)

        let deadline = Date().addingTimeInterval(readyLimit)
        while await !ExternalHarnRuntime.defaultHealthProbe(baseURL, key).ok {
            guard process.isRunning, Date() < deadline, !Task.isCancelled else {
                Self.close(lifeline)
                throw ExternalHarnRuntimeError.healthProbeFailed("the session server did not start")
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        // Stopped while it was starting: nobody is left to use it.
        guard !Task.isCancelled else {
            Self.close(lifeline)
            throw CancellationError()
        }
        let use = ServerUse()
        let client = LocalAgentServerClient(baseURL: baseURL, apiKey: key, httpClient: CountingHTTPClient(use: use))
        running[launch.projectRoot] = Server(launch: launch, process: process, lifeline: lifeline, client: client, use: use)
        stopWhenIdle(launch.projectRoot, use: use)
        return client
    }

    private func stopWhenIdle(_ root: String, use: ServerUse) {
        Task { [weak self, idleLimit] in
            while true {
                try? await Task.sleep(for: .seconds(max(0.05, use.remaining(of: idleLimit))))
                guard let self, await self.isCurrent(root, use) else { return }
                if use.remaining(of: idleLimit) <= 0 { return await self.stop(projectRoot: root) }
            }
        }
    }

    private func isCurrent(_ root: String, _ use: ServerUse) -> Bool { running[root]?.use === use }

    private static func close(_ lifeline: Pipe) { try? lifeline.fileHandleForWriting.close() }

    /// Runs the server beside a reader of the app's pipe. Whichever ends first
    /// ends the other: the reader stops the server, and once the server is gone
    /// the reader goes too, so it can never signal a process ID that has been
    /// given to something else since.
    private static let supervisor = """
    exec 3<&0
    "$@" 3<&- </dev/null &
    server=$!
    (read -r _ <&3; kill "$server") 2>/dev/null &
    reader=$!
    exec 3<&-
    wait "$server"
    kill "$reader" 2>/dev/null
    """
}

/// When a server was last asked for something, and whether it is answering now.
private final class ServerUse: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var active = 0

    func touch() { lock.withLock { last = Date() } }
    func begin() { lock.withLock { active += 1 } }
    func end() { lock.withLock { active -= 1; last = Date() } }

    func remaining(of limit: TimeInterval) -> TimeInterval {
        lock.withLock { active > 0 ? limit : limit - Date().timeIntervalSince(last) }
    }
}

private struct CountingHTTPClient: HarnAgentsHTTPClient {
    let use: ServerUse
    private let base = URLSessionHarnAgentsHTTPClient()

    init(use: ServerUse) { self.use = use }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        use.begin()
        defer { use.end() }
        return try await base.data(for: request)
    }

    func privateInputData(for request: URLRequest) async throws -> (Data, URLResponse) {
        use.begin()
        defer { use.end() }
        return try await base.privateInputData(for: request)
    }
}
