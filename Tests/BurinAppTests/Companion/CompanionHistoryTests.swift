import Foundation
import BurinCompanionKit
import BurinCore
import XCTest
@testable import BurinApp

@MainActor
final class CompanionHistoryTests: XCTestCase {
    func testSavedHistoryPagesUseRealEntryIdentityAndNeverInventAnOlderPage() throws {
        let target = CompanionTarget(projectID: "/project", conversation: .session("saved"))
        let entries = (0..<165).map { CompanionEntry(id: "saved-\($0)", kind: .assistant, text: "entry \($0)") }
        let latest = try CompanionTranscriptProjector.savedPage(.init(target: target), entries: entries, sourceTruncated: true)
        XCTAssertEqual(latest.entries.first?.id, "saved-85")
        XCTAssertTrue(latest.hasMore)
        XCTAssertTrue(latest.sourceTruncated)
        let earlier = try CompanionTranscriptProjector.savedPage(.init(target: target, beforeID: "saved-85"), entries: entries, sourceTruncated: false)
        XCTAssertEqual(earlier.entries.first?.id, "saved-5")
        XCTAssertEqual(earlier.entries.last?.id, "saved-84")
        let first = try CompanionTranscriptProjector.savedPage(.init(target: target, beforeID: "saved-5"), entries: entries, sourceTruncated: false)
        XCTAssertEqual(first.entries.count, 5)
        XCTAssertFalse(first.hasMore)
        XCTAssertThrowsError(try CompanionTranscriptProjector.savedPage(.init(target: target, beforeID: "not-a-saved-entry"), entries: entries, sourceTruncated: false))
    }

    func testOriginalSubmissionIdentitySurvivesAChangedHistoryRowID() throws {
        let submissionID = UUID().uuidString
        var entry = ChatEntry(id: UUID(), kind: .userMessage, text: "ordinary prose")
        entry.callerMessageId = submissionID
        let projected = try XCTUnwrap(CompanionTranscriptProjector.entry(entry))
        XCTAssertNotEqual(projected.id, submissionID)
        XCTAssertEqual(projected.submissionID, submissionID)
    }
}
