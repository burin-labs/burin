//
//  BurinLogger.swift
//  BurinCore
//
//  Cross-platform logging wrapper used throughout BurinCore.
//
//  On Apple platforms this is a thin shell around os.Logger so Console.app,
//  OSLogStore, and the unified logging infrastructure work unchanged. On
//  Linux (and eventually Windows) it forwards to swift-log
//  (apple/swift-log), the SSWG-blessed portable logging façade, which by
//  default renders to stderr via StreamLogHandler.
//
//  The type intentionally mirrors os.Logger's (subsystem:category:) init
//  shape so call sites look identical across platforms. Message parameters
//  are plain Strings. Call sites decide what is safe to log before building
//  the message; this wrapper keeps interpolation portable across os.Logger
//  and swift-log.
//
//  The type also supports a process-wide sink registration so UI shells
//  (e.g. BurinApp's Output tab) can tee the log stream without touching
//  every call site.
//

import Foundation

#if canImport(os)
import os
#else
import Logging
#endif

public enum BurinLogLevel: String, Sendable {
    case debug, info, warning, error
}

/// A fan-out sink that receives every log record routed through
/// `BurinLogger` after it hits the OS logger. Callers register with
/// `BurinLogger.registerSink(_:)` and retain the returned token —
/// dropping it (or calling `unregister()`) removes the sink.
public final class BurinLogSinkToken: @unchecked Sendable {
    fileprivate let id: UUID
    public init(id: UUID = UUID()) { self.id = id }
    deinit { BurinLogger.unregisterSink(id: id) }

    public func unregister() {
        BurinLogger.unregisterSink(id: id)
    }
}

public struct BurinLogger: Sendable {

    // MARK: - Sink registry (cross-platform)

    private static let sinksLock = NSLock()
    private nonisolated(unsafe) static var sinks: [UUID: @Sendable (
        _ subsystem: String,
        _ category: String,
        _ level: BurinLogLevel,
        _ message: String
    ) -> Void] = [:]

    @discardableResult
    public static func registerSink(
        _ handler: @escaping @Sendable (
            _ subsystem: String,
            _ category: String,
            _ level: BurinLogLevel,
            _ message: String
        ) -> Void
    ) -> BurinLogSinkToken {
        let token = BurinLogSinkToken()
        sinksLock.lock()
        sinks[token.id] = handler
        sinksLock.unlock()
        return token
    }

    /// Whether a log record is meant for the person using the product, rather
    /// than only for the system log.
    ///
    /// One owner, beside the loggers themselves, because the answer is a
    /// membership decision and not a property of how a category is spelled. The
    /// IDE used to ask this question with a substring test over four words, so
    /// `permissions` -- a category whose whole purpose is telling someone their
    /// configuration names a level that does not exist -- was dropped before it
    /// reached the Output tab. The notice was written, logged, and never read.
    ///
    /// A category absent from this list is silent. That is a decision to make
    /// here, where the list is, rather than a coincidence of spelling.
    public static func reachesTheUser(subsystem: String, category: String) -> Bool {
        let name = "\(subsystem).\(category)".lowercased()
        return userFacingTerms.contains { name.contains($0) }
    }

    /// The terms [`reachesTheUser`] matches. Kept as data so adding a category
    /// is one line here rather than an edit inside a boolean expression in the
    /// app.
    private static let userFacingTerms = [
        "harn",
        "agent",
        "pipeline",
        "bridge",
        "permissions"
    ]

    internal static func unregisterSink(id: UUID) {
        sinksLock.lock()
        sinks.removeValue(forKey: id)
        sinksLock.unlock()
    }

    private static func fanOut(
        subsystem: String,
        category: String,
        level: BurinLogLevel,
        message: String
    ) {
        sinksLock.lock()
        let handlers = Array(sinks.values)
        sinksLock.unlock()
        for handler in handlers {
            handler(subsystem, category, level, message)
        }
    }

    private let subsystem: String
    private let category: String

    #if canImport(os)

    // ── Apple backend ────────────────────────────────────────────────────

    private let underlying: os.Logger

    public init(subsystem: String, category: String) {
        self.subsystem = subsystem
        self.category = category
        self.underlying = os.Logger(subsystem: subsystem, category: category)
    }

    public func debug(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.debug("\(msg, privacy: .public)")
        Self.fanOut(subsystem: subsystem, category: category, level: .debug, message: msg)
    }

    public func info(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.info("\(msg, privacy: .public)")
        Self.fanOut(subsystem: subsystem, category: category, level: .info, message: msg)
    }

    public func warning(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.warning("\(msg, privacy: .public)")
        Self.fanOut(subsystem: subsystem, category: category, level: .warning, message: msg)
    }

    public func error(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.error("\(msg, privacy: .public)")
        Self.fanOut(subsystem: subsystem, category: category, level: .error, message: msg)
    }

    #else

    // ── Linux / Windows backend (swift-log) ──────────────────────────────

    private let underlying: Logging.Logger

    public init(subsystem: String, category: String) {
        self.subsystem = subsystem
        self.category = category
        self.underlying = Logging.Logger(label: "\(subsystem).\(category)")
    }

    public func debug(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.debug("\(msg)")
        Self.fanOut(subsystem: subsystem, category: category, level: .debug, message: msg)
    }

    public func info(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.info("\(msg)")
        Self.fanOut(subsystem: subsystem, category: category, level: .info, message: msg)
    }

    public func warning(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.warning("\(msg)")
        Self.fanOut(subsystem: subsystem, category: category, level: .warning, message: msg)
    }

    public func error(_ message: @autoclosure () -> String) {
        let msg = message()
        underlying.error("\(msg)")
        Self.fanOut(subsystem: subsystem, category: category, level: .error, message: msg)
    }

    #endif
}
