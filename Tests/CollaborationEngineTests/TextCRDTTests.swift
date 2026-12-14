import XCTest
@testable import CollaborationEngine

final class TextCRDTTests: XCTestCase {

    // MARK: - Basic operations

    func testEmptyDocument() {
        let crdt = TextCRDT(site: SiteID("a"))
        XCTAssertEqual(crdt.text, "")
        XCTAssertEqual(crdt.visibleLength, 0)
        XCTAssertEqual(crdt.itemCount, 0)
    }

    func testInsertSingleChar() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "h")
        XCTAssertEqual(crdt.text, "h")
        XCTAssertEqual(crdt.visibleLength, 1)
    }

    func testInsertMultipleChars() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello")
        XCTAssertEqual(crdt.text, "hello")
        XCTAssertEqual(crdt.visibleLength, 5)
    }

    func testSequentialInserts() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "h")
        _ = crdt.insert(at: 1, text: "e")
        _ = crdt.insert(at: 2, text: "l")
        _ = crdt.insert(at: 3, text: "l")
        _ = crdt.insert(at: 4, text: "o")
        XCTAssertEqual(crdt.text, "hello")
    }

    func testInsertAtBeginning() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "world")
        _ = crdt.insert(at: 0, text: "hello ")
        XCTAssertEqual(crdt.text, "hello world")
    }

    func testInsertInMiddle() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hlo")
        _ = crdt.insert(at: 1, text: "el")
        XCTAssertEqual(crdt.text, "hello")
    }

    func testInsertNegativeIndexClampsToStart() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "bc")
        _ = crdt.insert(at: -10, text: "a")
        XCTAssertEqual(crdt.text, "abc")
    }

    func testDeleteSingleChar() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello")
        _ = crdt.delete(at: 0, length: 1)
        XCTAssertEqual(crdt.text, "ello")
    }

    func testDeleteMultipleChars() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello world")
        _ = crdt.delete(at: 5, length: 6)
        XCTAssertEqual(crdt.text, "hello")
    }

    func testDeleteAll() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello")
        _ = crdt.delete(at: 0, length: 5)
        XCTAssertEqual(crdt.text, "")
        XCTAssertEqual(crdt.visibleLength, 0)
        XCTAssertTrue(crdt.tombstoneCount > 0)
    }

    func testInsertAfterDelete() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello")
        _ = crdt.delete(at: 0, length: 5)
        _ = crdt.insert(at: 0, text: "world")
        XCTAssertEqual(crdt.text, "world")
    }

    // MARK: - Remote operations

    func testRemoteInsert() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let op = alice.insert(at: 0, text: "hello")
        let changes = bob.applyRemote(op)

        XCTAssertEqual(bob.text, "hello")
        XCTAssertEqual(changes.count, 1)
        if case .insert(let pos, let text) = changes[0] {
            XCTAssertEqual(pos, 0)
            XCTAssertEqual(text, "hello")
        } else {
            XCTFail("Expected insert change")
        }
    }

    func testRemoteDelete() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let insertOp = alice.insert(at: 0, text: "hello")
        _ = bob.applyRemote(insertOp)

        let deleteOp = alice.delete(at: 0, length: 2)
        let changes = bob.applyRemote(deleteOp)

        XCTAssertEqual(bob.text, "llo")
        XCTAssertFalse(changes.isEmpty)
    }

    func testBidirectionalSync() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let op1 = alice.insert(at: 0, text: "hello")
        _ = bob.applyRemote(op1)

        let op2 = bob.insert(at: 5, text: " world")
        _ = alice.applyRemote(op2)

        XCTAssertEqual(alice.text, "hello world")
        XCTAssertEqual(bob.text, "hello world")
    }

    func testDuplicateOpIgnored() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let op = alice.insert(at: 0, text: "hello")
        _ = bob.applyRemote(op)
        let changes = bob.applyRemote(op)

        XCTAssertEqual(bob.text, "hello")
        XCTAssertTrue(changes.isEmpty, "Duplicate op should produce no changes")
    }

    func testRemoteOpsFromSameSiteCanArriveOutOfOrder() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let op1 = alice.insert(at: 0, text: "a")
        let op2 = alice.insert(at: 1, text: "b")

        _ = bob.applyRemote(op2)
        _ = bob.applyRemote(op1)

        XCTAssertEqual(bob.text, alice.text)
    }

    func testDuplicateInsertIgnoredAfterOpLogPrune() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let op = alice.insert(at: 0, text: "abc")
        _ = bob.applyRemote(op)
        bob.pruneOpLog(safeVector: ["a": 3])

        let changes = bob.applyRemote(op)

        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(bob.text, "abc")
    }

    func testRemoteEmptyInsertIsIgnoredWithoutCrashing() {
        var crdt = TextCRDT(site: SiteID("b"))
        let changes = crdt.applyRemote(.insert(InsertOp(
            id: OpId(counter: 1, site: "a"),
            originLeft: nil,
            originRight: nil,
            text: ""
        )))

        XCTAssertTrue(changes.isEmpty)
        XCTAssertEqual(crdt.text, "")
    }

    // MARK: - Concurrent insert convergence (RGA)

    func testConcurrentInsertAtSamePosition() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Both insert at the beginning concurrently
        let opA = alice.insert(at: 0, text: "A")
        let opB = bob.insert(at: 0, text: "B")

        // Cross-apply
        _ = alice.applyRemote(opB)
        _ = bob.applyRemote(opA)

        // Both should converge to the same text
        XCTAssertEqual(alice.text, bob.text)
        // RGA: higher OpId goes first (closer to origin). B has higher counter (both at 1,
        // but bob goes second in test so has counter 1 too — tie-break by site, "b" > "a")
    }

    func testConcurrentInsertAfterSameChar() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Shared initial state
        let setup = alice.insert(at: 0, text: "X")
        _ = bob.applyRemote(setup)

        // Both insert after "X" concurrently
        let opA = alice.insert(at: 1, text: "A")
        let opB = bob.insert(at: 1, text: "B")

        _ = alice.applyRemote(opB)
        _ = bob.applyRemote(opA)

        // Must converge regardless of specific ordering
        XCTAssertEqual(alice.text, bob.text)
    }

    func testThreeWayConcurrentInsert() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))
        var carol = TextCRDT(site: SiteID("c"))

        // All insert at position 0 concurrently
        let opA = alice.insert(at: 0, text: "A")
        let opB = bob.insert(at: 0, text: "B")
        let opC = carol.insert(at: 0, text: "C")

        // Cross-apply all
        _ = alice.applyRemote(opB)
        _ = alice.applyRemote(opC)
        _ = bob.applyRemote(opA)
        _ = bob.applyRemote(opC)
        _ = carol.applyRemote(opA)
        _ = carol.applyRemote(opB)

        // All must converge to same text (specific order depends on OpId comparison)
        XCTAssertEqual(alice.text, bob.text)
        XCTAssertEqual(bob.text, carol.text)
    }

    // MARK: - Insert + delete conflict

    func testConcurrentInsertAndDelete() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Shared state: "hello"
        let setup = alice.insert(at: 0, text: "hello")
        _ = bob.applyRemote(setup)

        // Alice inserts at position 2, Bob deletes chars 1-3
        let opA = alice.insert(at: 2, text: "XY")
        let opB = bob.delete(at: 1, length: 3)

        _ = alice.applyRemote(opB)
        _ = bob.applyRemote(opA)

        // Both should converge
        XCTAssertEqual(alice.text, bob.text)
        // "hello" → Alice: "heXYllo" → after Bob's delete of "ell": "hXYo"
        XCTAssertEqual(alice.text, "hXYo")
    }

    // MARK: - Sync protocol

    func testSyncPayloadApplication() {
        var alice = TextCRDT(site: SiteID("a"))
        _ = alice.insert(at: 0, text: "hello")

        let payload = alice.generateSyncPayload(for: [:])!

        var bob = TextCRDT(site: SiteID("b"))
        let changes = bob.applySyncPayload(payload)

        XCTAssertEqual(bob.text, "hello")
        XCTAssertFalse(changes.isEmpty)
    }

    func testSyncAlreadySynced() {
        var alice = TextCRDT(site: SiteID("a"))
        _ = alice.insert(at: 0, text: "hello")

        let payload = alice.generateSyncPayload(for: alice.stateVector)
        XCTAssertNil(payload, "No payload needed when already synced")
    }

    // MARK: - Snapshot

    func testSnapshotRoundtrip() throws {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello world")
        _ = crdt.delete(at: 5, length: 1)

        let snapshot = crdt.snapshot()
        let restored = try TextCRDT.fromSnapshot(snapshot)

        XCTAssertEqual(restored.text, crdt.text)
        XCTAssertEqual(restored.items.count, crdt.items.count)
        XCTAssertEqual(restored.stateVector, crdt.stateVector)
    }

    // MARK: - Garbage collection

    func testGCRemovesTombstones() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello")
        _ = crdt.delete(at: 0, length: 5)
        _ = crdt.insert(at: 0, text: "world")

        XCTAssertTrue(crdt.tombstoneCount > 0)

        let safeVector = crdt.stateVector
        let removed = crdt.gc(safeVector: safeVector)

        XCTAssertTrue(removed > 0)
        XCTAssertEqual(crdt.text, "world")
    }

    func testGCPreservesText() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello world")
        _ = crdt.delete(at: 5, length: 6)

        let textBefore = crdt.text
        _ = crdt.gc(safeVector: crdt.stateVector)

        XCTAssertEqual(crdt.text, textBefore)
    }

    func testGCUnsafeVectorSkipsTombstones() {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello")
        _ = crdt.delete(at: 0, length: 5)

        // Empty safe vector — nothing is safe to collect
        let removed = crdt.gc(safeVector: [:])
        XCTAssertEqual(removed, 0)
    }

    // MARK: - OpId and helpers

    func testOpIdComparison() {
        let id1 = OpId(counter: 1, site: "a")
        let id2 = OpId(counter: 2, site: "a")
        let id3 = OpId(counter: 1, site: "b")

        XCTAssertTrue(id1 < id2)
        XCTAssertTrue(id1 < id3, "Same counter, 'a' < 'b'")
    }

    func testOpIdStringKey() {
        let id = OpId(counter: 42, site: "abc")
        XCTAssertEqual(id.stringKey, "42@abc")
        XCTAssertEqual(OpId.fromStringKey("42@abc"), id)
    }

    // MARK: - LamportClock (shared primitive)

    func testLamportClockTick() {
        var clock = LamportClock(0)
        XCTAssertEqual(clock.tick(), 1)
        XCTAssertEqual(clock.tick(), 2)
        XCTAssertEqual(clock.counter, 2)
    }

    func testLamportClockMerge() {
        var clock = LamportClock(5)
        clock.merge(remote: 3)
        XCTAssertEqual(clock.counter, 5, "Max should keep local")
        clock.merge(remote: 10)
        XCTAssertEqual(clock.counter, 10, "Max should take remote")
    }

    // MARK: - Peritext mark types (structural tests)

    func testMarkOpCodable() throws {
        let mark = MarkOp(
            id: OpId(counter: 1, site: "a"),
            start: OpId(counter: 2, site: "a"),
            end: OpId(counter: 5, site: "a"),
            expand: .both,
            name: "bold",
            value: .bool(true)
        )
        let data = try JSONEncoder().encode(mark)
        let decoded = try JSONDecoder().decode(MarkOp.self, from: data)
        XCTAssertEqual(decoded.name, "bold")
        XCTAssertEqual(decoded.expand, .both)
        XCTAssertEqual(decoded.value, .bool(true))
    }

    func testMarkValueCodable() throws {
        let values: [MarkValue] = [.bool(true), .string("https://example.com"), .null]
        for value in values {
            let data = try JSONEncoder().encode(value)
            let decoded = try JSONDecoder().decode(MarkValue.self, from: data)
            XCTAssertEqual(decoded, value)
        }
    }
}
