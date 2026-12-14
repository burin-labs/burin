//
//  RestoreOrchestrationTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class RestoreOrchestrationTests: XCTestCase {
    func testFilesOnlyModeDoesNotTouchTranscriptPrimitive() {
        XCTAssertTrue(RestoreMode.files.restoresFiles)
        XCTAssertFalse(RestoreMode.files.truncatesConversation)
    }

    func testConvoOnlyModeDoesNotTouchFilesPrimitive() {
        XCTAssertFalse(RestoreMode.convo.restoresFiles)
        XCTAssertTrue(RestoreMode.convo.truncatesConversation)
    }

    func testBothModeAppliesBothPrimitives() {
        XCTAssertTrue(RestoreMode.both.restoresFiles)
        XCTAssertTrue(RestoreMode.both.truncatesConversation)
    }

    func testTranscriptPrefixBeforeToolCallCountsHarnMessagesOnly() {
        let store = TranscriptStore()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let assistantId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

        store.apply(.appendUserMessage(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            text: "inspect",
            createdAt: date
        ))
        store.apply(.beginAssistantText(id: assistantId, initial: "I'll inspect.", createdAt: date))
        store.apply(.finishAssistantText(id: assistantId))
        store.apply(.beginToolCall(
            toolCallId: "edit-1",
            name: "edit",
            kind: .edit,
            lifecycle: .completed,
            startedAt: date
        ))
        store.apply(.appendUserMessage(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            text: "continue",
            createdAt: date
        ))
        store.apply(.beginToolCall(
            toolCallId: "run-1",
            name: "run",
            kind: .execute,
            lifecycle: .completed,
            startedAt: date
        ))

        XCTAssertEqual(store.messageCount(beforeToolCall: "edit-1"), 2)
        XCTAssertEqual(store.messageCount(beforeToolCall: "run-1"), 3)
        XCTAssertNil(store.messageCount(beforeToolCall: "missing"))
    }

}
