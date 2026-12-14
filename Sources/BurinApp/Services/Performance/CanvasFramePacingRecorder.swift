//
//  CanvasFramePacingRecorder.swift
//  burin
//

import Foundation

struct CanvasFrameSample: Sendable {
    let durationSeconds: Double
    let timestamp: Date

    init(durationSeconds: Double, timestamp: Date = Date()) {
        self.durationSeconds = durationSeconds
        self.timestamp = timestamp
    }
}

struct CanvasFramePacingStats: Sendable, Equatable {
    let sampleCount: Int
    let totalSeconds: Double
    let lastSeconds: Double
    let p50Seconds: Double
    let p95Seconds: Double
    let slowFrameCount: Int

    var meanSeconds: Double {
        sampleCount > 0 ? totalSeconds / Double(sampleCount) : 0
    }

    static let empty = CanvasFramePacingStats(
        sampleCount: 0,
        totalSeconds: 0,
        lastSeconds: 0,
        p50Seconds: 0,
        p95Seconds: 0,
        slowFrameCount: 0
    )
}

final class CanvasFramePacingRecorder: @unchecked Sendable {
    static let shared = CanvasFramePacingRecorder()
    static let maxSamples = 240
    static let slowFrameThresholdSeconds = 1.0 / 30.0

    private let lock = NSLock()
    private var buffer: [CanvasFrameSample] = []
    private var enabled = false

    private init() {}

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        if !value {
            buffer.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    var isEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return enabled
    }

    func measure<T>(_ work: () -> T) -> T {
        guard isEnabled else { return work() }
        let start = Date()
        let result = work()
        record(durationSeconds: Date().timeIntervalSince(start))
        return result
    }

    func record(durationSeconds: Double) {
        lock.lock()
        guard enabled else { lock.unlock(); return }
        if buffer.count >= Self.maxSamples {
            buffer.removeFirst(buffer.count - Self.maxSamples + 1)
        }
        buffer.append(CanvasFrameSample(durationSeconds: durationSeconds))
        lock.unlock()
    }

    func samples() -> [CanvasFrameSample] {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    func reset() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func aggregate() -> CanvasFramePacingStats {
        let snap = samples()
        guard !snap.isEmpty else { return .empty }
        let durations = snap.map(\.durationSeconds).sorted()
        let total = durations.reduce(0, +)
        return CanvasFramePacingStats(
            sampleCount: snap.count,
            totalSeconds: total,
            lastSeconds: snap.last?.durationSeconds ?? 0,
            p50Seconds: percentile(sorted: durations, p: 0.5),
            p95Seconds: percentile(sorted: durations, p: 0.95),
            slowFrameCount: durations.filter { $0 >= Self.slowFrameThresholdSeconds }.count
        )
    }

    private func percentile(sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.down)))
        return sorted[idx]
    }
}
