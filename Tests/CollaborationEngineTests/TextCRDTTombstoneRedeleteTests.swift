import XCTest
@testable import CollaborationEngine

/// Regression test for a latent crash on the remote-delete path.
///
/// `deleteCharById` sent any located item with `length != 1` to
/// `splitAndDelete`, which does `Array(item.content)` and slices it by the
/// character offset. A fully-deleted *merged* tombstone (produced by
/// `mergeRight` during `gc`/`compactAllItems`) has `content == ""` but
/// `length > 1`, so slicing `contentChars[0..<charOffset]` trapped with
/// "Range out of bounds". It was reachable only on the remote path: a
/// concurrent site's delete of a character this replica already tombstoned is
/// not short-circuited by `hasAppliedDelete` (that site's counter is unseen),
/// so it reaches `deleteCharById` against the empty merged tombstone.
final class TextCRDTTombstoneRedeleteTests: XCTestCase {

    /// Build a replica holding a single fully-deleted length-2 tombstone
    /// `(a:2, a:3)` via a real delete + `gc`/compaction sequence, then apply a
    /// concurrent remote delete of the interior character `a:3`.
    func testRemoteDeleteOfInteriorCharInMergedTombstoneDoesNotCrash() {
        // Author "a" writes "abc"; peer "c" appends "Q" anchored on a:3.
        var author = TextCRDT(site: SiteID("a"))
        let insertAbc = author.insert(at: 0, text: "abc") // ids a:1, a:2, a:3

        var carol = TextCRDT(site: SiteID("c"))
        _ = carol.applyRemote(insertAbc)
        let insertQ = carol.insert(at: 3, text: "Q") // c:2, originLeft = a:3
        _ = author.applyRemote(insertQ)

        // Author deletes "abc"; peer "c" deletes "Q".
        let deleteAbc = author.delete(at: 0, length: 3) // DeleteTarget(a:1, count 3)
        _ = carol.applyRemote(deleteAbc)
        let deleteQ = carol.delete(at: 0, length: 1) // DeleteTarget(c:2, count 1)

        // Replica under test sees every op above, then GCs. The safe vector
        // covers a:1, a:2 and Q but not a:3 (referenced as Q's origin), so gc
        // removes a:1 and the Q tombstone and compaction merges a:2+a:3 into one
        // length-2 tombstone with empty content.
        var doc = TextCRDT(site: SiteID("z"))
        _ = doc.applyRemote(insertAbc)
        _ = doc.applyRemote(insertQ)
        _ = doc.applyRemote(deleteAbc)
        _ = doc.applyRemote(deleteQ)
        doc.gc(safeVector: ["a": 2, "c": 10])

        // Precondition: exactly the empty merged length-2 tombstone that used to
        // crash. If the CRDT internals change so this no longer forms, the test
        // is no longer exercising the regression and must be revisited.
        XCTAssertEqual(doc.itemCount, 1, "expected a single merged tombstone item")
        XCTAssertTrue(doc.items[0].isFullyDeleted)
        XCTAssertEqual(doc.items[0].length, 2)
        XCTAssertEqual(doc.items[0].content, "")
        XCTAssertEqual(doc.text, "")

        // A concurrent site "b" deletes "c" (a:3), the interior char of the
        // merged tombstone. Its counter is unseen here, so hasApplied is false
        // and the op reaches deleteCharById. This is the line that trapped.
        var bob = TextCRDT(site: SiteID("b"))
        _ = bob.applyRemote(insertAbc)
        let bobDeletesC = bob.delete(at: 2, length: 1) // DeleteTarget(a:3, count 1), site b

        _ = doc.applyRemote(bobDeletesC) // must not crash
        XCTAssertEqual(doc.text, "", "re-deleting an already-tombstoned char is a no-op")
    }

    /// Convergence: the replica that took the gc/compaction path and a replica
    /// that saw the same ops without gc must agree on visible text.
    func testConvergenceAcrossGcAndConcurrentDelete() {
        var author = TextCRDT(site: SiteID("a"))
        let insertAbc = author.insert(at: 0, text: "abc")

        var carol = TextCRDT(site: SiteID("c"))
        _ = carol.applyRemote(insertAbc)
        let insertQ = carol.insert(at: 3, text: "Q")
        _ = author.applyRemote(insertQ)

        let deleteAbc = author.delete(at: 0, length: 3)
        _ = carol.applyRemote(deleteAbc)
        let deleteQ = carol.delete(at: 0, length: 1)

        var doc = TextCRDT(site: SiteID("z"))
        for op in [insertAbc, insertQ, deleteAbc, deleteQ] { _ = doc.applyRemote(op) }
        doc.gc(safeVector: ["a": 2, "c": 10])

        var bob = TextCRDT(site: SiteID("b"))
        _ = bob.applyRemote(insertAbc)
        let bobDeletesC = bob.delete(at: 2, length: 1)

        // Cross-apply the remaining ops so both replicas have seen the same set.
        _ = doc.applyRemote(bobDeletesC)
        for op in [insertQ, deleteAbc, deleteQ] { _ = bob.applyRemote(op) }

        XCTAssertEqual(doc.text, bob.text, "replicas must converge")
        XCTAssertEqual(doc.text, "")
    }
}
