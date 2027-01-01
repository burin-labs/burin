import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class ChatTabPageTests: XCTestCase {
    func testChoosingAnyTabOnAPageMovesNoTabs() {
        XCTAssertEqual(ChatTabPage.range(count: 0, active: nil), 0..<0)
        XCTAssertEqual(ChatTabPage.range(count: 5, active: 4), 0..<5)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: nil), 0..<12)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: 11), 0..<12)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: 12), 12..<24)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: 499), 492..<500)
        for count in [1, 11, 12, 13, 24, 25, 500] {
            for active in 0..<count {
                let page = ChatTabPage.range(count: count, active: active)
                XCTAssertTrue(page.contains(active))
                XCTAssertLessThanOrEqual(page.count, ChatTabPage.size)
                for other in page {
                    XCTAssertEqual(ChatTabPage.range(count: count, active: other), page, "\(active) to \(other) of \(count)")
                }
            }
        }
    }

    #if DEBUG
    /// The tab strip sits in the assistant's header, so its cost is part of
    /// every redraw of the assistant.
    func testTheAssistantBuildsOnePageOfTabsHoweverManyChatsThereAre() throws {
        let service = ChatHistoryService.shared
        let (chats, active) = (service.conversations, service.activeConversationId)
        defer { (service.conversations, service.activeConversationId) = (chats, active) }
        service.conversations = (0..<500).map { SavedConversation(title: "Chat \($0)") }
        let pane = try MountedAssistantPane(messageCount: 2)
        defer { pane.close() }
        let before = BodyCounts.counts["ChatTabView", default: 0]
        service.activeConversationId = try XCTUnwrap(service.conversations.last?.id)
        pane.settle()
        let built = BodyCounts.counts["ChatTabView", default: 0] - before
        XCTAssertGreaterThan(built, 0, "the strip was never drawn")
        // It redraws a few times, and one redraw that built every tab would pass 500.
        XCTAssertLessThan(built, 250)
    }
    #endif
}
