import XCTest
@testable import BurinApp
import BurinCore

final class HumanHypothesisCaptureTests: XCTestCase {
    func testCommandPaletteIncludesHypothesisCaptureAction() {
        let action = PaletteAction.allActions.first { $0.id == "captureHarnHypothesis" }

        XCTAssertEqual(action?.notification, .captureHumanHypothesis)
    }

    func testCommandPaletteIncludesProbeTypecheckAction() {
        let action = PaletteAction.allActions.first { $0.id == "probeTypecheckSelection" }

        XCTAssertEqual(action?.notification, .probeTypecheckSelection)
    }

    func testEditorSelectionDraftPreservesRelativeFileSource() {
        let notification = Notification(
            name: .captureHumanHypothesis,
            userInfo: [
                "rawNote": "This parser likely owns the pagination failure.",
                "sourceKind": "editor_selection",
                "filePath": "/repo/Sources/Parser.swift",
                "line": 42
            ]
        )

        let draft = HumanHypothesisCaptureDraftFactory.draft(
            from: notification,
            projectRoot: "/repo",
            author: "ken"
        )

        XCTAssertEqual(draft.rawNote, "This parser likely owns the pagination failure.")
        XCTAssertEqual(draft.author, "ken")
        XCTAssertEqual(draft.scopeKind, .file)
        XCTAssertEqual(draft.scopeValue, "Sources/Parser.swift")
        XCTAssertEqual(draft.source?.kind, "editor_selection")
        XCTAssertEqual(draft.source?.path, "Sources/Parser.swift")
        XCTAssertEqual(draft.source?.line, 42)
        XCTAssertEqual(draft.source?.selectedText, "This parser likely owns the pagination failure.")
    }

    func testTranscriptDraftPreservesConversationSource() {
        let notification = Notification(
            name: .captureHumanHypothesis,
            userInfo: [
                "rawNote": "Check Honeycomb before chasing event-loop delay.",
                "sourceKind": "transcript",
                "sourceLabel": "Assistant message",
                "conversationEntryID": "entry-123"
            ]
        )

        let draft = HumanHypothesisCaptureDraftFactory.draft(
            from: notification,
            projectRoot: "/repo/burin-code",
            author: "ken"
        )

        XCTAssertEqual(draft.scopeKind, .repo)
        XCTAssertEqual(draft.scopeValue, "burin-code")
        XCTAssertEqual(draft.source?.kind, "transcript")
        XCTAssertEqual(draft.source?.label, "Assistant message")
        XCTAssertEqual(draft.source?.conversationEntryID, "entry-123")
    }
}
