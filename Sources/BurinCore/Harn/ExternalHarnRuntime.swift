//
//  ExternalHarnRuntime.swift
//  BurinCore
//
//  Supervises a long-lived `harn serve api` process per workspace anchor
//  so the IDE can attach as a peer instead of owning the agent runtime
//  through stdio. The runtime survives IDE quit and IDE crash:
//
//  - State file at `~/.burin/runtime/<sha>/runtime.json` holds the bind
//    port, PID, harn version, and pipeline path. A second IDE launch
//    re-discovers the running server from this file and skips relaunch.
//  - Launch escapes the IDE process group via a POSIX subshell + `</dev/null`
//    so SIGHUP from the parent terminating does not reach the harn child.
//  - Liveness uses `GET /health`; stale PIDs are reaped and the server is
//    relaunched on the next `ensureRunning()` call.
//
//  A platform-supervised variant (launchd on macOS, systemd-user on Linux)
//  can be layered on top via `installSupervisedLaunch(...)`; the discovery
//  path is identical so callers don't branch.
//

import Foundation
import Crypto

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum ExternalHarnRuntimeError: Error, LocalizedError {
    case binaryNotFound
    case pipelineNotFound(String)
    case launchFailed(String)
    case healthProbeFailed(String)
    case stateCorrupt(String)
    case privacyCeilingMismatch

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "harn binary not found (searched PATH, ~/.cargo/bin, bundled)"
        case .pipelineNotFound(let path):
            return "harn serve pipeline not found at \(path)"
        case .launchFailed(let detail):
            return "failed to launch external harn serve: \(detail)"
        case .healthProbeFailed(let detail):
            return "external harn serve did not become ready: \(detail)"
        case .stateCorrupt(let detail):
            return "external harn runtime state corrupt: \(detail)"
        case .privacyCeilingMismatch:
            return "This local server was started with different or unconfirmed privacy settings. Stop it before starting a server with your current settings."
        }
    }
}

/// On-disk record of a running `harn serve api` for a single workspace.
/// Persisted at `<runtimeRoot>/<workspaceHash>/runtime.json`.
public struct ExternalHarnRuntimeState: Codable, Sendable, Equatable {
    public let workspaceRoot: String
    public let pipelinePath: String
    public let harnBinaryPath: String
    public let harnVersion: String
    public let pid: Int32
    public let bindHost: String
    public let port: Int
    public let apiKey: String?
    public let startedAt: Date
    public let logPath: String
    public let privacyProfile: PrivacyProfile

    public init(
        workspaceRoot: String,
        pipelinePath: String,
        harnBinaryPath: String,
        harnVersion: String,
        pid: Int32,
        bindHost: String,
        port: Int,
        apiKey: String?,
        startedAt: Date,
        logPath: String,
        privacyProfile: PrivacyProfile = PrivacyProfile()
    ) {
        self.workspaceRoot = workspaceRoot
        self.pipelinePath = pipelinePath
        self.harnBinaryPath = harnBinaryPath
        self.harnVersion = harnVersion
        self.pid = pid
        self.bindHost = bindHost
        self.port = port
        self.apiKey = apiKey
        self.startedAt = startedAt
        self.logPath = logPath
        self.privacyProfile = privacyProfile
    }

    public var baseURL: URL? {
        URL(string: "http://\(bindHost):\(port)")
    }
}

/// Handle returned by `ExternalHarnRuntime.ensureRunning` — wraps the
/// state record plus a ready-to-use REST client.
public struct ExternalHarnRuntimeHandle: Sendable {
    public let state: ExternalHarnRuntimeState
    public let client: LocalAgentServerClient

    public init(state: ExternalHarnRuntimeState, client: LocalAgentServerClient) {
        self.state = state
        self.client = client
    }
}

