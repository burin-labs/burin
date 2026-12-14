import CollaborationEngine
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class FlowConflictViewTests: XCTestCase {
    func testConflictViewExposesKeyboardFirstResolutionActions() throws {
        var resolvedKind: FlowConflictResolutionKind?
        let view = FlowConflictView(
            conflict: makeConflict(),
            isPending: false,
            onResolve: { resolvedKind = $0 }
        )

        XCTAssertNoThrow(
            try view.inspect().find(viewWithAccessibilityIdentifier: "flow.conflict.accept_a")
        )
        XCTAssertNoThrow(
            try view.inspect().find(viewWithAccessibilityIdentifier: "flow.conflict.accept_b")
        )
        XCTAssertNoThrow(
            try view.inspect().find(viewWithAccessibilityIdentifier: "flow.conflict.accept_both")
        )
        XCTAssertNoThrow(
            try view.inspect().find(viewWithAccessibilityIdentifier: "flow.conflict.manual_merge")
        )
        XCTAssertNoThrow(
            try view.inspect().find(viewWithAccessibilityIdentifier: "flow.conflict.defer_to_human")
        )

        let buttons = try view.inspect().findAll(ViewType.Button.self)
        XCTAssertEqual(buttons.count, 5)
        try buttons[2].tap()
        XCTAssertEqual(resolvedKind, .acceptBoth)
    }

    private func makeConflict() -> FlowConflict {
        FlowConflict(
            conflictId: "conflict-1",
            atomA: makeAtom(id: "a", persona: "ship-captain"),
            atomB: makeAtom(id: "b", persona: "archivist"),
            overlapKind: .nonOverlapping,
            suggestedResolutions: [
                FlowConflictSuggestedResolution(kind: .acceptBoth, isRecommended: true)
            ],
            summary: "Independent edits in the same section."
        )
    }

    private func makeAtom(id: String, persona: String) -> FlowSliceAtomEntry {
        FlowSliceAtomEntry(
            atomId: String(repeating: id, count: 64),
            sequence: 0,
            displayPath: "Sources/App/Router.swift",
            summary: "Changes route policy.",
            principal: "agent-\(id)",
            persona: persona,
            hunks: [
                FlowSliceDiffHunk(
                    oldStart: 10,
                    oldLines: 1,
                    newStart: 10,
                    newLines: 1,
                    lines: [
                        FlowSliceDiffLine(kind: .removed, text: "old", oldNumber: 10),
                        FlowSliceDiffLine(kind: .added, text: "new", newNumber: 10)
                    ]
                )
            ]
        )
    }
}
