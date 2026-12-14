import XCTest
@testable import CollaborationEngine

/// Property-based convergence tests for the TextCRDT.
/// These tests verify that replicas always converge to the same text
/// regardless of operation application order.
final class TextCRDTConvergenceTests: XCTestCase {

    // MARK: - Deterministic convergence tests

    func testTwoReplicasConvergeWithInterleavedOps() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Alice types "hello"
        let ops1 = (0..<5).map { i in
            alice.insert(at: i, text: String("hello"[String.Index(utf16Offset: i, in: "hello")]))
        }

        // Bob types "world"
        let ops2 = (0..<5).map { i in
            bob.insert(at: i, text: String("world"[String.Index(utf16Offset: i, in: "world")]))
        }

        // Cross-apply in interleaved order
        for op in ops1 { _ = bob.applyRemote(op) }
        for op in ops2 { _ = alice.applyRemote(op) }

        XCTAssertEqual(alice.text, bob.text, "Replicas must converge")
    }

    func testConvergenceAfterConcurrentDeletes() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Shared state
        let setup = alice.insert(at: 0, text: "abcdef")
        _ = bob.applyRemote(setup)

        // Both delete different ranges concurrently
        let opA = alice.delete(at: 0, length: 3) // delete "abc"
        let opB = bob.delete(at: 3, length: 3)   // delete "def"

        _ = alice.applyRemote(opB)
        _ = bob.applyRemote(opA)

        XCTAssertEqual(alice.text, bob.text)
        XCTAssertEqual(alice.text, "")
    }

    func testConvergenceWithOverlappingDeletes() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let setup = alice.insert(at: 0, text: "abcdef")
        _ = bob.applyRemote(setup)

        // Both delete overlapping ranges
        let opA = alice.delete(at: 1, length: 3) // delete "bcd"
        let opB = bob.delete(at: 2, length: 3)   // delete "cde"

        _ = alice.applyRemote(opB)
        _ = bob.applyRemote(opA)

        XCTAssertEqual(alice.text, bob.text)
        XCTAssertEqual(alice.text, "af")
    }

    // MARK: - Randomized fuzz tests

    func testFuzzTwoReplicas() {
        for seed in 0..<20 {
            var rng = SeededRNG(seed: UInt64(seed))
            var alice = TextCRDT(site: SiteID("a"))
            var bob = TextCRDT(site: SiteID("b"))

            var aliceOps: [TextOp] = []
            var bobOps: [TextOp] = []

            // Generate random operations on each replica
            for _ in 0..<30 {
                if alice.visibleLength == 0 || rng.nextBool(probability: 0.7) {
                    let pos = alice.visibleLength == 0 ? 0 : Int(rng.next() % UInt64(alice.visibleLength + 1))
                    let text = randomString(length: Int(rng.next() % 5) + 1, rng: &rng)
                    aliceOps.append(alice.insert(at: pos, text: text))
                } else {
                    let maxDel = min(3, alice.visibleLength)
                    let len = max(1, Int(rng.next() % UInt64(maxDel)) + 1)
                    let pos = Int(rng.next() % UInt64(alice.visibleLength - len + 1))
                    aliceOps.append(alice.delete(at: pos, length: len))
                }

                if bob.visibleLength == 0 || rng.nextBool(probability: 0.7) {
                    let pos = bob.visibleLength == 0 ? 0 : Int(rng.next() % UInt64(bob.visibleLength + 1))
                    let text = randomString(length: Int(rng.next() % 5) + 1, rng: &rng)
                    bobOps.append(bob.insert(at: pos, text: text))
                } else {
                    let maxDel = min(3, bob.visibleLength)
                    let len = max(1, Int(rng.next() % UInt64(maxDel)) + 1)
                    let pos = Int(rng.next() % UInt64(bob.visibleLength - len + 1))
                    bobOps.append(bob.delete(at: pos, length: len))
                }
            }

            // Cross-apply all ops
            for op in aliceOps { _ = bob.applyRemote(op) }
            for op in bobOps { _ = alice.applyRemote(op) }

            XCTAssertEqual(alice.text, bob.text, "Convergence failed for seed \(seed)")
        }
    }

    func testFuzzThreeReplicas() {
        for seed in 0..<10 {
            var rng = SeededRNG(seed: UInt64(seed + 100))
            var replicas = [
                TextCRDT(site: SiteID("a")),
                TextCRDT(site: SiteID("b")),
                TextCRDT(site: SiteID("c"))
            ]

            var allOps: [[TextOp]] = [[], [], []]

            for _ in 0..<20 {
                for r in 0..<3 {
                    if replicas[r].visibleLength == 0 || rng.nextBool(probability: 0.7) {
                        let pos = replicas[r].visibleLength == 0 ? 0 : Int(rng.next() % UInt64(replicas[r].visibleLength + 1))
                        let text = randomString(length: Int(rng.next() % 4) + 1, rng: &rng)
                        allOps[r].append(replicas[r].insert(at: pos, text: text))
                    } else {
                        let maxDel = min(3, replicas[r].visibleLength)
                        let len = max(1, Int(rng.next() % UInt64(maxDel)) + 1)
                        let pos = Int(rng.next() % UInt64(replicas[r].visibleLength - len + 1))
                        allOps[r].append(replicas[r].delete(at: pos, length: len))
                    }
                }
            }

            // Cross-apply all ops to all replicas
            for source in 0..<3 {
                for target in 0..<3 where target != source {
                    for op in allOps[source] {
                        _ = replicas[target].applyRemote(op)
                    }
                }
            }

            let texts = replicas.map { $0.text }
            XCTAssertEqual(texts[0], texts[1], "Convergence failed (a vs b) for seed \(seed)")
            XCTAssertEqual(texts[1], texts[2], "Convergence failed (b vs c) for seed \(seed)")
        }
    }

    func testGCPreservesConvergence() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Build up some state
        let op1 = alice.insert(at: 0, text: "hello world")
        _ = bob.applyRemote(op1)

        let op2 = alice.delete(at: 5, length: 6)
        _ = bob.applyRemote(op2)

        let op3 = bob.insert(at: 5, text: " there")
        _ = alice.applyRemote(op3)

        XCTAssertEqual(alice.text, bob.text)

        // GC on both with the same safe vector
        let safeVector = alice.stateVector
        _ = alice.gc(safeVector: safeVector)
        _ = bob.gc(safeVector: safeVector)

        XCTAssertEqual(alice.text, bob.text, "GC should preserve text")

        // Continue editing after GC
        let op4 = alice.insert(at: 0, text: "hey ")
        _ = bob.applyRemote(op4)

        XCTAssertEqual(alice.text, bob.text)
    }

    func testSnapshotAfterGCWorks() throws {
        var crdt = TextCRDT(site: SiteID("a"))
        _ = crdt.insert(at: 0, text: "hello world")
        _ = crdt.delete(at: 5, length: 6)
        _ = crdt.gc(safeVector: crdt.stateVector)

        let textBefore = crdt.text
        let snapshot = crdt.snapshot()
        let restored = try TextCRDT.fromSnapshot(snapshot)

        XCTAssertEqual(restored.text, textBefore)
    }

    // MARK: - Sync payload convergence

    func testSyncPayloadConvergence() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        // Alice does some edits
        _ = alice.insert(at: 0, text: "hello")
        _ = alice.insert(at: 5, text: " world")
        _ = alice.delete(at: 0, length: 1)

        // Bob does some edits
        _ = bob.insert(at: 0, text: "foo")

        // Sync via payloads
        if let alicePayload = alice.generateSyncPayload(for: bob.stateVector) {
            _ = bob.applySyncPayload(alicePayload)
        }
        if let bobPayload = bob.generateSyncPayload(for: alice.stateVector) {
            _ = alice.applySyncPayload(bobPayload)
        }

        XCTAssertEqual(alice.text, bob.text)
    }

    // MARK: - Edge cases

    func testInsertAtEndOfDeletedRange() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let setup = alice.insert(at: 0, text: "abc")
        _ = bob.applyRemote(setup)

        // Alice deletes "b"
        let opA = alice.delete(at: 1, length: 1)
        // Bob inserts after "b" (position 2)
        let opB = bob.insert(at: 2, text: "X")

        _ = alice.applyRemote(opB)
        _ = bob.applyRemote(opA)

        XCTAssertEqual(alice.text, bob.text)
    }

    func testRapidInsertDelete() {
        var crdt = TextCRDT(site: SiteID("a"))
        for i in 0..<100 {
            _ = crdt.insert(at: 0, text: "x\(i)")
            if crdt.visibleLength > 5 {
                _ = crdt.delete(at: 0, length: 3)
            }
        }
        XCTAssertTrue(crdt.visibleLength > 0)
    }

    func testLargePaste() {
        var crdt = TextCRDT(site: SiteID("a"))
        let largeText = String(repeating: "a", count: 10_000)
        _ = crdt.insert(at: 0, text: largeText)
        XCTAssertEqual(crdt.visibleLength, 10_000)
        XCTAssertEqual(crdt.text.count, 10_000)
    }
}

// MARK: - Helpers

/// Deterministic pseudo-random number generator for reproducible fuzz tests.
struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        // xorshift64
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func nextBool(probability: Double = 0.5) -> Bool {
        Double(next() % 1000) / 1000.0 < probability
    }
}

func randomString(length: Int, rng: inout SeededRNG) -> String {
    let chars = "abcdefghijklmnopqrstuvwxyz"
    return String((0..<length).map { _ in
        let idx = Int(rng.next() % UInt64(chars.count))
        return chars[chars.index(chars.startIndex, offsetBy: idx)]
    })
}
