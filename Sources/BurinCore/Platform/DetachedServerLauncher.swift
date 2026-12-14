//
//  DetachedServerLauncher.swift
//  BurinCore
//
//  One owner for starting a server that outlives the IDE: `harn serve api`
//  and the backend dev server. The server is re-parented to init so an IDE
//  quit or crash does not stop it.
//
//  A test process must not leave such a server behind. Teardown blocks do not
//  run when a test run is cancelled, times out or crashes, and an orphaned
//  `harn serve api` from one CI job ran for three days on an owned Mac. When
//  this process is a test (or a caller names an owner), a watchdog next to
//  the server stops it once the owner exits.
//

import Foundation
import LSPClient

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum DetachedServerLauncher {
    /// Names the process whose exit stops every server this process starts.
    /// A test that spawns child processes forwards it so their servers stay
    /// bound to the outer test, not to each short-lived child.
    public static let ownerEnvironmentKey = "BURIN_SERVER_OWNER_PID"

    public enum LaunchError: Error, LocalizedError {
        case pidNotCaptured(String)

        public var errorDescription: String? {
            switch self {
            case .pidNotCaptured(let pidFile): return "did not capture server PID from \(pidFile)"
            }
        }
    }

    /// The owner for servers started by this process: an explicit owner, or
    /// this process when it is running tests; nil for the shipping IDE.
    public static func ownerPID(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isRunningTests: Bool = DetachedServerLauncher.isRunningTests
    ) -> Int32? {
        if let raw = environment[ownerEnvironmentKey], let pid = Int32(raw), pid > 0 { return pid }
        return isRunningTests ? getpid() : nil
    }

    public static var isRunningTests: Bool {
        NSClassFromString("XCTestCase") != nil || NSClassFromString("XCTest.XCTestCase") != nil
    }

    /// The `sh` script that backgrounds `command`, records its PID, and, with
    /// an owner, waits beside it and stops it once the owner exits.
    public static func script(command: String, pidFile: String, logPath: String, owner: Int32?) -> String {
        guard let owner else {
            return "( \(command) & echo $! > \(quote(pidFile)) ) </dev/null >>\(quote(logPath)) 2>&1 &"
        }
        // Signal only a server still alive: once this shell reaps it, its PID is free for reuse.
        let watchdog = "while kill -0 \(owner) 2>/dev/null && kill -0 $server 2>/dev/null; do sleep 1; done; "
            + "if kill -0 $server 2>/dev/null; then kill -TERM $server; sleep 5; "
            + "kill -0 $server 2>/dev/null && kill -KILL $server; fi"
        return "( \(command) & server=$!; echo $server > \(quote(pidFile)); \(watchdog) ) </dev/null >>\(quote(logPath)) 2>&1 &"
    }

    /// Run `script` through `shell` and return the server PID it records.
    public static func launch(
        command: String,
        pidFile: String,
        logPath: String,
        shell: String = "/bin/sh",
        shellArguments: [String] = ["-c"],
        environment: [String: String]? = nil,
        owner: Int32? = DetachedServerLauncher.ownerPID()
    ) throws -> Int32 {
        try? FileManager.default.removeItem(atPath: pidFile)
        try runLaunchShell(shell, arguments: shellArguments + [
            script(command: command, pidFile: pidFile, logPath: logPath, owner: owner)
        ], environment: environment ?? ProcessInfo.processInfo.environment)

        // The wrapper can outlive this call while it watches the owner. Its PID
        // file is the startup handshake; waiting for the wrapper can block until
        // the owner exits, especially on Linux.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let raw = try? String(contentsOfFile: pidFile, encoding: .utf8),
               let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw LaunchError.pidNotCaptured(pidFile)
    }

    private static func runLaunchShell(_ shell: String, arguments: [String], environment: [String: String]) throws {
        #if canImport(Darwin) || canImport(Glibc)
        // Foundation's Linux Process observes a lifecycle socket inherited by
        // the background watchdog. Wait for the launch shell's PID directly.
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        var result = posix_spawn_file_actions_init(&actions)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        result = posix_spawnattr_init(&attributes)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        defer { posix_spawnattr_destroy(&attributes) }
        result = posix_spawnattr_setpgroup(&attributes, 0)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        var flags = Int16(POSIX_SPAWN_SETPGROUP)
        #if canImport(Darwin)
        flags |= Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        #endif
        result = posix_spawnattr_setflags(&attributes, flags)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            result = posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0)
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        }
        #if os(Linux)
        result = posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        #endif
        var argv = ([shell] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        var pid: pid_t = 0
        result = posix_spawn(&pid, shell, &actions, &attributes, &argv, &envp)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try ChildProcessLaunch.launch(process)
        process.waitUntilExit()
        #endif
    }

    /// Single-quote a string so it survives `sh -c`.
    public static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
