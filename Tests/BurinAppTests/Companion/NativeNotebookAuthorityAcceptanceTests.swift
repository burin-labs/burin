import Foundation
import XCTest
@testable import BurinApp
@testable import BurinCore

extension NativeNotebookAcceptanceTests {
    func testAutomaticRequestStartsAnEditingTurnWithoutAnInferredPlan() async throws {
        let project = try makeProject()
        let manager = try await makeManager(project)
        defer { manager.cancelCurrentOperation() }
        try configureApprovedFixture(project: project, manager: manager, output: "automatic", question: false)
        manager.pendingPlanApproval = false
        manager.setAssistantAccess(.automatic)

        XCTAssertTrue(manager.startTurn("Write notes.txt containing automatic.", images: [], contentBlocks: []))
        try await waitUntil("the Automatic editing turn") { !manager.admittingTurn && !manager.isProcessing }
        XCTAssertEqual(manager.acceptedAssistantTurn?.authority, .automatic)
        XCTAssertFalse(manager.entries.contains { $0.kind == .plannerPlan })
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("notes.txt"), encoding: .utf8), "automatic")
    }
}
