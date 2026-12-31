import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class ChatTabPageTests: XCTestCase {
    func testThePageHoldsTheActiveChatAndNeverMoreThanItsSize() {
        XCTAssertEqual(ChatTabPage.range(count: 0, active: nil), 0..<0)
        XCTAssertEqual(ChatTabPage.range(count: 5, active: 4), 0..<5)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: nil), 0..<12)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: 11), 0..<12)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: 12), 12..<24)
        XCTAssertEqual(ChatTabPage.range(count: 500, active: 499), 488..<500)
        for active in 0..<500 {
            let page = ChatTabPage.range(count: 500, active: active)
            XCTAssertTrue(page.contains(active))
            XCTAssertEqual(page.count, ChatTabPage.size)
        }
    }

    #if DEBUG
    /// The tab strip sits in the assistant's header, so its cost is part of
    /// every redraw of the assistant.
    func testRedrawingTheAssistantBuildsAsManyTabsFor500ChatsAsFor20() throws {
        let service = ChatHistoryService.shared
        let (chats, active) = (service.conversations, service.activeConversationId)
        defer { (service.conversations, service.activeConversationId) = (chats, active) }
        var built: [Int: Int] = [:]
        for count in [20, 500] {
            service.conversations = (0..<count).map { SavedConversation(title: "Chat \($0)") }
            let pane = try MountedAssistantPane(messageCount: 2)
            defer { pane.close() }
            let last = try XCTUnwrap(service.conversations.last?.id)
            let before = BodyCounts.counts["ChatTabView", default: 0]
            service.activeConversationId = last
            pane.settle()
            built[count] = BodyCounts.counts["ChatTabView", default: 0] - before
            var times: [Double] = []
            for _ in 0..<12 {
                service.conversations[count - 1].title += "."
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                pane.host.layoutSubtreeIfNeeded()
                times.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6)
                pane.settle()
            }
            print("TABS", count, "built", built[count]!, "redraw ms", times.sorted()[6])
        }
        XCTAssertGreaterThan(built[20]!, 0, "the strip was never drawn")
        XCTAssertEqual(built[500], built[20])
    }
    #endif
}
