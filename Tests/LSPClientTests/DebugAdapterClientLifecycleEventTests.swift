import XCTest
@testable import LSPClient

final class DebugAdapterClientLifecycleEventTests: XCTestCase {
    func testThreadsParserKeepsHarnLifecycleExtensions() {
        let threads = DebugAdapterClient.parseThreads([
            [
                "id": 1,
                "name": "main"
            ],
            [
                "id": 100,
                "name": "research-agent",
                "status": "running"
            ],
            [
                "id": 101,
                "name": "investigate-callers",
                "parentId": 100,
                "status": "suspended",
                "suspendReason": "waiting on review"
            ]
        ])

        XCTAssertEqual(threads.count, 3)
        XCTAssertEqual(threads[1].status, "running")
        XCTAssertEqual(threads[2].parentId, 100)
        XCTAssertEqual(threads[2].status, "suspended")
        XCTAssertEqual(threads[2].suspendReason, "waiting on review")
    }

    func testStoppedEventKeepsHarnFocusHints() async {
        let client = DebugAdapterClient()
        let exp = expectation(description: "stopped handler")
        await client.setStoppedHandler { event in
            XCTAssertEqual(event.reason, "suspend")
            XCTAssertEqual(event.threadId, 101)
            XCTAssertEqual(event.description, "waiting on review")
            XCTAssertEqual(event.allThreadsStopped, false)
            XCTAssertEqual(event.preserveFocusHint, true)
            exp.fulfill()
        }

        await client.handleMessage([
            "seq": 7,
            "type": "event",
            "event": "stopped",
            "body": [
                "reason": "suspend",
                "threadId": 101,
                "description": "waiting on review",
                "allThreadsStopped": false,
                "preserveFocusHint": true
            ] as [String: Any]
        ])

        await fulfillment(of: [exp], timeout: 1.0)
    }

    func testThreadAndContinuedEventsRouteToHandlers() async {
        let client = DebugAdapterClient()
        let threadExp = expectation(description: "thread handler")
        let continuedExp = expectation(description: "continued handler")

        await client.setThreadHandler { event in
            XCTAssertEqual(event.reason, "started")
            XCTAssertEqual(event.threadId, 100)
            threadExp.fulfill()
        }
        await client.setContinuedHandler { event in
            XCTAssertEqual(event.threadId, 100)
            XCTAssertEqual(event.allThreadsContinued, false)
            continuedExp.fulfill()
        }

        await client.handleMessage([
            "seq": 8,
            "type": "event",
            "event": "thread",
            "body": [
                "reason": "started",
                "threadId": 100
            ] as [String: Any]
        ])
        await client.handleMessage([
            "seq": 9,
            "type": "event",
            "event": "continued",
            "body": [
                "threadId": 100,
                "allThreadsContinued": false
            ] as [String: Any]
        ])

        await fulfillment(of: [threadExp, continuedExp], timeout: 1.0)
    }
}
