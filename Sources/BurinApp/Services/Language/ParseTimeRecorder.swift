//
//  ParseTimeRecorder.swift
//  BurinApp
//
//  Lightweight ring buffer of recent tree-sitter parse durations, used by
//  the IDE's developer performance overlay (issue #66). Records are written
//  from whatever thread happens to be parsing; callers read aggregate stats
//  on a UI poll.
//
//  Disabled by default — the overlay flips it on when the user opens the
//  HUD so the production CLI / eval paths pay no atomic-store cost.
//

import Foundation

public struct ParseSample: Sendable {
    public let language: String
    public let durationSeconds: Double
    public let byteCount: Int
    /// Whether the whole text was parsed, rather than what an edit changed.
    public let isFull: Bool
    public let timestamp: Date

    public init(language: String, durationSeconds: Double, byteCount: Int, isFull: Bool = false, timestamp: Date = Date()) {
        self.language = language
        self.durationSeconds = durationSeconds
        self.byteCount = byteCount
        self.isFull = isFull
        self.timestamp = timestamp
    }
}

public struct ParseLanguageStats: Sendable, Equatable {
    public let language: String
    public let sampleCount: Int
    public let totalSeconds: Double
    public let lastSeconds: Double
    public let p50Seconds: Double
    public let p95Seconds: Double
    public let totalBytes: Int

    public var meanSeconds: Double {
        sampleCount > 0 ? totalSeconds / Double(sampleCount) : 0
    }
}

public final class ParseTimeRecorder: @unchecked Sendable {
    public static let shared = ParseTimeRecorder()

    /// Cap on retained samples — keeps the buffer O(KB) under heavy editing.
    public static let maxSamples = 256

    private let lock = NSLock()
    private var buffer: [ParseSample] = []
    private var enabled: Bool = false

    private init() {}

    /// Enable recording. The overlay calls this when it appears so the
    /// non-debug code path stays free of measurement overhead.
    public func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        if !value {
            buffer.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    public var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return enabled
    }

    public func record(language: String, durationSeconds: Double, byteCount: Int, isFull: Bool = false) {
        lock.lock()
        guard enabled else { lock.unlock(); return }
        if buffer.count >= Self.maxSamples {
            buffer.removeFirst(buffer.count - Self.maxSamples + 1)
        }
        buffer.append(ParseSample(language: language, durationSeconds: durationSeconds, byteCount: byteCount, isFull: isFull))
        lock.unlock()
    }

    public func samples() -> [ParseSample] {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    public func reset() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Aggregate the retained buffer into per-language statistics, sorted by
    /// total time descending (the languages that are costing the most show
    /// first in the overlay).
    public func aggregate() -> [ParseLanguageStats] {
        let snap = samples()
        var grouped: [String: [ParseSample]] = [:]
        for sample in snap {
            grouped[sample.language, default: []].append(sample)
        }
        return grouped.map { language, samples -> ParseLanguageStats in
            let durations = samples.map(\.durationSeconds).sorted()
            let total = durations.reduce(0, +)
            let last = samples.last?.durationSeconds ?? 0
            let bytes = samples.reduce(0) { $0 + $1.byteCount }
            return ParseLanguageStats(
                language: language,
                sampleCount: samples.count,
                totalSeconds: total,
                lastSeconds: last,
                p50Seconds: percentile(sorted: durations, p: 0.5),
                p95Seconds: percentile(sorted: durations, p: 0.95),
                totalBytes: bytes
            )
        }
        .sorted { $0.totalSeconds > $1.totalSeconds }
    }

    private func percentile(sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.down)))
        return sorted[idx]
    }
}

/// Run a tree-sitter parse with timing. Callers pass the parse closure so
/// the recorder doesn't have to know about the underlying SwiftTreeSitter
/// types. Returns whatever the closure returns.
@inlinable
public func recordParseTime<T>(
    language: String,
    byteCount: Int,
    isFull: Bool = false,
    _ work: () -> T
) -> T {
    if !ParseTimeRecorder.shared.isEnabled {
        return work()
    }
    let start = Date()
    let result = work()
    let elapsed = Date().timeIntervalSince(start)
    ParseTimeRecorder.shared.record(language: language, durationSeconds: elapsed, byteCount: byteCount, isFull: isFull)
    return result
}
