import Foundation
import XCTest
@testable import BurinApp
@testable import BurinCore

final class RunTapeFormat10Tests: XCTestCase {
    func testUnreviewedFormatStillRefusesBeforeIndexingCalls() throws {
        let root = try scratchRoot()
        let url = root.appendingPathComponent("future.tape")
        let source = try String(contentsOf: fixtureURL, encoding: .utf8)
        try source.replacingOccurrences(of: "\"version\":10", with: "\"version\":11")
            .write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try RunTimeline.index(tapeAt: url)) { error in
            XCTAssertEqual(error as? RunTimelineError, .newerFormat(11))
        }
    }

    func testTimelineIndexesActualFormat10CallsWithoutTreatingRedactionsAsCalls() throws {
        let timeline = try RunTimeline.index(tapeAt: fixtureURL)

        XCTAssertEqual(timeline.version, 10)
        XCTAssertFalse(timeline.isIncomplete)
        XCTAssertEqual(timeline.firstSeq, 0)
        XCTAssertEqual(timeline.entries.map(\.id), [1, 3])
        XCTAssertEqual(timeline.modelCalls.map(\.index), [1, 2])
        XCTAssertTrue(timeline.toolCalls.isEmpty)
        for summary in timeline.modelCalls {
            XCTAssertNotNil(summary.requestID)
            let response = try XCTUnwrap(summary.response.value?["text"]?.stringValue)
            XCTAssertTrue(response.contains("<redacted:github_token:44>"))
            let call = try timeline.detail(of: summary)
            XCTAssertEqual(call.provider, "mock")
            XCTAssertEqual(call.messages.count, 1)
            let message = try XCTUnwrap(call.messages.first?.value?.asDict?["content"]?.stringValue)
            XCTAssertTrue(message.hasSuffix("request"))
            XCTAssertFalse(RunTimelineExport.requestJSON(call).contains(originalToken))
        }
        let exported = RunTimeline.redactedJSONL(try Data(contentsOf: fixtureURL))
        XCTAssertTrue(exported.contains("stable_placeholder"))
        XCTAssertFalse(exported.contains(originalToken))
    }

    func testFormat10StillRefusesMalformedKnownCallsAfterRedactionEvents() throws {
        let root = try scratchRoot()
        let url = root.appendingPathComponent("malformed.tape")
        let source = try String(contentsOf: fixtureURL, encoding: .utf8)
        var lines = source.split(separator: "\n").map(String.init)
        var call = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any])
        var kind = try XCTUnwrap(call["kind"] as? [String: Any])
        XCTAssertNotNil(kind.removeValue(forKey: "request_digest"))
        call["kind"] = kind
        let data = try JSONSerialization.data(withJSONObject: call, options: [.sortedKeys])
        lines[2] = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try RunTimeline.index(tapeAt: url)) { error in
            guard let timelineError = error as? RunTimelineError,
                  case .invalidRecord(let line, let reason) = timelineError else {
                return XCTFail("Expected the malformed call to be rejected, got \(error)")
            }
            XCTAssertEqual(line, 3)
            XCTAssertTrue(reason.contains("request_digest"))
        }
    }

    func testMissingFormat10CASStaysMissingInsteadOfBecomingAnEmptyResponse() throws {
        let root = try scratchRoot()
        let url = root.appendingPathComponent("missing-cas.tape")
        try FileManager.default.copyItem(at: fixtureURL, to: url)
        let timeline = try RunTimeline.index(tapeAt: url)

        XCTAssertEqual(timeline.modelCalls.count, 2)
        let inline = try XCTUnwrap(timeline.modelCall(index: 1))
        let cas = try XCTUnwrap(timeline.modelCall(index: 2))
        XCTAssertEqual(inline.response.value?["text"], .string("inline <redacted:github_token:44>"))
        XCTAssertEqual(cas.response, .fileMissing)
    }

    func testLegacyRecordingStillLoadsItsCallsAndPromptDetails() throws {
        let legacyURL = fixtureURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("run-tape-prompt-spans/run.tape")
        let timeline = try RunTimeline.index(tapeAt: legacyURL)

        XCTAssertEqual(timeline.version, 2)
        XCTAssertEqual(timeline.modelCalls.count, 1)
        let call = try timeline.detail(of: XCTUnwrap(timeline.modelCalls.first))
        XCTAssertEqual(call.provider, "mock")
        XCTAssertFalse(call.renders.isEmpty)
        XCTAssertTrue(call.system?.contains("fixture agent") == true)
    }

    private var fixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/run-tape-format10/run.tape")
    }

    private var originalToken: String { ["ghp_", "abcdefghijklmnopqrstuvwxyz0123456789ABCD"].joined() }

    private func scratchRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("run-tape-format10-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
}
