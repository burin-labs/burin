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
    private var opened: Data?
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
        AccessibilityProbe.enable(for: self)
        let pane = try MountedAssistantPane(messageCount: 300)
        defer { pane.close() }
        try pane.waitUntilListRests()
        let opened = try pane.imageOfTheEnd()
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
        try pane.follower().follow()
        try pane.waitUntilListRests()
        XCTAssertEqual(try pane.imageOfTheEnd(), opened, "the end must look as it did when the chat was opened")

        try pane.jump(to: entries[40])
        try pane.waitUntilListRests()
        try pane.scrollUp(by: 300)
        try pane.waitUntilListRests()
        let reading = try pane.offset()
        let height = try pane.scrollView().bounds.height
        pane.type("short", append: false)
        try pane.waitUntilListRests()
        XCTAssertGreaterThan(try pane.scrollView().bounds.height, height, "the message box must have grown before")
        XCTAssertEqual(try pane.offset(), reading, accuracy: 1, "the reader has moved on")
    }

    /// SCRATCH. How far the newest row's lower edge is from the lower edge of the list, "none" when it isn't drawn.
    private func newest(_ pane: MountedAssistantPane) throws -> String {
        let now = try pane.imageOfTheEnd()
        if opened == nil { opened = now }
        return now == opened ? "as opened" : "other"
    }

    /// SCRATCH. What is drawn after going back to the end, in three ways of getting away from it.
    func testWhatIsDrawnAtTheEnd() throws {
        opened = nil
        let environment = ProcessInfo.processInfo.environment
        let way = environment["BURIN_JUMP"] ?? "probe"
        if way == "probe" { AccessibilityProbe.enable() }
        let pane = try MountedAssistantPane(messageCount: 300)
        defer { pane.close() }
        try pane.waitUntilListRests()
        _ = try newest(pane)
        var pictures = 0
        func look(_ name: String, wants: Int? = nil) throws -> Bool {
            let list = try pane.scrollView()
            let png = try pane.transcriptImage()
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: png))
            let ground = bitmap.colorAt(x: 2, y: 2)
            var drawn = 0, all = 0
            for x in stride(from: 0, to: bitmap.pixelsWide - 20, by: 3) {
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) {
                    all += 1
                    if bitmap.colorAt(x: x, y: y) != ground { drawn += 1 }
                }
            }
            let words = try MountedAssistantPane.words(in: list)
            let seen = (0..<300).filter { words.contains($0 % 2 == 0 ? "Question \($0):" : "Answer \($0).") }
            var arrived = true
            if wants != nil { arrived = drawn > 0 }
            let offset = Int(try pane.offset())
            let left = Int(try pane.distanceFromEnd())
            let height = Int(list.documentView?.frame.height ?? -1)
            let first = seen.first ?? -1
            let last = seen.last ?? -1
            let share = drawn * 1000 / max(all, 1)
            let verdict = arrived ? "ok" : "MISSING"
            var line = "SEE \(verdict) \(way) \(name): \(first)-\(last)"
            line += " drawn \(share)/1000 at \(offset) left \(left) of \(height) \(try newest(pane))\n"
            FileHandle.standardError.write(Data(line.utf8))
            if !arrived || pictures == 0, let log = environment["BURIN_JUMP_LOG"] {
                pictures += 1
                try png.write(to: URL(fileURLWithPath: "\(log)-\(arrived ? "ok" : "missing")-\(pictures).png"))
            }
            return arrived
        }
        func goBack(_ name: String) throws {
            try pane.follower().follow()
            try pane.waitUntilListRests()
            let arrived = try look("end after \(name)", wants: 299)
            if arrived { return }
            if way == "probe" {
                let told = try pane.visibleWords().contains("Answer 299")
                FileHandle.standardError.write(Data("SEE told to VoiceOver: \(told)\n".utf8))
            }
            for _ in 0..<6 { pane.waitForAnimations() }
            _ = try look("end, 3 seconds later", wants: 299)
            try pane.scrollUp(by: 40)
            try pane.waitUntilListRests()
            _ = try look("end, scrolled up by 40", wants: 299)
            try pane.scrollUp(by: 800)
            try pane.waitUntilListRests()
            _ = try look("end, scrolled up by 840")
            try pane.follower().follow()
            try pane.waitUntilListRests()
            _ = try look("end, pressed again", wants: 299)
        }
        if way == "reader" {
            for distance in [3_000, 9_000, 15_000, 24_000] as [CGFloat] {
                try pane.scrollUp(by: distance)
                try pane.waitUntilListRests()
                _ = try look("scrolled up by \(Int(distance))")
                try goBack("scrolling up by \(Int(distance))")
            }
            for _ in 0..<30 { try pane.scrollUp(by: 700) }
            _ = try look("scrolled up in 30 steps")
            try goBack("30 steps")
        } else {
            for index in [0, 151, 299, 40] {
                try pane.jump(to: pane.manager.entries[index])
                try pane.waitUntilListRests()
                if way == "probe" { _ = try pane.visibleWords() }
                _ = try look("jump to \(index)", wants: index)
            }
            try goBack("jumping to 40")
        }
    }

    /// SCRATCH. What both ways of staying at the end cost, in turns in one process.
    func testWhatBothWaysCost() throws {
        let before = TranscriptScrollFollower.always
        defer { TranscriptScrollFollower.always = before }
        for round in 0..<8 {
            for always in round.isMultiple(of: 2) ? [false, true] : [true, false] {
                TranscriptScrollFollower.always = always
                let pane = try MountedAssistantPane(messageCount: 1)
                let open = pane.mainThreadMilliseconds {
                    pane.manager.entries = AssistantPaneFixture.history(300)
                    pane.settle()
                }
                pane.beginReply()
                pane.settle()
                let flushes = AssistantPaneFixture.chunks(of: AssistantPaneFixture.longReply(), count: 200).map { chunk in
                    pane.mainThreadMilliseconds { pane.stream(chunk) }
                }.sorted()
                let left = try pane.distanceFromEnd()
                let all = flushes.reduce(0, +)
                let numbers = [open, all / Double(flushes.count), flushes[flushes.count / 2], flushes[flushes.count * 95 / 100], flushes.last ?? 0]
                let text = numbers.map { String(format: "%.2f", $0) }.joined(separator: " ")
                FileHandle.standardError.write(Data("COST \(always ? "message" : "height") open mean median p95 worst: \(text) left \(Int(left))\n".utf8))
                pane.close()
            }
        }
    }

    /// SCRATCH. What is drawn when the visible area changes its height.
    func testWhatIsDrawnWhenTheHeightChanges() throws {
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
            FileHandle.standardError.write(Data("SEE \(verdict) \(name): \(first)-\(last) at \(offset) of \(height) \(try newest(pane)) visible \(visible)\n".utf8))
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
                opened = nil
                _ = try newest(pane)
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
