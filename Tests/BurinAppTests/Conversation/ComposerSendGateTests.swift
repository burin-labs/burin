import XCTest
@testable import BurinApp
@testable import BurinCore

final class ComposerSendGateTests: XCTestCase {
    func testCloudRunDisablesEditingButLocalRunAllowsIt() {
        XCTAssertFalse(ComposerSendGate.canEditInput(isProcessing: true, canSteerActiveRun: false))
        XCTAssertTrue(ComposerSendGate.canEditInput(isProcessing: true, canSteerActiveRun: true))
        XCTAssertTrue(ComposerSendGate.canEditInput(isProcessing: false, canSteerActiveRun: false))
    }

    func testADraftCanSendWhenReadinessHasNotEvaluatedYet() {
        XCTAssertTrue(
            ComposerSendGate.canSend(
                isProcessing: false,
                hasDraft: true,
                readinessHasEvaluated: false,
                readinessBlocks: false
            )
        )
    }

    func testABlockerDisablesSendAfterEvaluation() {
        XCTAssertFalse(
            ComposerSendGate.canSend(
                isProcessing: false,
                hasDraft: true,
                readinessHasEvaluated: true,
                readinessBlocks: true
            )
        )
    }

    func testAnEmptyDraftCannotBeSubmittedWhileATurnIsRunning() {
        XCTAssertFalse(
            ComposerSendGate.canSend(
                isProcessing: true,
                hasDraft: false,
                readinessHasEvaluated: true,
                readinessBlocks: true
            )
        )
    }

    func testSteeringDraftCanSendEvenWhenReadinessWouldBlockANewTurn() {
        XCTAssertTrue(
            ComposerSendGate.canSend(
                isProcessing: true,
                hasDraft: true,
                readinessHasEvaluated: true,
                readinessBlocks: true
            )
        )
    }

    func testReadinessBlocksOnlyAfterTheFirstEvaluation() {
        let blocked = ReadinessReport(findings: [
            ReadinessFinding(
                check: .providerCatalog,
                outcome: .blocked(
                    ReadinessBlocker(
                        cause: .providerCatalogUnavailable,
                        summary: "catalog missing",
                        remedy: "rebuild"
                    )
                )
            )
        ])
        XCTAssertFalse(ComposerSendGate.readinessBlocksSend(hasEvaluated: false, report: blocked))
        XCTAssertTrue(ComposerSendGate.readinessBlocksSend(hasEvaluated: true, report: blocked))
        XCTAssertFalse(ComposerSendGate.readinessBlocksSend(hasEvaluated: true, report: .ready))
    }
}
