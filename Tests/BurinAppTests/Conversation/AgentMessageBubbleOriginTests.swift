//
//  AgentMessageBubbleOriginTests.swift
//  BurinAppTests
//
//  #6632 item 6: Burin's own notices used to render through the assistant
//  branch, sparkle avatar and all, so a failure looked exactly like a reply.
//

import BurinCore
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class AgentMessageBubbleOriginTests: XCTestCase {
    private func bubble(origin: ChatEntryOrigin, text: String = "Quick steer could not be queued.") -> AgentMessageBubble {
        AgentMessageBubble(
            entry: ChatEntry(
                kind: .assistantText,
                text: text,
                origin: origin,
                stream: .activity
            )
        )
    }

    private func systemImages(in view: some View) throws -> [String] {
        try view.inspect().findAll(ViewType.Image.self).compactMap { try? $0.actualImage().name() }
    }

    func testSystemNoticeDoesNotWearTheAssistantAvatar() throws {
        let images = try systemImages(in: bubble(origin: .system))
        XCTAssertFalse(images.contains("sparkles"), "system notice still renders as a model reply: \(images)")
        XCTAssertTrue(images.contains("info.circle"), "system notice has no affordance of its own: \(images)")
    }

    func testModelRepliesKeepTheAssistantAvatar() throws {
        let images = try systemImages(in: bubble(origin: .transcript, text: "Here is the fix."))
        XCTAssertTrue(images.contains("sparkles"), "model reply lost its avatar: \(images)")
        XCTAssertFalse(images.contains("info.circle"), "model reply picked up the notice glyph: \(images)")
    }

    func testAMessageThatWasNotSentSaysSoAndCanBeSentAgain() throws {
        var entry = ChatEntry(kind: .userMessage, text: "Hello", origin: .ideUser, stream: .conversation)
        entry.isUnsent = true
        var retries = 0
        let view = AgentMessageBubble(entry: entry, missingReply: L10n.Chat.notSent, onRetryUnsent: { retries += 1 })
        XCTAssertNoThrow(try view.inspect().find(text: L10n.Chat.notSent))
        try view.inspect().find(button: L10n.Chat.sendAgain).tap()
        XCTAssertEqual(retries, 1)
    }

    func testSystemNoticeStillRendersItsText() throws {
        let view = bubble(origin: .system)
        let texts = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(
            texts.contains("Quick steer could not be queued."),
            "notice text went missing: \(texts)"
        )
    }
}
