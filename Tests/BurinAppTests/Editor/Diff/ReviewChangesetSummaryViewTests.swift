import BurinCore
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class ReviewChangesetSummaryViewTests: XCTestCase {
    private func makeChangeset() throws -> HarnReviewChangeset {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "sessionId": .string("s1"),
            "kind": .string("typed_checkpoint"),
            "checkpoint": .object([
                "schema": .string("harn.review_changeset.v1"),
                "status": .string("ok"),
                "counts": .object([
                    "files_structural": .int(1),
                    "files_reshaped_only": .int(0),
                    "files_degraded": .int(0),
                    "symbols_added": .int(0),
                    "symbols_removed": .int(0),
                    "symbols_moved": .int(0),
                    "symbols_renamed": .int(0),
                    "signatures_changed": .int(1),
                    "exported_signatures_changed": .int(1)
                ]),
                "changes": .array([
                    .object([
                        "kind": .string("signature_changed"),
                        "after": .object([
                            "name": .string("greet"),
                            "kind": .string("function"),
                            "path": .string("src/lib.rs"),
                            "line": .int(1),
                            "signature": .string("fn greet(name: &str, loud: bool)")
                        ])
                    ])
                ]),
                "candidate_callers": .array([
                    .object([
                        "symbol_name": .string("greet"),
                        "relation": .string("CALLS"),
                        "match_kind": .string("name_matched_call"),
                        "precision": .string("heuristic"),
                        "callers": .array([
                            .object([
                                "path": .string("src/main.rs"),
                                "line": .int(3),
                                "signature": .string("greet(\"Burin\", true)")
                            ])
                        ])
                    ])
                ])
            ])
        ])))
        return try XCTUnwrap(event.reviewChangeset)
    }

    func testNamesSignatureChangeAndShowsHeuristicCallerSite() throws {
        let changeset = try makeChangeset()
        let view = try ReviewChangesetSummaryView(changeset: changeset).inspect()

        XCTAssertNoThrow(try view.find(text: "• signature changed: function greet"))
        XCTAssertNoThrow(try view.find(text: "1 candidate caller, name-matched CALLS heuristic"))
        XCTAssertNoThrow(try view.find(text: "↳ greet → src/main.rs:3 greet(\"Burin\", true)"))
    }

    func testBeginningReviewTurnClearsPriorChangeset() throws {
        let manager = PendingEditsManager.shared
        manager.reviewChangeset = try makeChangeset()

        manager.beginReviewTurn()

        XCTAssertNil(manager.reviewChangeset)
    }
}
