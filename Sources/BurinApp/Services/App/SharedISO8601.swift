//
//  SharedISO8601.swift
//  BurinApp
//
//  Shared, thread-safe ISO 8601 date formatting.
//
//  `ISO8601DateFormatter` is comparatively expensive to allocate, yet the app
//  constructed a fresh one at dozens of call sites (and as several `static let`
//  formatters that the Swift 6 language mode rejects as non-`Sendable` global
//  state). This holds two reused instances — one with fractional seconds, one
//  without — behind a `MutexBox`, giving a genuinely `Sendable`
//  (compiler-checked) facade with no per-call allocation and no `@unchecked`.
//

import Foundation
import BurinCore

/// Process-wide ISO 8601 parsing/formatting. Prefer these over allocating a
/// fresh `ISO8601DateFormatter` per call.
enum SharedISO8601 {
    private static let plain = MutexBox(initialState: ISO8601DateFormatter())

    private static let fractional: MutexBox<ISO8601DateFormatter> = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return MutexBox(initialState: formatter)
    }()

    /// Formats `date` as an internet date-time string (no fractional seconds).
    static func string(from date: Date) -> String {
        plain.withLock { $0.string(from: date) }
    }

    /// Formats `date` with fractional seconds.
    static func stringWithFractionalSeconds(from date: Date) -> String {
        fractional.withLock { $0.string(from: date) }
    }

    /// Parses an ISO 8601 timestamp, accepting both fractional-second and
    /// plain internet date-time forms. Returns nil if neither parses.
    static func date(from string: String) -> Date? {
        if let parsed = fractional.withLock({ $0.date(from: string) }) {
            return parsed
        }
        return plain.withLock { $0.date(from: string) }
    }
}
