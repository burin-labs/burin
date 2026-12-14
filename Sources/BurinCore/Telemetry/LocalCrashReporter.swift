//
//  LocalCrashReporter.swift
//  BurinCore
//
//  Default crash reporter backend. Persists each `CrashEvent` as a
//  pretty-printed JSON file under the user's per-OS log directory:
//
//    macOS  -> ~/Library/Logs/Burin/crashes/
//    Linux  -> $XDG_STATE_HOME/burin/crashes/
//             (fallback: ~/.local/state/burin/crashes/)
//    Windows -> %LOCALAPPDATA%/Burin/crashes/
//             (fallback: ~/.burin/crashes/)
//
//  Files are named "<rfc3339>-<short-uuid>.json" so a directory listing
//  is naturally chronological. The directory is intentionally
//  user-discoverable: when filing an issue against burin-code, users can
//  attach the contents directly. There is no automatic remote upload in
//  this revision; that is a separate plumbing problem behind the same
//  `CrashReporter` interface.
//
//  Threading: `report(_:)` is callable from any thread. Writes are
//  serialised onto a background dispatch queue so call sites stay
//  non-blocking.
//
//  Apple uncaught-exception hook: `install()` registers
//  `NSSetUncaughtExceptionHandler` so any unhandled NSException becomes
//  a `.uncaughtException` event before the process unwinds. Fatal POSIX
//  signals (SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE) are intentionally
//  NOT trapped here — Apple's CrashReporter at
//  `~/Library/Logs/DiagnosticReports/` is the source of truth for those
//  on macOS, and trapping them safely from Swift requires async-signal-
//  safe gymnastics that exceed the "lightweight" scope of issue #59.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

private let localCrashLogger = BurinLogger(
    subsystem: "com.burin.code",
    category: "LocalCrashReporter"
)

public final class LocalCrashReporter: CrashReporter, @unchecked Sendable {

    public let host: String
    public let appVersion: String?
    public let crashesDirectory: URL

    private let writeQueue: DispatchQueue
    private let fileManager: FileManager
    private let installLock = NSLock()
    private var didInstall = false

    /// Designated initialiser. Tests pass an isolated `crashesDirectory`
    /// so they do not pollute the user's real log folder.
    public init(
        host: String,
        appVersion: String? = nil,
        crashesDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.host = host
        self.appVersion = appVersion
        self.fileManager = fileManager
        self.crashesDirectory = crashesDirectory ?? Self.defaultCrashesDirectory()
        self.writeQueue = DispatchQueue(
            label: "com.burin.code.LocalCrashReporter.write",
            qos: .utility
        )
    }

    public var isEnabled: Bool { true }

    public func install() {
        installLock.lock()
        defer { installLock.unlock() }
        guard !didInstall else { return }
        didInstall = true

        ensureDirectoryExists()

        #if canImport(Darwin)
        Self.installUncaughtExceptionHandler(host: host, appVersion: appVersion, reporter: self)
        #endif
    }

    public func report(_ event: CrashEvent) {
        // Capture file URL synchronously so the path is deterministic
        // even if the queue is backed up.
        let url = filename(for: event)
        writeQueue.async { [weak self] in
            self?.persist(event, to: url)
        }
    }

