//
//  CrashEvent.swift
//  BurinCore
//
//  Structured telemetry event captured by the crash reporter. Serialised
//  as JSON to disk (and optionally POSTed to a remote endpoint) so that a
//  later session — or the user when they file an issue — can inspect what
//  went wrong with full context (host, app version, OS, session id,
//  pipeline phase, model, etc.).
//
//  This file lives in BurinCore (cross-platform) on purpose: the same
//  event shape is shared by the IDE (`BurinApp`), the eval harness, and
//  headless runtime surfaces.
//

import Foundation

/// What kind of failure produced this event.
public enum CrashEventKind: String, Codable, Sendable {
    /// A non-fatal failure inside the agent pipeline (`AgentPipelineRunner`
    /// caught an error from the Harn VM bridge or returned a non-zero
    /// exit). Recorded so production agent failures are reviewable.
    case pipelineFailure = "pipeline_failure"

    /// An uncaught Objective-C / Swift exception that would otherwise
    /// terminate the process unnoticed (Apple platforms only — installed
    /// via `NSSetUncaughtExceptionHandler`).
    case uncaughtException = "uncaught_exception"

    /// A fatal POSIX signal: SIGSEGV / SIGBUS / SIGILL / SIGABRT / SIGFPE.
    /// Captured by a signal handler that writes a minimal marker before
    /// re-raising the signal under the default disposition.
    case fatalSignal = "fatal_signal"
}

/// One captured failure. `Codable` so it can be written to disk and
/// uploaded to a remote endpoint with no extra serialisation glue.
public struct CrashEvent: Codable, Sendable, Equatable {

    /// Stable schema version. Bump when adding/removing required fields
    /// so a remote consumer can route old events through migrations.
    public static let schemaVersion: Int = 1

    public let schema: Int
    public let id: String
    public let timestamp: Date
    public let kind: CrashEventKind
    public let host: String
    public let appVersion: String?
    public let osName: String
    public let osVersion: String
    public let architecture: String
    public let message: String
    public let detail: String?
    public let sessionID: String?
    public let context: [String: String]
    public let backtrace: [String]?

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        kind: CrashEventKind,
        host: String,
        appVersion: String? = nil,
        osName: String = CrashEvent.currentOSName,
        osVersion: String = CrashEvent.currentOSVersion,
        architecture: String = CrashEvent.currentArchitecture,
        message: String,
        detail: String? = nil,
        sessionID: String? = nil,
        context: [String: String] = [:],
        backtrace: [String]? = nil
    ) {
        self.schema = CrashEvent.schemaVersion
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.host = host
        self.appVersion = appVersion
        self.osName = osName
        self.osVersion = osVersion
        self.architecture = architecture
        self.message = message
        self.detail = detail
        self.sessionID = sessionID
        self.context = context
        self.backtrace = backtrace
    }

    // MARK: - Environment helpers

    public static var currentOSName: String {
        #if os(macOS)
        return "macOS"
        #elseif os(Linux)
        return "Linux"
        #elseif os(Windows)
        return "Windows"
        #else
        return "Unknown"
        #endif
    }

    public static var currentOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #elseif arch(i386)
        return "i386"
        #elseif arch(arm)
        return "arm"
        #else
        return "unknown"
        #endif
    }
}
