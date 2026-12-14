import Foundation
import os

enum EditorPerfSignposts {
    private static let enabled = ProcessInfo.processInfo.environment["BURIN_EDITOR_PERF_SIGNPOSTS"] == "1"
    private static let signposter = OSSignposter(subsystem: "com.burin.code", category: "EditorPerf")

    static func begin(_ name: StaticString) -> OSSignpostIntervalState? {
        guard enabled else { return nil }
        return signposter.beginInterval(name)
    }

    static func end(_ name: StaticString, _ state: OSSignpostIntervalState?) {
        guard let state else { return }
        signposter.endInterval(name, state)
    }
}
