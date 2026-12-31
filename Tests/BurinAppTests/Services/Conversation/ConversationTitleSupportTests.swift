@testable import BurinApp
import XCTest
import BurinCore

final class ConversationTitleSupportTests: XCTestCase {
    /// The setting is read from the shared `sessionTitles` block, never a
    /// UserDefaults key that a fresh BURIN_HOME would inherit (bc#9355).
    func testAutoGenerateTitlesFollowsTheSharedSetting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("config.json").path

        XCTAssertTrue(ConversationTitleSupport.autoGenerateTitlesEnabled(path: path))
        try SessionTitleSettings.update(path: path) { $0.mode = .off }
        XCTAssertFalse(ConversationTitleSupport.autoGenerateTitlesEnabled(path: path))
        try SessionTitleSettings.update(path: path) { $0.mode = .instant }
        XCTAssertTrue(ConversationTitleSupport.autoGenerateTitlesEnabled(path: path))
    }

    func testPromptSeedReturnsTrailingPromptBlockForBracketedMessages() {
        let message = "[Attachment]\n```\n\nImplement regression coverage for parser errors"
        XCTAssertEqual(
            ConversationTitleSupport.promptSeed(from: message),
            "Implement regression coverage for parser errors"
        )
    }

    func testCleanTitleStripsQuotesAndPeriods() {
        XCTAssertEqual(ConversationTitleSupport.cleanTitle("  \"Fix auth bug.\"  "), "Fix auth bug")
    }

    func testCleanTitleClampsLongTitles() {
        let raw = String(repeating: "a", count: 80)
        let title = ConversationTitleSupport.cleanTitle(raw)
        XCTAssertEqual(title.count, 50)
        XCTAssertTrue(title.hasSuffix("..."))
    }

    func testCleanTitleFallsBackForEmptyInput() {
        XCTAssertEqual(ConversationTitleSupport.cleanTitle("   "), SessionTitleNaming.placeholder)
    }
}
