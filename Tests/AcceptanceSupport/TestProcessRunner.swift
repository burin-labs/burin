import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum TestProcessError: Error, CustomStringConvertible {
    case launchFailed(String)
    case timedOut(TimeInterval)

    public var description: String {
        switch self {
        case .launchFailed(let message):
            return "process failed to launch: \(message)"
        case .timedOut(let timeout):
            return "process did not exit within \(Int(timeout))s"
        }
    }
}

public struct TestProcessResult {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let terminationReason: Process.TerminationReason

    public var combinedOutput: String {
        stdout + stderr
    }
}

public struct ProcessRunConfig {
    public var executableURL: URL
    public var arguments: [String]
    public var currentDirectoryURL: URL?
    public var environment: [String: String]?
    public var timeout: TimeInterval
    public var killGrace: TimeInterval

    public init(
        executableURL: URL,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval = TestProcessRunner.semanticSubprocessTimeout,
        killGrace: TimeInterval = 5
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.currentDirectoryURL = currentDirectoryURL
        self.environment = environment
        self.timeout = timeout
        self.killGrace = killGrace
    }
}

public enum TestProcessRunner {
    /// Operational hang backstop for subprocess-backed semantic tests.
    ///
    /// This is deliberately generous enough for a cold Harn startup under
    /// the CI suite's bounded parallel load. Individual latency tests must
    /// pass an explicit, claim-specific limit instead of tightening this
    /// shared completion policy.
    public static let semanticSubprocessTimeout: TimeInterval = 120

    public static func run(
        executableURL: URL,
        arguments: [String] = [],
        currentDirectoryURL: URL? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval = semanticSubprocessTimeout,
        killGrace: TimeInterval = 5
    ) throws -> TestProcessResult {
        let config = ProcessRunConfig(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: currentDirectoryURL,
            environment: environment,
            timeout: timeout,
            killGrace: killGrace
        )
        return try run(config: config)
    }

    public static func run(config: ProcessRunConfig) throws -> TestProcessResult {
        #if os(Linux)
        return try runWithPOSIXProcess(config: config)
        #else
        return try runWithFoundationProcess(config: config)
        #endif
    }

