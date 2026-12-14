//
//  CrashReporter.swift
//  BurinCore
//
//  Cross-platform crash reporting facade. Modelled on the same pattern as
//  `BurinLogger` and `CredentialService`: a public protocol defines the
//  contract, the `CrashReporting` namespace holds the process-wide
//  installed reporter, and a per-platform default backend
//  (`LocalCrashReporter`) writes structured JSON events to disk.
//
//  Call sites always go through `CrashReporting.shared.report(event:)`;
//  when reporting is disabled the shared instance is a no-op so call sites
//  pay only for the dispatch.
//
//  Consent model: the reporter is OFF by default. The IDE flips it on
//  via Settings (`burin_crashReportingEnabled` UserDefaults key); CLI /
//  TUI / server processes flip it on via `BURIN_CRASH_REPORTING=1`.
//  See `CrashConsent` for the shared resolver.
//

import Foundation

private let crashReporterLogger = BurinLogger(
    subsystem: "com.burin.code",
    category: "CrashReporter"
)

/// Implemented by every reporter backend. `report` must be safe to call
/// from any thread. `install` registers process-wide handlers (uncaught
/// exception, fatal signals) — calling it more than once must be a no-op.
public protocol CrashReporter: AnyObject, Sendable {
    var isEnabled: Bool { get }
    /// Short identifier of the host process. Used as the `host` field of
    /// emitted events when the call site has not supplied one.
    var host: String { get }
    func install()
    func report(_ event: CrashEvent)
}

/// Disabled reporter used whenever consent has not been granted. All
/// methods are no-ops so call sites do not need their own gating.
public final class NoOpCrashReporter: CrashReporter, @unchecked Sendable {
    public init() {}
    public var isEnabled: Bool { false }
    public var host: String { "" }
    public func install() {}
    public func report(_ event: CrashEvent) {}
}

/// Process-wide accessor for the currently-installed reporter. Defaults
/// to `NoOpCrashReporter` so any code path that imports `BurinCore` can
/// call `CrashReporting.shared.report(...)` even before bootstrap.
public enum CrashReporting {

    private static let lock = NSLock()
    private nonisolated(unsafe) static var current: CrashReporter = NoOpCrashReporter()

    /// The currently-installed reporter. Thread-safe.
    public static var shared: CrashReporter {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Replace the active reporter. Pass `NoOpCrashReporter()` to disable.
    /// Tests use this to inject a fake. The `install()` method on the new
    /// reporter is **not** called automatically — callers should invoke
    /// `bootstrap(...)` for the standard wiring.
    public static func register(_ reporter: CrashReporter) {
        lock.lock()
        current = reporter
        lock.unlock()
    }

    /// Convenience entry point used by app/CLI launch code. Resolves
    /// consent, installs the local reporter when enabled, registers it
    /// as the shared instance, and returns it for further configuration.
    ///
    /// Parameters:
    /// - host: short identifier for the process ("BurinApp", "burin-eval",
    ///   etc.). Embedded in every emitted `CrashEvent`.
    /// - appVersion: optional human-readable version string. The IDE
    ///   passes its CFBundleShortVersionString; the CLI passes its
    ///   hard-coded `0.1.0`.
    /// - consentOverride: when non-nil, bypasses the env var / defaults
    ///   resolver. Tests use this; production calls leave it nil.
    @discardableResult
    public static func bootstrap(
        host: String,
        appVersion: String? = nil,
        consentOverride: Bool? = nil
    ) -> CrashReporter {
        let consent = consentOverride ?? CrashConsent.resolve()
        let reporter: CrashReporter
        if consent {
            let local = LocalCrashReporter(host: host, appVersion: appVersion)
            local.install()
            reporter = local
            crashReporterLogger.info("Crash reporting enabled for host=\(host) version=\(appVersion ?? "unknown")")
        } else {
            reporter = NoOpCrashReporter()
            crashReporterLogger.debug("Crash reporting disabled (no consent)")
        }
        register(reporter)
        return reporter
    }
}

// MARK: - Convenience constructors used by call sites

extension CrashEvent {

    /// Build a structured event for an `AgentPipelineRunner` failure.
    /// The shared reporter is then expected to forward it via
    /// `CrashReporting.shared.report(event)`.
    public static func pipelineFailure(
        host: String,
        message: String,
        sessionID: String? = nil,
        pipelinePath: String? = nil,
        modelID: String? = nil,
        provider: String? = nil,
        projectRoot: String? = nil,
        phase: String? = nil,
        exitCode: Int32? = nil,
        detail: String? = nil
    ) -> CrashEvent {
        var ctx: [String: String] = [:]
        if let pipelinePath { ctx["pipeline_path"] = pipelinePath }
        if let modelID { ctx["model_id"] = modelID }
        if let provider { ctx["provider"] = provider }
        if let projectRoot { ctx["project_root"] = projectRoot }
        if let phase { ctx["phase"] = phase }
        if let exitCode { ctx["exit_code"] = String(exitCode) }
        return CrashEvent(
            kind: .pipelineFailure,
            host: host,
            message: message,
            detail: detail,
            sessionID: sessionID,
            context: ctx,
            backtrace: nil
        )
    }
}
