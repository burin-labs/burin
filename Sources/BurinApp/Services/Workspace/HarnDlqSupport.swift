//
//  HarnDlqSupport.swift
//  burin
//
//  Helpers for the DLQ browser sidebar surface — error classification (the
//  Swift mirror of harn-vm's `classify_trigger_dlq_error`), filter state, and
//  rate-spike detection. Keeping them separate from
//  HarnOrchestratorSidebarStore.swift keeps that file under the file-length cap.
//

import Foundation

/// Mirrors `classify_trigger_dlq_error` in
/// `harn-vm/src/triggers/topics.rs`. Used only as a fallback when the
/// orchestrator hasn't tagged an entry (legacy CLI output, or fixtures that
/// omit `error_class`). Keep both implementations in sync — `HarnDlqSupportTests`
/// pins them to the canonical fixture set.
enum HarnDlqErrorClassifier {
    static func classify(_ error: String) -> String {
        let lower = error.lowercased()
        let budgetTriggers = ["exhaust", "exceeded", "limit", "short-circuit"]
        if lower.contains("budget") && budgetTriggers.contains(where: lower.contains) {
            return "budget_exhausted"
        }
        let timeoutMarkers = ["timeout", "timed out", "deadline", "wall-clock", "wall clock"]
        if timeoutMarkers.contains(where: lower.contains) {
            return "handler_timeout"
        }
        let authMarkers = [
            "401", "403", "unauthorized", "forbidden",
            "auth failed", "authentication", "permission denied"
        ]
        if authMarkers.contains(where: lower.contains) {
            return "auth_failed"
        }
        let provider5xxMarkers = ["5xx", "500", "502", "503", "504", "upstream", "service unavailable"]
        if lower.contains("provider") && provider5xxMarkers.contains(where: lower.contains) {
            return "provider_5xx"
        }
        let panicMarkers = ["panic", "crash", "thrown", "exception", "vmerror::thrown"]
        if lower.contains("predicate") && panicMarkers.contains(where: lower.contains) {
            return "predicate_panic"
        }
        if lower.contains("handler") && panicMarkers.contains(where: lower.contains) {
            return "handler_panic"
        }
        if lower.contains("vmerror::thrown") || lower.contains("handler threw") {
            return "handler_panic"
        }
        return "unknown"
    }

    /// Stable display order for chips so the summary card reads the same way
    /// across refreshes regardless of which classes happen to be present.
    static let displayOrder: [String] = [
        "provider_5xx",
        "handler_timeout",
        "handler_panic",
        "predicate_panic",
        "auth_failed",
        "budget_exhausted",
        "unknown"
    ]