    #if os(Linux) || os(macOS)
    private static func runWithPOSIXProcess(config: ProcessRunConfig) throws -> TestProcessResult {
        let outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-test-process-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDirectory) }

        let stdoutURL = outputDirectory.appendingPathComponent("stdout.log")
        let stderrURL = outputDirectory.appendingPathComponent("stderr.log")
        let pid = try spawn(config, stdoutURL: stdoutURL, stderrURL: stderrURL)
        let status = waitForPOSIXProcess(pid, timeout: config.timeout, killGrace: config.killGrace)
        guard let status else {
            throw TestProcessError.timedOut(config.timeout)
        }

        let stdout = try String(contentsOf: stdoutURL, encoding: .utf8)
        let stderr = try String(contentsOf: stderrURL, encoding: .utf8)
        let reason: Process.TerminationReason = wasSignaled(status) ? .uncaughtSignal : .exit
        let exitCode = wasSignaled(status) ? signalCode(status) : statusCode(status)
        return TestProcessResult(
            exitCode: exitCode,
            stdout: stdout,
            stderr: stderr,
            terminationReason: reason
        )
    }

    static func spawn(_ config: ProcessRunConfig, stdoutURL: URL, stderrURL: URL) throws -> pid_t {
        #if os(macOS)
        var actions: posix_spawn_file_actions_t?
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        let actionStatus = posix_spawn_file_actions_init(&actions)
        guard actionStatus == 0 else {
            throw TestProcessError.launchFailed(
                "posix_spawn_file_actions_init failed: \(posixErrorMessage(actionStatus))"
            )
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        try configurePOSIXFileActions(
            &actions,
            cwd: config.currentDirectoryURL.map { strdup($0.path) } ?? nil,
            stdoutURL: stdoutURL,
            stderrURL: stderrURL
        )

        var argv = makeCStringArray([config.executableURL.path] + config.arguments)
        defer { freeCStringArray(argv) }
        let env = config.environment ?? ProcessInfo.processInfo.environment
        var envp = makeCStringArray(env.map { "\($0.key)=\($0.value)" })
        defer { freeCStringArray(envp) }

        var pid: pid_t = 0
        let spawnStatus = argv.withUnsafeMutableBufferPointer { argvBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(
                    &pid,
                    argvBuffer[0]!,
                    &actions,
                    nil,
                    argvBuffer.baseAddress!,
                    envBuffer.baseAddress!
                )
            }
        }
        guard spawnStatus == 0 else {
            throw TestProcessError.launchFailed("posix_spawn failed: \(posixErrorMessage(spawnStatus))")
        }

        return pid
    }

    #if os(macOS)
    private typealias FileActions = posix_spawn_file_actions_t?
    #else
    private typealias FileActions = posix_spawn_file_actions_t
    #endif

    private static func configurePOSIXFileActions(
        _ actions: inout FileActions,
        cwd: UnsafeMutablePointer<CChar>?,
        stdoutURL: URL,
        stderrURL: URL
    ) throws {
        defer { if let cwd { free(cwd) } }

        if let cwd {
            #if os(macOS)
            guard #available(macOS 26.0, *) else {
                throw TestProcessError.launchFailed("Changing directories needs macOS 26")
            }
            let status = posix_spawn_file_actions_addchdir(&actions, cwd)
            #else
            let status = posix_spawn_file_actions_addchdir_np(&actions, cwd)
            #endif
            guard status == 0 else {
                throw TestProcessError.launchFailed("Could not set the working directory: \(posixErrorMessage(status))")
            }
        }

        let captureMode = mode_t(S_IRUSR | S_IWUSR)
        var status = posix_spawn_file_actions_addopen(
            &actions,
            STDOUT_FILENO,
            stdoutURL.path,
            O_WRONLY | O_CREAT | O_TRUNC,
            captureMode
        )
        guard status == 0 else {
            throw TestProcessError.launchFailed(
                "posix_spawn_file_actions_addopen stdout failed: \(posixErrorMessage(status))"
            )
        }
        status = posix_spawn_file_actions_addopen(
            &actions,
            STDERR_FILENO,
            stderrURL.path,
            O_WRONLY | O_CREAT | O_TRUNC,
            captureMode
        )
        guard status == 0 else {
            throw TestProcessError.launchFailed(
                "posix_spawn_file_actions_addopen stderr failed: \(posixErrorMessage(status))"
            )
        }
    }

    static func waitForPOSIXProcess(
        _ pid: pid_t,
        timeout: TimeInterval,
        killGrace: TimeInterval
    ) -> Int32? {
        for (signal, duration) in [(nil, timeout), (SIGTERM, killGrace), (SIGKILL, killGrace)] {
            if let signal { _ = kill(pid, signal) }
            let deadline = Date().addingTimeInterval(duration)
            while true {
                switch poll(pid) {
                case .exited(let status): return status
                case .lost: return nil
                case .running: break
                }
                guard Date() < deadline else { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        return nil
    }

    enum ChildState {
        case running, exited(Int32), lost
    }

    static func poll(_ pid: pid_t) -> ChildState {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return .exited(status) }
            if result == 0 { return .running }
            if errno != EINTR { return .lost }
        }
    }

    private static func statusCode(_ status: Int32) -> Int32 {
        (status >> 8) & 0xff
    }

    private static func signalCode(_ status: Int32) -> Int32 {
        status & 0x7f
    }

    private static func posixErrorMessage(_ errorCode: Int32) -> String {
        String(cString: strerror(errorCode))
    }

    private static func wasSignaled(_ status: Int32) -> Bool {
        let signal = status & 0x7f
        return signal != 0 && signal != 0x7f
    }

    private static func makeCStringArray(_ values: [String]) -> [UnsafeMutablePointer<CChar>?] {
        values.map { strdup($0) } + [nil]
    }

    private static func freeCStringArray(_ values: [UnsafeMutablePointer<CChar>?]) {
        for value in values {
            if let value {
                free(value)
            }
        }
    }
    #endif

    private static func runWithFoundationProcess(config: ProcessRunConfig) throws -> TestProcessResult {
        let executableURL = config.executableURL
        let arguments = config.arguments
        let currentDirectoryURL = config.currentDirectoryURL
        let environment = config.environment
        let timeout = config.timeout
        let killGrace = config.killGrace
        let outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-test-process-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outputDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: outputDirectory) }

        let stdoutURL = outputDirectory.appendingPathComponent("stdout.log")
        let stderrURL = outputDirectory.appendingPathComponent("stderr.log")
        _ = FileManager.default.createFile(atPath: stdoutURL.path, contents: nil)
        _ = FileManager.default.createFile(atPath: stderrURL.path, contents: nil)

        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdoutHandle.close()
            try? stderrHandle.close()
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        process.environment = environment ?? ProcessInfo.processInfo.environment
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle

        do {
            try process.run()
        } catch {
            throw TestProcessError.launchFailed(error.localizedDescription)
        }

        try? stdoutHandle.close()
        try? stderrHandle.close()

        let timedOut = waitForExit(process, timeout: timeout, killGrace: killGrace)
        if timedOut {
            throw TestProcessError.timedOut(timeout)
        }

        let stdout = try String(contentsOf: stdoutURL, encoding: .utf8)
        let stderr = try String(contentsOf: stderrURL, encoding: .utf8)
        return TestProcessResult(
            exitCode: process.terminationStatus,
            stdout: stdout,
            stderr: stderr,
            terminationReason: process.terminationReason
        )
    }

    @discardableResult
    private static func waitForExit(
        _ process: Process,
        timeout: TimeInterval,
        killGrace: TimeInterval = 5
    ) -> Bool {
        let termDeadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < termDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard process.isRunning else { return false }

        process.terminate()
        let killDeadline = Date().addingTimeInterval(killGrace)
        while process.isRunning && Date() < killDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            terminateForcibly(process)
        }
        while process.isRunning {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return true
    }

    private static func terminateForcibly(_ process: Process) {
        #if os(Windows)
        process.terminate()
        #else
        _ = kill(process.processIdentifier, SIGKILL)
        #endif
    }
}