/// Per-workspace supervisor for `harn serve api`. Stateless across IDE
/// launches — all coordination is via the on-disk state file.
public final class ExternalHarnRuntime: @unchecked Sendable {
    public struct LaunchPlan: Sendable {
        public let workspaceRoot: String
        public let pipelinePath: String
        public let harnBinaryPath: String
        public let bindHost: String
        /// Optional explicit port. When nil, deterministic-from-workspace.
        public let preferredPort: Int?
        /// Extra env vars to forward to the harn process.
        public let extraEnvironment: [String: String]
        /// Optional API key required by the bind; written into runtime.json.
        public let apiKey: String?
        /// Extra CLI args appended after the pipeline path.
        public let extraArguments: [String]
        public let privacyProfile: PrivacyProfile

        public init(
            workspaceRoot: String,
            pipelinePath: String,
            harnBinaryPath: String,
            bindHost: String = "127.0.0.1",
            preferredPort: Int? = nil,
            extraEnvironment: [String: String] = [:],
            apiKey: String? = nil,
            extraArguments: [String] = [],
            privacyProfile: PrivacyProfile = PrivacyProfile()
        ) {
            self.workspaceRoot = workspaceRoot
            self.pipelinePath = pipelinePath
            self.harnBinaryPath = harnBinaryPath
            self.bindHost = bindHost
            self.preferredPort = preferredPort
            self.extraEnvironment = extraEnvironment
            self.apiKey = apiKey
            self.extraArguments = extraArguments
            self.privacyProfile = privacyProfile
        }
    }

    /// Closure that performs the actual process launch. Injected so tests
    /// can stub out the spawn without forking a real child.
    public typealias Launcher = @Sendable (LaunchPlan, _ port: Int, _ logPath: String) throws -> Int32

    /// Closure that probes whether a given PID is alive. Defaulted to the
    /// POSIX `kill(pid, 0)` no-op signal.
    public typealias LivenessProbe = @Sendable (Int32) -> Bool

    /// Closure that probes the HTTP `/health` endpoint. Returns a tuple
    /// `(ok, version)`. Defaulted to a real URLSession probe.
    public typealias HealthProbe = @Sendable (URL, String?) async -> (ok: Bool, version: String?)

    /// Closure that sends `signal` to `pid`, returning the POSIX `kill`
    /// result. Injected so tests observe the reap without signalling a real
    /// process.
    public typealias Signaller = @Sendable (_ pid: Int32, _ signal: Int32) -> Int32

    private let runtimeRoot: URL
    private let httpClientFactory: () -> HarnAgentsHTTPClient
    private let launcher: Launcher
    private let livenessProbe: LivenessProbe
    private let healthProbe: HealthProbe
    private let signaller: Signaller
    private let now: () -> Date
    private let readinessTimeout: TimeInterval
    private let launchLockTimeout: TimeInterval

    /// A real signal goes only to a pid the real `kill(pid, 0)` probe vouched
    /// for. With an injected `livenessProbe` and no `signaller`, the pid was
    /// never checked against the host, so it is not signalled at all: a test
    /// that fakes liveness for a made-up pid cannot kill whatever process
    /// happens to hold that pid.
    public init(
        runtimeRoot: URL? = nil,
        httpClientFactory: @escaping () -> HarnAgentsHTTPClient = { URLSessionHarnAgentsHTTPClient() },
        launcher: Launcher? = nil,
        livenessProbe: LivenessProbe? = nil,
        healthProbe: HealthProbe? = nil,
        signaller: Signaller? = nil,
        now: @escaping () -> Date = { Date() },
        readinessTimeout: TimeInterval = 10,
        launchLockTimeout: TimeInterval = 60
    ) {
        self.runtimeRoot = runtimeRoot ?? ExternalHarnRuntime.defaultRuntimeRoot()
        self.httpClientFactory = httpClientFactory
        self.launcher = launcher ?? ExternalHarnRuntime.posixDetachedLauncher
        self.livenessProbe = livenessProbe ?? ExternalHarnRuntime.defaultLivenessProbe
        self.healthProbe = healthProbe ?? ExternalHarnRuntime.defaultHealthProbe
        if let signaller {
            self.signaller = signaller
        } else if livenessProbe == nil {
            self.signaller = ExternalHarnRuntime.posixSignaller
        } else {
            self.signaller = ExternalHarnRuntime.refusingSignaller
        }
        self.now = now
        self.readinessTimeout = readinessTimeout
        self.launchLockTimeout = launchLockTimeout
    }

