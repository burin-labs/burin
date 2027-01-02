//
//  ConversationStreamingTests.swift
//  BurinAppTests
//
//  What a streaming reply redraws, what it finally shows, and where it leaves
//  the reader, all through the mounted assistant pane.
//

import AppKit
import SwiftUI
import XCTest
@testable import BurinApp

@MainActor
final class ConversationStreamingTests: XCTestCase {
    private let steps = 30

    // MARK: What redraws

    func testStreamedTextRedrawsOnlyItsOwnRow() throws {
        let pane = try MountedAssistantPane(messageCount: 40)
        defer { pane.close() }
        pane.beginReply()
        pane.stream("First words")
        pane.settle()
        var windowUpdates = 0
        let observation = pane.manager.objectWillChange.sink { windowUpdates += 1 }
        defer { observation.cancel() }

        let run = try pane.steps(steps) { pane.stream(" and more \($0)") }

        XCTAssertGreaterThanOrEqual(run.count(.messageRow), steps, "the reply redraws per flush")
        XCTAssertEqual(run.count(.transcript), 0, "\(run)")
        XCTAssertEqual(run.count(.panel), 0, "\(run)")
        XCTAssertEqual(windowUpdates, 0, "\(run)")
        XCTAssertEqual(pane.replyText, "First words" + (0..<run.all).map { " and more \($0)" }.joined())
        XCTAssertEqual(pane.manager.entries.last?.text, pane.replyText, "history and export read the same text")
    }

    func testFinishedParagraphsAndCodeAreNotProcessedAgain() throws {
        let pane = try MountedAssistantPane(messageCount: 2)
        defer { pane.close() }
        pane.beginReply()
        let tag = UUID().uuidString
        pane.stream("One \(tag)\n\nTwo \(tag)\n\n```swift\nlet a = \"\(tag)\"\n```\n\nThree")
        pane.settle()
        ConversationRenderDiagnostics.reset()

        for index in 0..<5 {
            pane.stream(" \(tag)\(index)")
            pane.settle(passes: 2)
        }

        XCTAssertEqual(ConversationRenderDiagnostics.count(.markdownParse), 5, "only the growing paragraph")
        XCTAssertEqual(ConversationRenderDiagnostics.count(.highlight), 0)
    }

    func testTypingRedrawsTheComposerOnly() throws {
        let pane = try MountedAssistantPane(messageCount: 40)
        defer { pane.close() }
        pane.type("a")
        pane.settle()

        let run = try pane.steps(steps) { _ in pane.type("b") }

        XCTAssertEqual(run.count(.transcript), 0, "\(run)")
        XCTAssertEqual(run.count(.panel), 0, "\(run)")
        XCTAssertTrue(pane.composerShows("a" + String(repeating: "\nb", count: run.all)), "the draft must still reach the field")
    }

    // MARK: What it finally shows

    /// The same reply, streamed three characters at a time and loaded whole,
    /// must draw the same pixels.
    func testStreamedReplyDrawsTheSameAsTheWholeReply() throws {
        let replies = [
            "unclosed fence": "Before\n\n```swift\nlet x = 1\nfunc y() {}",
            "lists": "1. one\n2. two\n   - nested **bold**\n3. three\n\n- a\n- b\n\ntail",
            "table": "Intro\n\n| A | B |\n| --- | --- |\n| `x` | [l](https://example.com) |\n| y | z |\n\nAfter",
            "split link": "See [the long guide](https://example.com/a/b?c=d) and *emphasis* and `code`.",
            "sections": "## First\n\ntext\n\n## Second\n\n```\nplain\n```\n\nmore",
            "think": "<think>hidden</think>Shown\n\nrest"
        ]
        for (name, reply) in replies.sorted(by: { $0.key < $1.key }) {
            let streamed = try MountedAssistantPane(messageCount: 2)
            defer { streamed.close() }
            streamed.beginReply()
            for chunk in AssistantPaneFixture.chunks(of: reply, count: reply.count / 3) {
                streamed.stream(chunk)
                streamed.settle(passes: 1)
            }
            streamed.finishReply()
            streamed.waitForAnimations()

            let whole = try MountedAssistantPane(messageCount: 2)
            defer { whole.close() }
            whole.beginReply(text: reply, isStreaming: false)
            whole.finishReply()
            whole.waitForAnimations()

            let expected = try whole.transcriptImage()
            XCTAssertEqual(try streamed.transcriptImage(), expected, name)
            streamed.manager.tree.updateEntry(id: streamed.replyID) { $0.text = "different" }
            streamed.settle()
            XCTAssertNotEqual(try streamed.transcriptImage(), expected, "\(name): the comparison must be able to fail")
        }
    }

