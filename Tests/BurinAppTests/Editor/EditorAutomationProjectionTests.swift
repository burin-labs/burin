import XCTest
@testable import BurinApp

final class EditorAutomationProjectionTests: XCTestCase {
    func testNegativeStreamingBurstCountClampsToZero() {
        XCTAssertEqual(EditorAutomationSettings.normalizedStreamingBurstCount("-1"), 0)
    }

    /// Automation that drives a real model leaves the count unset; a default
    /// burst printed 4,000 `x` characters into a live Haiku transcript.
    func testUnsetStreamingBurstCountIsZero() {
        XCTAssertEqual(EditorAutomationSettings.normalizedStreamingBurstCount(nil), 0)
        XCTAssertEqual(EditorAutomationSettings.normalizedStreamingBurstCount("4000"), 4_000)
    }

    func testFixtureOwnedNeedleReadsReplyBodyNotEnvMarker() throws {
        let root = try repositoryRoot()
        let fixture = try String(
            contentsOf: root.appendingPathComponent("scripts/fixtures/ui-smoke-prompt-reply.jsonl"),
            encoding: .utf8
        )
        let needle = EditorAutomationSettings.fixtureOwnedReplyNeedle(fromFixtureJSONL: fixture)

        XCTAssertEqual(needle, "UI_SMOKE_FIXTURE_OWNED_REPLY")
        XCTAssertNotEqual(needle, EditorAutomationSettings.defaultReplyMarker)
    }

    private func repositoryRoot() throws -> URL {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

        while !fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
            let parent = dir.deletingLastPathComponent()
            guard parent.path != dir.path else {
                throw NSError(domain: "EditorAutomationProjectionTests", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Could not locate repository root from \(#filePath)"
                ])
            }
            dir = parent
        }

        return dir
    }
}
