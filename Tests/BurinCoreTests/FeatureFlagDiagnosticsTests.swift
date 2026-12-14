import Foundation
import XCTest
@testable import BurinCore

final class FeatureFlagDiagnosticsTests: XCTestCase {
    func testNativeRefusalsReachLogsAndMissingOrReadyInputsStayQuiet() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flag-diagnostics-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("flags.json")
        let overlay = root.appendingPathComponent("flags.local.json")
        let observed = MutexBox<[String]>(initialState: [])
        let sink = BurinLogger.registerSink { _, category, level, message in
            if category == "FeatureFlags", level == .warning, message.contains(root.path) {
                observed.withLock { $0.append(message) }
            }
        }
        defer { sink.unregister() }
        let now = ISO8601DateFormatter().date(from: "2026-05-27T00:05:00Z")!

        try "malformed".write(to: cache, atomically: true, encoding: .utf8)
        try #"{"local":17}"#.write(to: overlay, atomically: true, encoding: .utf8)
        let flags = FeatureFlags(basePath: { root }, now: { now })
        let initial = observed.withLock { $0 }
        XCTAssertEqual(initial.count, 2, "both known refusals must reach the actual logger")
        XCTAssertTrue(initial.contains { $0.contains("malformed flag cache") })
        XCTAssertTrue(initial.contains { $0.contains("malformed local flag overlay") })

        try FileManager.default.removeItem(at: cache)
        try FileManager.default.removeItem(at: overlay)
        observed.withLock { $0 = [] }
        flags.refreshFromDisk()
        XCTAssertTrue(observed.withLock { $0.isEmpty }, "missing files aren't refusals")

        try Data([0xff, 0xfe, 0x00]).write(to: cache)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
        flags.refreshFromDisk()
        XCTAssertTrue(flags.effectiveVariants().isEmpty)
        XCTAssertTrue(observed.withLock { $0.isEmpty }, "UTF-8 read failures supply no native input")

        for (date, message) in [
            ("invalid-date", "not RFC 3339"),
            ("2026-05-26T00:00:00Z", "stale flag cache"),
            ("2026-05-28T00:00:00Z", "future-dated flag cache")
        ] {
            try "{\"evaluated_at\":\"\(date)\",\"flags\":{}}".write(to: cache, atomically: true, encoding: .utf8)
            observed.withLock { $0 = [] }
            flags.refreshFromDisk()
            let entries = observed.withLock { $0 }
            XCTAssertEqual(entries.count, 1)
            XCTAssertTrue(entries.first?.contains(message) == true)
        }

        try #"{"evaluated_at":"2026-05-27T00:00:00Z","flags":{"known":{"variant":"on","source":"rollout"}}}"#
            .write(to: cache, atomically: true, encoding: .utf8)
        observed.withLock { $0 = [] }
        flags.refreshFromDisk()
        XCTAssertTrue(flags.isEnabled("known"), "a ready source must be reached")
        XCTAssertTrue(observed.withLock { $0.isEmpty })
    }
}