    // MARK: Where it leaves the reader

    func testAGrowingReplyStaysInViewForAReaderAtTheEnd() throws {
        let pane = try MountedAssistantPane(messageCount: 60)
        defer { pane.close() }
        XCTAssertLessThan(try pane.distanceFromEnd(), 1, "a conversation opens at its end")
        pane.beginReply()
        let before = try pane.offset()
        for chunk in AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(), count: 30) {
            pane.stream(chunk)
            pane.settle(passes: 2)
            XCTAssertLessThan(try pane.distanceFromEnd(), 1)
        }
        XCTAssertGreaterThan(try pane.offset(), before + 1_000, "the reply must have outgrown the pane")
        pane.finishReply()
        pane.settle()
        XCTAssertLessThan(try pane.distanceFromEnd(), 1)
    }

    /// On a busy Mac the main queue can lag many frames behind, and a chat must be
    /// at its end in all of them. An async test runs on that queue itself, so
    /// nothing queued there can run before it ends.
    func testAChatOpensAtItsEndWhileTheMainQueueIsHeldUp() async throws {
        var queueRan = false
        DispatchQueue.main.async { queueRan = true }
        for shown in [0, 1, 4, 30] {
            let pane = try MountedAssistantPane(messageCount: shown)
            defer { pane.close() }
            pane.manager.entries = AssistantPaneFixture.history(60)
            pane.settle()
            XCTAssertGreaterThan(try pane.offset(), 1_000, "the other chat must be on screen")
            XCTAssertLessThan(abs(try pane.distanceFromEnd()), 1, "opened after a chat of \(shown) messages")
        }
        XCTAssertFalse(queueRan, "the queue was not held up, so this proves nothing")
    }

    func testAReaderWhoScrolledUpIsNeverMoved() throws {
        let pane = try MountedAssistantPane(messageCount: 60)
        defer { pane.close() }
        pane.beginReply()
        pane.stream(String(AssistantPaneFixture.longReply().prefix(2_000)))
        pane.settle()
        try pane.scrollUp(by: 600)
        pane.settle()
        XCTAssertFalse(try pane.follower().isFollowing)
        let reading = try pane.offset()

        for chunk in AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(), count: 20) {
            pane.stream(chunk)
            pane.settle(passes: 2)
        }
        pane.manager.transcriptStore.apply(.beginToolCall(
            toolCallId: "read-1", name: "read", kind: .read, lifecycle: .executing, startedAt: Date()
        ))
        pane.settle()
        pane.finishReply()
        NotificationCenter.default.post(name: .agentTurnCompleted, object: nil)
        pane.settle()
        XCTAssertEqual(try pane.offset(), reading, accuracy: 1)
        XCTAssertGreaterThan(try pane.distanceFromEnd(), 600)

        try pane.follower().follow()
        pane.settle()
        XCTAssertLessThan(try pane.distanceFromEnd(), 1, "jump to latest")
        XCTAssertTrue(try pane.follower().isFollowing)
    }

    func testJumpsReachMessagesFarOffScreen() throws {
        AccessibilityProbe.enable()
        let pane = try MountedAssistantPane(messageCount: 300)
        defer { pane.close() }
        let entries = pane.manager.entries
        let targets = [0: "Question 0:", 151: "Answer 151.", 299: "Answer 299.", 40: "Question 40:"]
        for index in [0, 151, 299, 40] {
            try pane.jump(to: entries[index])
            try pane.waitUntilListRests()
            let words = try pane.visibleWords()
            XCTAssertEqual(targets.filter { words.contains($0.value) }.map(\.key), [index], words)
        }
        try pane.follower().follow()
        try pane.waitUntilListRests()
        XCTAssertTrue(try pane.visibleWords().contains("Answer 299"))
        XCTAssertLessThan(abs(try pane.distanceFromEnd()), 2)
    }

    /// SCRATCH. What is drawn when the visible area changes its height.
    func testWhatIsDrawnAtTheEnd() throws {
        let log = ProcessInfo.processInfo.environment["BURIN_JUMP_LOG"]
        var pictures = 0
        func look(_ pane: MountedAssistantPane, _ name: String, wants: Int? = nil) throws {
            let list = try pane.scrollView()
            let words = try MountedAssistantPane.words(in: list)
            let seen = (0..<300).filter { words.contains($0 % 2 == 0 ? "Question \($0):" : "Answer \($0).") }
            var verdict = seen.isEmpty ? "EMPTY" : "ok"
            if let wants, !seen.isEmpty, !words.contains(wants % 2 == 0 ? "Question \(wants)" : "Answer \(wants)") { verdict = "WRONG" }
            let offset = Int(try pane.offset())
            let visible = Int(list.contentView.bounds.height)
            let height = Int(list.documentView?.frame.height ?? -1)
            let first = seen.first ?? -1
            let last = seen.last ?? -1
            FileHandle.standardError.write(Data("SEE \(verdict) \(name): \(first)-\(last) at \(offset) of \(height) visible \(visible)\n".utf8))
            if verdict != "ok", pictures < 4, let log {
                pictures += 1
                try pane.transcriptImage().write(to: URL(fileURLWithPath: "\(log)-\(pictures).png"))
            }
        }
        let small = CGSize(width: 420, height: 760)
        let changes: [(String, CGSize, CGSize)] = [
            ("45 lower", small, CGSize(width: 420, height: 715)),
            ("45 higher", small, CGSize(width: 420, height: 805)),
            ("drawn again", small, small)
        ]
        for away in ["jump", "scroll", "stay"] {
            for (change, before, after) in changes {
                let pane = try MountedAssistantPane(messageCount: 300, size: before)
                // The pane's own late reports come first, so only this test's change is left.
                for _ in 0..<12 { pane.waitForAnimations() }
                switch away {
                case "jump": try pane.jump(to: pane.manager.entries[40])
                case "scroll": try pane.scrollUp(by: 15_000)
                default: break
                }
                try pane.waitUntilListRests()
                let wants = away == "jump" ? 40 : away == "stay" ? 299 : nil
                try look(pane, "\(away), before", wants: wants)
                pane.show(after)
                try pane.waitUntilListRests()
                try look(pane, "\(away), \(change)", wants: wants)
                try pane.follower().follow()
                try pane.waitUntilListRests()
                try look(pane, "\(away), \(change), then the end", wants: 299)
                try pane.jump(to: pane.manager.entries[299])
                try pane.waitUntilListRests()
                try look(pane, "\(away), \(change), the end, then a jump to 299", wants: 299)
                pane.close()
            }
        }
    }

    func testScrollingBackToTheEndOrSendingAMessageFollowsAgain() throws {
        let pane = try MountedAssistantPane(messageCount: 60)
        defer { pane.close() }
        try pane.scrollUp(by: 400)
        pane.settle()
        XCTAssertFalse(try pane.follower().isFollowing)
        try pane.scrollUp(by: -10_000)
        pane.settle()
        XCTAssertTrue(try pane.follower().isFollowing)

        try pane.scrollUp(by: 400)
        pane.settle()
        XCTAssertFalse(try pane.follower().isFollowing)
        pane.manager.tree.append(
            entry: ChatEntry(kind: .userMessage, text: "Next question", origin: .ideUser, stream: .conversation),
            parentId: nil
        )
        pane.settle()
        XCTAssertLessThan(try pane.distanceFromEnd(), 1)
    }
}