    /// Blocks until all reports submitted before this call have reached
    /// the serial write queue. Useful for tests and graceful shutdown paths
    /// that need durable local crash records before the process exits.
    @discardableResult
    public func flush(timeout: TimeInterval = 5.0) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        writeQueue.async {
            semaphore.signal()
        }
        let deadline = DispatchTime.now() + .milliseconds(max(1, Int(timeout * 1_000)))
        return semaphore.wait(timeout: deadline) == .success
    }

    /// Synchronous variant used by tests and by code paths that must
    /// flush before the process exits (uncaught exception handler).
    public func reportSync(_ event: CrashEvent) {
        let url = filename(for: event)
        persist(event, to: url)
    }

    // MARK: - Private

    private func filename(for event: CrashEvent) -> URL {
        let timestamp = Self.filenameDateFormatter.string(from: event.timestamp)
        let shortID = event.id.prefix(8)
        let name = "\(timestamp)-\(shortID).json"
        return crashesDirectory.appendingPathComponent(name)
    }

    private func persist(_ event: CrashEvent, to url: URL) {
        ensureDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(event)
            try data.write(to: url, options: [.atomic])
            applySecurePermissions(url: url)
        } catch {
            localCrashLogger.error(
                "Failed to write crash event to \(url.path): \(error.localizedDescription)"
            )
        }
    }

    private func ensureDirectoryExists() {
        if !fileManager.fileExists(atPath: crashesDirectory.path) {
            do {
                try fileManager.createDirectory(
                    at: crashesDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                localCrashLogger.error(
                    "Failed to create crashes directory \(self.crashesDirectory.path): \(error.localizedDescription)"
                )
            }
        }
    }

    private func applySecurePermissions(url: URL) {
        do {
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            // Best-effort: Windows has no POSIX bits. Don't spam the log.
        }
    }

    // MARK: - Per-OS path resolution

    public static func defaultCrashesDirectory() -> URL {
        #if os(macOS)
        let home = URL(fileURLWithPath: BurinPlatformPaths.homeDirectory)
        return home
            .appendingPathComponent("Library/Logs/Burin/crashes", isDirectory: true)
        #elseif os(Windows)
        let env = ProcessInfo.processInfo.environment
        if let local = env["LOCALAPPDATA"], !local.isEmpty {
            return URL(fileURLWithPath: local, isDirectory: true)
                .appendingPathComponent("Burin/crashes", isDirectory: true)
        }
        let burin = URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true)
        return burin.appendingPathComponent("crashes", isDirectory: true)
        #else
        // Linux / generic POSIX: follow XDG Base Directory spec for state.
        let env = ProcessInfo.processInfo.environment
        let stateBase: URL
        if let xdg = env["XDG_STATE_HOME"], !xdg.isEmpty {
            stateBase = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            let home = URL(fileURLWithPath: BurinPlatformPaths.homeDirectory, isDirectory: true)
            stateBase = home.appendingPathComponent(".local/state", isDirectory: true)
        }
        return stateBase.appendingPathComponent("burin/crashes", isDirectory: true)
        #endif
    }

    private static let filenameDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    // MARK: - Apple uncaught exception hook
    //
    // `NSSetUncaughtExceptionHandler` installs a single C function
    // pointer. The handler runs on the offending thread before the
    // process unwinds, so file writes must be synchronous — async work
    // would be lost. We stash the active reporter in a process-global
    // weak box so the C handler can find it without capturing context.

    #if canImport(Darwin)

    private static let activeReporterLock = NSLock()
    private nonisolated(unsafe) static var activeReporter: LocalCrashReporter?
    private nonisolated(unsafe) static var activeHost: String = ""
    private nonisolated(unsafe) static var activeAppVersion: String?

    private static func installUncaughtExceptionHandler(
        host: String,
        appVersion: String?,
        reporter: LocalCrashReporter
    ) {
        activeReporterLock.lock()
        activeReporter = reporter
        activeHost = host
        activeAppVersion = appVersion
        activeReporterLock.unlock()

        NSSetUncaughtExceptionHandler { exception in
            LocalCrashReporter.activeReporterLock.lock()
            let reporter = LocalCrashReporter.activeReporter
            let host = LocalCrashReporter.activeHost
            let version = LocalCrashReporter.activeAppVersion
            LocalCrashReporter.activeReporterLock.unlock()
            guard let reporter else { return }
            let event = CrashEvent(
                kind: .uncaughtException,
                host: host,
                appVersion: version,
                message: exception.reason ?? exception.name.rawValue,
                detail: "\(exception.name.rawValue): \(exception.userInfo ?? [:])",
                context: ["exception_name": exception.name.rawValue],
                backtrace: exception.callStackSymbols
            )
            reporter.reportSync(event)
        }
    }

    #endif
}
