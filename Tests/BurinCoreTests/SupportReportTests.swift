import Foundation
import XCTest
@testable import BurinCore

final class SupportReportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("support-reports-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testSupportReportAcceptedVectorsRoundTripFieldForField() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("spec/support-report-vectors.json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let reports = try XCTUnwrap(vectors["accepted"] as? [[String: Any]])
        XCTAssertFalse(reports.isEmpty)
        for report in reports {
            let original = try JSONSerialization.data(withJSONObject: report)
            let envelope = try JSONDecoder().decode(SupportReportEnvelope.self, from: original)
            let reencoded = try JSONSerialization.jsonObject(with: envelope.encoded()) as? NSDictionary
            XCTAssertEqual(reencoded, report as NSDictionary)
        }
    }

    func testSupportReportWritesOnePrivateFileThePersonCanAttach() throws {
        let draft = SupportReportDraft(message: "  it broke  ", sessionId: "sess-test", transcript: "user: hi")
        let url = try SupportReport.write(draft, host: Self.host, to: directory)

        XCTAssertEqual(
            url.deletingLastPathComponent().standardizedFileURL.path,
            directory.standardizedFileURL.path
        )
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let envelope = try JSONDecoder().decode(SupportReportEnvelope.self, from: Data(contentsOf: url))
        XCTAssertEqual(url.lastPathComponent, "\(envelope.id).json")
        XCTAssertEqual(envelope.message, "it broke")
        XCTAssertEqual(envelope.sessionId, "sess-test")
        XCTAssertEqual(envelope.attachments.map(\.kind), [.transcript])
    }

    func testSupportReportRefusesAnEmptyDescriptionBeforeWriting() {
        XCTAssertThrowsError(try SupportReport.write(SupportReportDraft(message: "  "), host: Self.host, to: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testSupportReportTranscriptKeepsItsTailWhenTooLarge() throws {
        let head = String(repeating: "a", count: SupportReportContract.attachmentMaxBytes)
        let transcript = head + "LAST LINE"
        let screenshot = Data(count: 2_000_000)
        let envelope = try SupportReport.envelope(
            for: SupportReportDraft(message: "big", transcript: transcript, screenshotPNG: screenshot),
            host: Self.host
        )
        let attached = try XCTUnwrap(envelope.attachments.first { $0.kind == .transcript })
        let text = try XCTUnwrap(String(bytes: XCTUnwrap(Data(base64Encoded: attached.contentBase64)), encoding: .utf8))
        XCTAssertTrue(text.hasPrefix(SupportReport.truncationMarker))
        XCTAssertTrue(text.hasSuffix("LAST LINE"))
        XCTAssertLessThanOrEqual(text.utf8.count + screenshot.count, SupportReportContract.attachmentsMaxTotalBytes)
    }

    static let host = SupportReportHostFacts(surface: "ide", appVersion: "0.0.0-test", build: "test", os: "macOS 26.5 (arm64)")
}