    static func displayLabel(for errorClass: String) -> String {
        switch errorClass {
        case "provider_5xx": return "Provider 5xx"
        case "handler_timeout": return "Handler timeout"
        case "handler_panic": return "Handler panic"
        case "predicate_panic": return "Predicate panic"
        case "auth_failed": return "Auth failed"
        case "budget_exhausted": return "Budget exhausted"
        case "unknown": return "Unknown"
        default:
            return errorClass.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

struct HarnDlqBulkOutcome: Equatable {
    let succeeded: Int
    let failed: [(id: String, error: String)]

    var failureCount: Int { failed.count }
    var didFullySucceed: Bool { failed.isEmpty }

    static func == (lhs: HarnDlqBulkOutcome, rhs: HarnDlqBulkOutcome) -> Bool {
        lhs.succeeded == rhs.succeeded
            && lhs.failed.count == rhs.failed.count
            && zip(lhs.failed, rhs.failed).allSatisfy { $0.id == $1.id && $0.error == $1.error }
    }
}

enum HarnDlqExportError: Error, LocalizedError, Equatable {
    case noProjectRoot

    var errorDescription: String? {
        switch self {
        case .noProjectRoot: return String(localized: "No workspace is open — cannot export the fixture.")
        }
    }
}

/// Renders a DLQ entry as a `.harn` conformance fixture. The fixture is meant
/// to be the smallest reproducer of the failure: it captures the trigger id,
/// error class, full event payload, and the recorded error so a later run can
/// replay the exact same input and assert against the same outcome.
enum HarnDlqFixtureFormatter {
    static func render(entry: HarnDlqEntry) -> String {
        var lines: [String] = []
        lines.append("# Conformance fixture exported from DLQ entry \(entry.id)")
        lines.append("# Trigger: \(entry.triggerId)")
        lines.append("# Provider: \(entry.provider)")
        lines.append("# Kind: \(entry.kind)")
        lines.append("# Error class: \(entry.errorClass)")
        lines.append("# Last error: \(entry.error)")
        lines.append("# Attempts: \(entry.attemptCount)")
        if let receivedAt = entry.receivedAt {
            lines.append("# Received at: \(receivedAt)")
        }
        lines.append("")
        lines.append("trigger_id = \(quote(entry.triggerId))")
        lines.append("event_id = \(quote(entry.eventId))")
        lines.append("error_class = \(quote(entry.errorClass))")
        lines.append("expected_error = \(quote(entry.error))")
        lines.append("expected_attempts = \(entry.attemptCount)")
        lines.append("")
        lines.append("# Full inbound event payload as captured by the orchestrator.")
        lines.append("# Replay the fixture by feeding `event` into `harn orchestrator fire`.")
        lines.append("event = <<EVENT")
        lines.append(entry.eventPretty)
        lines.append("EVENT")
        lines.append("")
        lines.append("# Provider-side payload only (the part the predicate/handler reads).")
        lines.append("provider_payload = <<PAYLOAD")
        lines.append(entry.payloadPretty)
        lines.append("PAYLOAD")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

private let dlqFixtureFilenameFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    return formatter
}()

extension HarnDlqFixtureFormatter {
    static func filenameTimestamp(for date: Date) -> String {
        dlqFixtureFilenameFormatter.string(from: date)
    }
}

struct HarnDlqErrorClassCount: Identifiable, Equatable {
    let errorClass: String
    let count: Int

    var id: String { errorClass }
    var label: String { HarnDlqErrorClassifier.displayLabel(for: errorClass) }
}

/// User-driven filter state for the DLQ browser. All fields are optional so
/// the default state is "show everything." `apply` is intentionally cheap —
/// the list is bounded by the orchestrator DLQ depth, which is typically tens
/// to low-hundreds of entries.
struct HarnDlqFilter: Equatable {
    var trigger: String?
    var provider: String?
    var errorClass: String?
    var timeWindow: TimeWindow

    enum TimeWindow: String, CaseIterable, Equatable {
        case all
        case lastHour
        case lastDay
        case lastWeek

        var label: String {
            switch self {
            case .all: return String(localized: "All time")
            case .lastHour: return String(localized: "Last hour")
            case .lastDay: return String(localized: "Last 24h")
            case .lastWeek: return String(localized: "Last 7 days")
            }
        }

        fileprivate var seconds: TimeInterval? {
            switch self {
            case .all: return nil
            case .lastHour: return 3600
            case .lastDay: return 86_400
            case .lastWeek: return 86_400 * 7
            }
        }
    }

    static let initial = HarnDlqFilter(
        trigger: nil,
        provider: nil,
        errorClass: nil,
        timeWindow: .all
    )

    var isActive: Bool {
        trigger != nil || provider != nil || errorClass != nil || timeWindow != .all
    }

    func apply(to entries: [HarnDlqEntry], now: Date = Date()) -> [HarnDlqEntry] {
        entries.filter { matches($0, now: now) }
    }

    func matches(_ entry: HarnDlqEntry, now: Date = Date()) -> Bool {
        if let trigger, entry.triggerId != trigger { return false }
        if let provider, entry.provider != provider { return false }
        if let errorClass, entry.errorClass != errorClass { return false }
        if let cutoff = timeWindow.seconds {
            guard let occurred = entry.occurredAt else { return false }
            if now.timeIntervalSince(occurred) > cutoff { return false }
        }
        return true
    }
}

/// One observation that the DLQ depth crossed a "spike" threshold. The
/// detector emits at most one of these per (window, ratePerMinute) bucket so
/// the IDE doesn't flood the user with redundant notifications when a
/// downstream provider is broken for a sustained period.
struct HarnDlqSpikeAlert: Equatable {
    let detectedAt: Date
    let entriesInWindow: Int
    let windowSeconds: TimeInterval
    let triggerId: String?

    var headline: String {
        if let triggerId {
            return "DLQ rate spike on \(triggerId): \(entriesInWindow) failures in \(windowText)"
        }
        return "DLQ rate spike: \(entriesInWindow) failures in \(windowText)"
    }

    private var windowText: String {
        let minutes = Int((windowSeconds / 60).rounded())
        return minutes <= 1 ? "the last minute" : "the last \(minutes) minutes"
    }
}

/// Detector for sustained DLQ rate spikes.
///
/// We poll the orchestrator's `dlq --json --list` snapshot every refresh, so
/// we don't see every individual append; instead we count distinct entries
/// whose envelope timestamp is inside the rolling window. The threshold is
/// intentionally conservative for a local IDE (5 failures in 5 minutes by
/// default).
struct HarnDlqSpikeDetector: Equatable {
    let windowSeconds: TimeInterval
    let entryThreshold: Int

    static let `default` = HarnDlqSpikeDetector(windowSeconds: 300, entryThreshold: 5)

    func evaluate(entries: [HarnDlqEntry], now: Date = Date()) -> HarnDlqSpikeAlert? {
        let windowStart = now.addingTimeInterval(-windowSeconds)
        let recent = entries.filter { entry in
            guard let occurred = entry.occurredAt else { return false }
            return occurred >= windowStart && occurred <= now
        }
        guard recent.count >= entryThreshold else { return nil }

        let triggerId = mostFrequentTrigger(in: recent)
        return HarnDlqSpikeAlert(
            detectedAt: now,
            entriesInWindow: recent.count,
            windowSeconds: windowSeconds,
            triggerId: triggerId
        )
    }

    private func mostFrequentTrigger(in entries: [HarnDlqEntry]) -> String? {
        let counts = Dictionary(grouping: entries, by: \.triggerId).mapValues(\.count)
        let totalDistinct = counts.count
        guard totalDistinct == 1 else { return nil }
        return counts.first?.key
    }
}
