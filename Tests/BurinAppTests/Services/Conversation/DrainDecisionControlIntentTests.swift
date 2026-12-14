//
//  DrainDecisionControlIntentTests.swift
//  BurinAppTests
//

@testable import BurinApp
import XCTest

@MainActor
final class DrainDecisionControlIntentTests: XCTestCase {
    func testOverrideIntentRoundTripsThroughNotificationPayload() {
        let intent = DrainDecisionControlIntent(
            kind: .override,
            pipelineId: "pipeline-1",
            itemId: "worker-1",
            itemSummary: "review worker",
            originalAction: "resume",
            requestedAction: "cancel"
        )

        XCTAssertEqual(DrainDecisionControlIntent.from(userInfo: intent.asUserInfo), intent)
    }

    func testUndoIntentCarriesOriginalActionWithoutRequestedAction() {
        let intent = DrainDecisionControlIntent(
            kind: .undo,
            pipelineId: "pipeline-1",
            itemId: "worker-1",
            itemSummary: "review worker",
            originalAction: "cancel",
            requestedAction: nil
        )

        let recovered = DrainDecisionControlIntent.from(userInfo: intent.asUserInfo)
        XCTAssertEqual(recovered, intent)
        XCTAssertNil(recovered?.requestedAction)
    }
}
