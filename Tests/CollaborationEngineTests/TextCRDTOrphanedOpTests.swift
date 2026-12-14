import XCTest
@testable import CollaborationEngine

/// Coverage for integrating a remote op whose `originLeft` anchor is absent on
/// this replica — e.g. a delta relayed from an independently-built replica.
/// Such an orphaned op must be placed sensibly (bounded by `originRight`),
/// not silently dropped at the document start.
final class TextCRDTOrphanedOpTests: XCTestCase {

    func testOrphanedAppendLandsAtTailNotHead() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Both replicas independently produce the same visible text, so the
        // characters have different OpIds on each side.
        _ = alice.insert(at: 0, text: "hello")
        _ = bob.insert(at: 0, text: "hello")

        // Alice appends. The op's originLeft is alice's own 'o', which bob has
        // never seen; its originRight is nil (an append).
        let append = alice.insert(at: 5, text: " world")
        let changes = bob.applyRemote(append)

        XCTAssertEqual(bob.text, "hello world", "an orphaned append must land at the tail, not the head")
        XCTAssertTrue(
            changes.contains { change in
                if case .insert(_, let text) = change { return text == " world" }
                return false
            },
            "the orphaned op must still emit an insert change (diff path), not be dropped"
        )
    }

    func testOrphanedOpIsNotDropped() {
        // Regression guard: the orphaned op must integrate (and stay visible),
        // never be buffered indefinitely waiting for an anchor that will never
        // arrive.
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))
        _ = alice.insert(at: 0, text: "abc")
        _ = bob.insert(at: 0, text: "abc")

        let op = alice.insert(at: 3, text: "Z")
        _ = bob.applyRemote(op)

        XCTAssertTrue(bob.text.contains("Z"), "the orphaned op's content must be present")
        XCTAssertEqual(bob.text, "abcZ")
    }
}
