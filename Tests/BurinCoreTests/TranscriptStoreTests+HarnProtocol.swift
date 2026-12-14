import XCTest
@testable import BurinCore

extension TranscriptStoreTests {
    func testHarnAgentEventParsesObservationalSessionHealth() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "sessionId": .string("session-1"),
            "kind": .string("session_health"),
            "schema_version": .int(1),
            "iteration": .null,
            "turn": .object([:]),
            "rolling": .object([:]),
            "heuristics": .object([:])
        ])))
        XCTAssertEqual(event.kind, .sessionHealth)
        XCTAssertEqual(event.sessionId, "session-1")
        XCTAssertNil(event.iteration)
        XCTAssertEqual(event.metadata["turn"], .object([:]))
        XCTAssertFalse(event.displayTitle.isEmpty)
        XCTAssertNil(event.bannerMessage)
        XCTAssertNil(event.reviewActivity)
        XCTAssertNil(event.compositionRunEntry)
        XCTAssertFalse(event.terminal)
    }
}
