import Foundation
import os

enum EditorPerfSignposts {
    struct Interval {
        fileprivate let state: OSSignpostIntervalState?
        fileprivate let startNs: UInt64
    }

    /// Set once at launch, before any span, when the performance rig is attached.
    nonisolated(unsafe) static var spanLog: PerfRecordLog?

    private static let enabled = ProcessInfo.processInfo.environment["BURIN_EDITOR_PERF_SIGNPOSTS"] == "1"
    private static let signposter = OSSignposter(subsystem: "com.burin.code", category: "EditorPerf")

    static func begin(_ name: StaticString) -> Interval? {
        guard enabled || spanLog != nil else { return nil }
        return Interval(
            state: enabled ? signposter.beginInterval(name) : nil,
            startNs: DispatchTime.now().uptimeNanoseconds
        )
    }

    static func end(_ name: StaticString, _ interval: Interval?) {
        guard let interval else { return }
        if let state = interval.state { signposter.endInterval(name, state) }
        let elapsed = DispatchTime.now().uptimeNanoseconds - interval.startNs
        spanLog?.append("span", startNs: interval.startNs, durationMs: Double(elapsed) / 1_000_000, name: "\(name)")
    }
}
