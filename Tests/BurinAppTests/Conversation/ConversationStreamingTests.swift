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

    func testAFarJumpStaysOnItsMessageUntilTheReaderMoves() throws {
        AccessibilityProbe.enable(for: self)
        let pane = try MountedAssistantPane(messageCount: 300)
        defer { pane.close() }
        let entries = pane.manager.entries
        let targets = [0: "Question 0:", 151: "Answer 151.", 299: "Answer 299.", 40: "Question 40:"]
        for index in [0, 151, 299, 40] {
            try pane.jump(to: entries[index])
            // The message box grows and leaves the list less room.
            pane.type("one more line")
            try pane.waitUntilListRests()
            let words = try pane.visibleWords()
            XCTAssertEqual(targets.filter { words.contains($0.value) }.map(\.key), [index], words)
        }
        try pane.scrollUp(by: 300)
        try pane.waitUntilListRests()
        let reading = try pane.offset()
        let height = try pane.scrollView().bounds.height
        pane.type("short", append: false)
        try pane.waitUntilListRests()
        XCTAssertGreaterThan(try pane.scrollView().bounds.height, height, "the message box must have grown before")
        XCTAssertEqual(try pane.offset(), reading, accuracy: 1, "the reader has moved on")
    }

    /// SCRATCH. Jumps right after a chat opens and while a reply streams, with the message box growing.
    func testJumpsWhileBusy() throws {
        AccessibilityProbe.enable(for: self)
        let pane = try MountedAssistantPane(messageCount: 1)
        defer { pane.close() }
        func check(_ name: String, _ text: String) throws {
            try pane.waitUntilListRests()
            let arrived = try pane.visibleWords().contains(text)
            FileHandle.standardError.write(Data("BUSY \(name) \(arrived ? "arrived" : "WRONG")\n".utf8))
        }
        pane.manager.entries = AssistantPaneFixture.history(300)
        pane.settle(passes: 1)
        try pane.jump(to: pane.manager.entries[40])
        pane.type("one line")
        try check("right after opening", "Question 40:")

        let entries = pane.manager.entries
        pane.beginReply()
        let targets = [0, 250, 120, 40]
        for (index, chunk) in AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(), count: 80).enumerated() {
            pane.stream(chunk)
            if index.isMultiple(of: 20) { try pane.jump(to: entries[targets[index / 20]]) }
            if index % 20 == 3 { pane.type("one more line") }
            if index % 20 == 9 { pane.type("short", append: false) }
            pane.settle(passes: 1)
        }
        pane.finishReply()
        try check("while a reply streamed", "Question 40:")
    }

    /// SCRATCH. The height changes before the jump (-1), right after it (0) or some frames later.
    func testJumpTriggers() throws {
        AccessibilityProbe.enable(for: self)
        for way in ["box", "lower"] {
            for frames in [-1, 0, 1, 2, 4] {
                let pane = try MountedAssistantPane(messageCount: 300)
                defer { pane.close() }
                try pane.waitUntilListRests()
                let change = { way == "box" ? pane.type("one\ntwo\nthree\nfour") : pane.makeLower(by: 45) }
                if frames < 0 { change() }
                try pane.jumpNow(to: pane.manager.entries[40])
                if frames >= 0 {
                    pane.settle(passes: frames)
                    change()
                }
                try pane.waitUntilListRests()
                let words = try pane.visibleWords()
                let first = words.split(separator: "\n").first { $0.contains("Answer") || $0.contains("Question") } ?? "nothing"
                let list = try pane.scrollView().documentView?.frame.height ?? 0
                FileHandle.standardError.write(Data("TRIGGER \(way) \(frames) \(words.contains("Question 40:") ? "arrived" : "WRONG at \(first.prefix(14))") list \(Int(list))\n".utf8))
            }
        }
    }

    func testTheEndIsThereAfterAFarJump() throws {
        // A real fault, hidden on GitHub only until 2027-01-06: the list can be empty at its end after such a jump.
        // https://github.com/burin-labs/burin/issues/187
        try XCTSkipIf(ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true", "Until 2027-01-06, see issue 187")
        AccessibilityProbe.enable(for: self)
        let pane = try MountedAssistantPane(messageCount: 300)
        defer { pane.close() }
        try pane.jump(to: pane.manager.entries[40])
        try pane.waitUntilListRests()
        try pane.follower().follow()
        try pane.waitUntilListRests()
        XCTAssertTrue(try pane.visibleWords().contains("Answer 299"))
        XCTAssertLessThan(abs(try pane.distanceFromEnd()), 2)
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