    // MARK: - Public API

    /// Workspace-anchored directory holding `runtime.json` and log files.
    public func workspaceDirectory(for workspaceRoot: String) -> URL {
        runtimeRoot.appendingPathComponent(Self.workspaceHash(workspaceRoot), isDirectory: true)
    }

    /// Read the persisted runtime state for `workspaceRoot`, if any.
    public func loadState(for workspaceRoot: String) -> ExternalHarnRuntimeState? {
        try? readState(for: workspaceRoot)
    }

    private func readState(for workspaceRoot: String) throws -> ExternalHarnRuntimeState? {
        let url = workspaceDirectory(for: workspaceRoot).appendingPathComponent("runtime.json")
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain, failure.code == NSFileReadNoSuchFileError {
                return nil
            }
            throw ExternalHarnRuntimeError.stateCorrupt("the recorded server could not be read")
        }
        do {
            let state = try Self.stateDecoder.decode(ExternalHarnRuntimeState.self, from: data)
            guard state.workspaceRoot == workspaceRoot else {
                throw ExternalHarnRuntimeError.stateCorrupt("workspace identity mismatch")
            }
            return state
        } catch {
            throw ExternalHarnRuntimeError.stateCorrupt("the recorded server could not be verified")
        }
    }

    /// A healthy server must attest the effective inference ceiling.
    public func loadState(
        for workspaceRoot: String,
        requiring privacyProfile: PrivacyProfile
    ) throws -> ExternalHarnRuntimeState? {
        guard let state = try readState(for: workspaceRoot) else { return nil }
        guard state.privacyProfile == privacyProfile else {
            throw ExternalHarnRuntimeError.privacyCeilingMismatch
        }
        return state
    }

    /// Attached conversations recheck at prompt time, after Settings may change.
    public func requireInferenceAdmission(
        workspaceRoot: String,
        endpoint: URL,
        privacyProfile: PrivacyProfile
    ) async throws {
        if let state = try readState(for: workspaceRoot), state.baseURL == endpoint {
            guard let handle = try await attachIfHealthy(
                workspaceRoot: workspaceRoot, requiring: privacyProfile
            ), handle.state.baseURL == endpoint else {
                throw ExternalHarnRuntimeError.privacyCeilingMismatch
            }
        } else {
            try privacyProfile.requireUnattestedRemoteInference()
        }
    }

    /// Ensure a `harn serve api` is running for `plan.workspaceRoot` and
    /// return a handle. Reuses an existing process if its PID is alive and
    /// `/health` responds; otherwise launches a fresh detached instance.
    ///
    /// Calls for one workspace run one at a time across every instance in
    /// this process, so a second caller reuses the first caller's server
    /// instead of launching and recording a rival one.
    public func ensureRunning(plan: LaunchPlan) async throws -> ExternalHarnRuntimeHandle {
        let directory = workspaceDirectory(for: plan.workspaceRoot)
        return try await Self.launchGate.serialize(directory.standardizedFileURL.path) {
            try await self.ensureRunningSerialized(plan: plan, directory: directory)
        }
    }

    private static let launchGate = WorkspaceLaunchGate()

    private func ensureRunningSerialized(plan: LaunchPlan, directory: URL) async throws -> ExternalHarnRuntimeHandle {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The gate orders callers in this process; the file lock orders IDE
        // processes, so the second one finds the first one's record and
        // reuses its server instead of launching a duplicate.
        let lock = try await Self.acquireLaunchLock(in: directory, timeout: launchLockTimeout)
        defer { close(lock) }

        if let handle = try await reuseIfHealthy(plan: plan, directory: directory) {
            return handle
        }

        let port = try chooseAvailablePort(plan: plan)
        let logURL = directory.appendingPathComponent("serve.log")
        let logPath = logURL.path
        // Truncate the previous log so a fresh launch starts with empty logs.
        // `_ =`: `createFile` is `@discardableResult` on Darwin but not in
        // swift-corelibs-foundation, so the bare call warns only on Linux.
        _ = FileManager.default.createFile(atPath: logPath, contents: Data())

        let pid: Int32
        do {
            pid = try launcher(plan, port, logPath)
        } catch {
            throw ExternalHarnRuntimeError.launchFailed(String(describing: error))
        }

        guard let candidateBaseURL = URL(string: "http://\(plan.bindHost):\(port)") else {
            throw ExternalHarnRuntimeError.launchFailed("invalid bind address: \(plan.bindHost):\(port)")
        }
        let version: String
        do {
            version = try await waitForReady(baseURL: candidateBaseURL, apiKey: plan.apiKey, timeout: readinessTimeout)
        } catch {
            // Never leave a launched server running with no record.
            _ = signaller(pid, SIGTERM)
            if livenessProbe(pid) { _ = signaller(pid, SIGKILL) }
            throw error
        }

        let state = ExternalHarnRuntimeState(
            workspaceRoot: plan.workspaceRoot,
            pipelinePath: plan.pipelinePath,
            harnBinaryPath: plan.harnBinaryPath,
            harnVersion: version,
            pid: pid,
            bindHost: plan.bindHost,
            port: port,
            apiKey: plan.apiKey,
            startedAt: now(),
            logPath: logPath,
            privacyProfile: plan.privacyProfile
        )
        try persist(state: state, in: directory)

        let client = LocalAgentServerClient(
            baseURL: candidateBaseURL,
            apiKey: plan.apiKey,
            httpClient: httpClientFactory()
        )
        return ExternalHarnRuntimeHandle(state: state, client: client)
    }

    /// Build a client for a previously-persisted runtime without launching
    /// (or relaunching) anything. Returns nil if no runtime is recorded or
    /// the recorded process is dead.
    public func attachIfHealthy(
        workspaceRoot: String,
        requiring privacyProfile: PrivacyProfile = PrivacyProfile()
    ) async throws -> ExternalHarnRuntimeHandle? {
        let recorded = try readState(for: workspaceRoot)
        guard let state = recorded,
              let baseURL = state.baseURL,
              livenessProbe(state.pid)
        else { return nil }
        if state.privacyProfile != privacyProfile {
            throw ExternalHarnRuntimeError.privacyCeilingMismatch
        }
        let probe = await healthProbe(baseURL, state.apiKey)
        guard probe.ok else { return nil }
        let client = LocalAgentServerClient(
            baseURL: baseURL,
            apiKey: state.apiKey,
            httpClient: httpClientFactory()
        )
        return ExternalHarnRuntimeHandle(state: state, client: client)
    }

    /// Record an externally-launched `harn serve api` in this runtime's
    /// on-disk state without re-launching it. Used when an out-of-band
    /// supervisor (launchd, a CI fixture, a test harness) already started
    /// the server and we just want the IDE's discovery path to find it.
    public func adopt(state: ExternalHarnRuntimeState) throws {
        let directory = workspaceDirectory(for: state.workspaceRoot)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try persist(state: state, in: directory)
    }

    /// Forcibly shut down the supervised process — used only on explicit
    /// user action (e.g. settings "Stop external runtime"), never on IDE
    /// quit. Removes the state file so the next IDE launch starts fresh.
    /// Shares `ensureRunning`'s per-workspace order, so a shutdown cannot
    /// delete the directory while a launch is publishing into it.
    public func shutdown(workspaceRoot: String, gracePeriod: TimeInterval = 5) async throws {
        let directory = workspaceDirectory(for: workspaceRoot)
        try await Self.launchGate.serialize(directory.standardizedFileURL.path) {
            try await self.shutdownSerialized(workspaceRoot: workspaceRoot, gracePeriod: gracePeriod)
        }
    }

    private func shutdownSerialized(workspaceRoot: String, gracePeriod: TimeInterval) async throws {
        let directory = workspaceDirectory(for: workspaceRoot)
        // No directory means nothing was ever launched for this workspace.
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        // Hold the cross-process launch lock too, so no other IDE process is
        // mid-launch in the directory this removes. Without it, refuse and
        // touch nothing: the server may be one another process is reusing.
        let lock = try await Self.acquireLaunchLock(in: directory, timeout: launchLockTimeout)
        defer { close(lock) }
        guard let state = try readState(for: workspaceRoot) else { return }
        if livenessProbe(state.pid) {
            _ = signaller(state.pid, SIGTERM)
            let deadline = Date().addingTimeInterval(gracePeriod)
            while Date() < deadline, livenessProbe(state.pid) {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if livenessProbe(state.pid) {
                _ = signaller(state.pid, SIGKILL)
            }
        }
        // Everything but the lock file: removing it would let a process still
        // waiting on the old file and a newcomer creating a fresh one both
        // take "the" lock and both launch.
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where entry != Self.launchLockName {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(entry))
        }
    }

    // MARK: - Reuse / probe

    private func reuseIfHealthy(
        plan: LaunchPlan,
        directory: URL
    ) async throws -> ExternalHarnRuntimeHandle? {
        let recorded = try readState(for: plan.workspaceRoot)
        guard let state = recorded else { return nil }
        guard livenessProbe(state.pid),
              let baseURL = state.baseURL
        else {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent("runtime.json")
            )
            return nil
        }
        if state.privacyProfile != plan.privacyProfile {
            // Do not stop another active run to change the machine ceiling.
            throw ExternalHarnRuntimeError.privacyCeilingMismatch
        }
        let probe = await healthProbe(baseURL, state.apiKey)
        guard probe.ok else {
            // The PID is alive but the server is unhealthy. Reap it so we
            // can launch a clean instance.
            _ = signaller(state.pid, SIGTERM)
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent("runtime.json")
            )
            return nil
        }
        let client = LocalAgentServerClient(
            baseURL: baseURL,
            apiKey: state.apiKey,
            httpClient: httpClientFactory()
        )
        return ExternalHarnRuntimeHandle(state: state, client: client)
    }

    /// An exclusive `flock` on `<directory>/launch.lock`, polled so a held lock
    /// never blocks a cooperative thread. The lock dies with its process.
    private static func acquireLaunchLock(in directory: URL, timeout: TimeInterval) async throws -> Int32 {
        let path = directory.appendingPathComponent(Self.launchLockName).path
        // O_CLOEXEC: a child spawned while the lock is held (git, an LSP) must
        // not inherit the descriptor and keep the lock after this process lets go.
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ExternalHarnRuntimeError.launchFailed("cannot open \(path)") }
        var acquired = false
        defer { if !acquired { close(fd) } }
        let deadline = Date().addingTimeInterval(timeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else {
                throw ExternalHarnRuntimeError.launchFailed("another process held \(path) for \(Int(timeout))s")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        acquired = true
        return fd
    }

    private static let launchLockName = "launch.lock"

    private func waitForReady(
        baseURL: URL,
        apiKey: String?,
        timeout: TimeInterval = 10
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError = "no response"
        while Date() < deadline {
            let probe = await healthProbe(baseURL, apiKey)
            if probe.ok {
                return probe.version ?? "unknown"
            }
            lastError = "health probe returned not-ok"
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        throw ExternalHarnRuntimeError.healthProbeFailed(lastError)
    }

    // MARK: - Port selection

    /// Deterministic port from the workspace hash so reuse across IDE
    /// launches lands on the same value. Range chosen to stay clear of
    /// commonly used ranges and registered ports.
    public static func deterministicPort(for workspaceRoot: String, base: Int = 28_800, span: Int = 1_100) -> Int {
        let hash = workspaceHash(workspaceRoot)
        var accumulator: UInt64 = 1469598103934665603 // FNV-1a 64-bit offset basis
        for byte in hash.utf8 {
            accumulator = (accumulator ^ UInt64(byte)) &* 1099511628211
        }
        return base + Int(accumulator % UInt64(span))
    }

    private func chooseAvailablePort(plan: LaunchPlan, attempts: Int = 16) throws -> Int {
        let start = plan.preferredPort ?? Self.deterministicPort(for: plan.workspaceRoot)
        for offset in 0..<attempts {
            let candidate = start + offset
            if Self.isPortAvailable(host: plan.bindHost, port: candidate) {
                return candidate
            }
        }
        throw ExternalHarnRuntimeError.launchFailed("no free port near \(start) (tried \(attempts))")
    }

    /// Probes whether `host:port` accepts TCP connections. The harn-serve
    /// caller binds, so "available" here means "nothing currently bound".
    public static func isPortAvailable(host: String, port: Int) -> Bool {
        // Glibc declares `SOCK_STREAM` as an `__socket_type` enum, while
        // Darwin exposes it as an Int32. Normalize so both platforms
        // accept the literal.
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #elseif canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        return false
        #endif
        let sock = socket(AF_INET, sockType, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        var reuse: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        var addrCopy = addr
        let bound = withUnsafePointer(to: &addrCopy) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                #if canImport(Darwin)
                return Darwin.bind(sock, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                return Glibc.bind(sock, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                return -1
                #endif
            }
        }
        return bound == 0
    }

    // MARK: - Persistence

    private func persist(state: ExternalHarnRuntimeState, in directory: URL) throws {
        let data = try Self.stateEncoder.encode(state)
        // `.atomic` writes a uniquely named temporary file and renames it into
        // place, so concurrent publishers (two IDE processes) never share a
        // temporary name. A shared `runtime.json.tmp` let one publisher move
        // the other's file away mid-publish (main CI 39308185052).
        try data.write(to: directory.appendingPathComponent("runtime.json"), options: .atomic)
    }

    // MARK: - Defaults

    public static func defaultRuntimeRoot() -> URL {
        URL(fileURLWithPath: BurinPlatformPaths.burinFile("runtime"), isDirectory: true)
    }

    public static func workspaceHash(_ workspaceRoot: String) -> String {
        let normalized = (workspaceRoot as NSString).standardizingPath
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(6).hexEncodedString()
    }

    private static let stateEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }()

    private static let stateDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: - Default launcher + probes

    /// POSIX-portable detached launch. Runs `harn serve api` inside a
    /// subshell that backgrounds the child, redirects all standard streams
    /// to log files / `/dev/null`, and then exits. The child is re-parented
    /// to PID 1, so the IDE process can quit (or crash) without sending
    /// SIGHUP / SIGTERM to the supervised server.
    public static let posixDetachedLauncher: Launcher = { plan, port, logPath in
        try ExternalHarnRuntime.launchDetached(plan: plan, port: port, logPath: logPath)
    }

    /// Public so tests can spy on the wrapped pidfile contents without
    /// duplicating the script.
    public static func launchDetached(
        plan: LaunchPlan,
        port: Int,
        logPath: String
    ) throws -> Int32 {
        let pidFile = (logPath as NSString).deletingLastPathComponent + "/serve.pid"
        do {
            return try DetachedServerLauncher.launch(
                command: detachedCommandArguments(for: plan, port: port).joined(separator: " "),
                pidFile: pidFile,
                logPath: logPath,
                environment: ProcessInfo.processInfo.environment.merging(
                    harnLaunchEnvironment(for: plan),
                    uniquingKeysWith: { _, prepared in prepared }
                )
            )
        } catch DetachedServerLauncher.LaunchError.pidNotCaptured {
            throw ExternalHarnRuntimeError.launchFailed("did not capture child PID from \(pidFile)")
        }
    }

    static func detachedCommandArguments(for plan: LaunchPlan, port: Int) -> [String] {
        var arguments = [
            quote(plan.harnBinaryPath),
            "serve", "api",
            "--bind", "\(plan.bindHost):\(port)"
        ]
        for extra in plan.extraArguments {
            arguments.append(quote(extra))
        }
        arguments.append(quote(plan.pipelinePath))
        return arguments
    }

    /// Env vars we always want the supervised harn process to inherit.
    /// Workspace anchor + state dir come from `HarnVMBridge.runtimeEnvironment`
    /// so the server resolves the same `.harn` paths as the in-process bridge.
    static func harnLaunchEnvironment(for plan: LaunchPlan) -> [String: String] {
        var baseEnvironment = plan.extraEnvironment
        baseEnvironment.removeValue(forKey: "HARN_PROJECT_ROOT")
        var env = HarnVMBridge.runtimeEnvironment(
            projectRoot: plan.workspaceRoot,
            baseEnvironment: baseEnvironment
        )
        // A server outlives the choice between prepared answers and a model.
        env[HarnVMBridge.modelCallsDisabledKey] = baseEnvironment[HarnVMBridge.modelCallsDisabledKey]
        env["HARN_PROJECT_ROOT"] = plan.workspaceRoot
        env["BURIN_HARN_WORKSPACE_ANCHOR"] = plan.workspaceRoot
        env["BURIN_HARN_RUNTIME_MODE"] = "external_serve"
        env[PrivacyProfile.hostBoundaryEnvironmentKey] = plan.privacyProfile.hostBoundaryJSON
        if let key = plan.apiKey, !key.isEmpty {
            env["HARN_SERVE_API_KEY"] = key
        }
        return env
    }

    public static let defaultLivenessProbe: LivenessProbe = { pid in
        // `kill(pid, 0)` returns 0 if the process exists AND is owned by
        // (or signal-permitted to) the caller; ESRCH if dead. Anything else
        // (e.g. EPERM) treats the process as alive so we don't relaunch on
        // top of a still-running daemon owned by another UID.
        kill(pid, 0) == 0 || errno == EPERM
    }

    public static let posixSignaller: Signaller = { pid, signal in
        kill(pid, signal)
    }

    /// Sends nothing and reports failure, for a pid no real probe vouched for.
    static let refusingSignaller: Signaller = { _, _ in -1 }

    public static let defaultHealthProbe: HealthProbe = { baseURL, apiKey in
        var request = URLRequest(
            url: baseURL.appendingPathComponent("health"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 2
        )
        if let key = apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return (false, nil)
            }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let ok = (object?["ok"] as? Bool) ?? true
            let version = object?["version"] as? String
            return (ok, version)
        } catch {
            return (false, nil)
        }
    }

    // MARK: - Shell quoting

    /// Single-quote a string so it survives `/bin/sh -c`. Embedded single
    /// quotes are escaped by closing, escaping, and reopening the quote.
    private static func quote(_ value: String) -> String {
        DetachedServerLauncher.quote(value)
    }
}

/// Runs one body at a time per key, in call order.
actor WorkspaceLaunchGate {
    private var tails: [String: Task<Void, Never>] = [:]

    func serialize<T: Sendable>(_ key: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let current = try enqueue(key, body)
        return try await withTaskCancellationHandler {
            try await current.value
        } onCancel: {
            current.cancel()
        }
    }

    func enqueue<T: Sendable>(_ key: String, _ body: @escaping @Sendable () async throws -> T) throws -> Task<T, Error> {
        try Task.checkCancellation()
        let previous = tails[key]
        let current = Task<T, Error> {
            _ = await previous?.value
            try Task.checkCancellation()
            return try await body()
        }
        tails[key] = Task { _ = try? await current.value }
        return current
    }
}
