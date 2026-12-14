//
//  SupervisionEventTests.swift
//  BurinCoreTests
//
//  Verifies the supervision-event surface introduced for policy-hook decisions:
//  - SupervisionEventEntry is forgiving of unknown wire `kind` values
//  - TranscriptStore appends supervision events as a distinct variant
//  - Subscribers see the entry alongside other transcript mutations
//

import XCTest
@testable import BurinCore

final class SupervisionEventTests: XCTestCase {

    func testForgivingKindFallsBackToRequested() {
        let event = SupervisionEventEntry(
            rawKind: "totally_new_kind",
            toolName: "run",
            toolCallId: "tc1",
            reason: "future hook"
        )
        XCTAssertEqual(event.kind, .requested)
        XCTAssertEqual(event.toolName, "run")
        XCTAssertEqual(event.toolCallId, "tc1")
    }

    func testRecognizedKindRoundTrips() {
        let event = SupervisionEventEntry(
            rawKind: "denied",
            toolName: "run",
            reason: "deny pattern matched",
            labels: ["destructive"]
        )
        XCTAssertEqual(event.kind, .denied)
        XCTAssertEqual(event.labels, ["destructive"])
    }

    func testStoreAppendsSupervisionEventAsDistinctEntry() {
        let store = TranscriptStore()
        let event = SupervisionEventEntry(
            kind: .denied,
            toolName: "run",
            toolCallId: "tc99",
            reason: "User denied run"
        )
        store.apply(.appendSupervisionEvent(event))

        XCTAssertEqual(store.count, 1)
        guard case .supervisionEvent(let stored) = store.entries[0] else {
            return XCTFail("expected supervision event entry")
        }
        XCTAssertEqual(stored.kind, .denied)
        XCTAssertEqual(stored.toolCallId, "tc99")
    }

    func testSupervisionEventReceivedBySubscribers() async {
        let store = TranscriptStore()
        let event = SupervisionEventEntry(
            kind: .granted,
            toolName: "edit_file",
            reason: "Approved by user"
        )

        let capture = MutexBox(initialState: [TranscriptStoreEvent]())
        let stream = store.subscribe()
        let task = Task {
            for await event in stream {
                let count = capture.withLock { events -> Int in
                    events.append(event)
                    return events.count
                }
                if count >= 1 { break }
            }
        }
        store.apply(.appendSupervisionEvent(event))
        await task.value

        let captured = capture.withLock { $0 }
        XCTAssertEqual(captured.count, 1)
        if case .appended(.supervisionEvent(let received)) = captured[0] {
            XCTAssertEqual(received.kind, .granted)
        } else {
            XCTFail("expected .appended(.supervisionEvent), got \(captured[0])")
        }
    }

    func testSupervisionAndToolCallIdsDoNotCollide() {
        // Compound id prefixes are different so a tool call and a
        // supervision event with the same UUID/string don't share a
        // slot in the index.
        let store = TranscriptStore()
        let id = UUID()
        store.apply(.beginToolCall(
            toolCallId: id.uuidString,
            name: "run",
            kind: .execute,
            lifecycle: .executing,
            startedAt: Date()
        ))
        store.apply(.appendSupervisionEvent(
            SupervisionEventEntry(id: id, kind: .denied, toolName: "run", reason: "x")
        ))
        XCTAssertEqual(store.count, 2)
    }
}
