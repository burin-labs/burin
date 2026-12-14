import XCTest
@testable import CollaborationEngine

/// Regression tests for the editor-delta correctness of `applyRemote` for
/// delete operations. The CRDT state (`text`) was already correct, but the
/// returned `[VisibleChange]` deltas — the ONLY thing the editor buffer is
/// updated from — over-counted in visible space when a remote delete's
/// ID-space range spanned characters already tombstoned on this replica.
///
/// These tests reconstruct the editor mirror purely from the returned
/// `VisibleChange`s (exactly as `NativeCodeEditorView+Collaboration`'s
/// `applyRemoteChanges` applies them to `textView.string`) and assert the
/// mirror stays in sync with `crdt.text`.
final class TextCRDTRemoteDeleteDeltaTests: XCTestCase {

    /// Apply VisibleChange deltas to a plain string mirror, matching the
    /// editor consumer: character-space offsets, applied in order against the
    /// running string, with the same defensive clamping the editor uses.
    private func applyToMirror(_ mirror: String, _ changes: [VisibleChange]) -> String {
        var chars = Array(mirror)
        for change in changes {
            switch change {
            case .insert(let at, let text):
                let safeAt = max(0, min(at, chars.count))
                chars.insert(contentsOf: Array(text), at: safeAt)
            case .delete(let at, let length):
                let safeAt = max(0, min(at, chars.count))
                let safeLen = max(0, min(length, chars.count - safeAt))
                if safeLen == 0 { continue }
                chars.removeSubrange(safeAt..<(safeAt + safeLen))
            }
        }
        return String(chars)
    }

    /// The audit's exact minimal reproduction:
    /// shared "abcdef"; Bob deletes "c" locally (mirror "abdef"); Alice
    /// concurrently deletes "bcd" -> one DeleteTarget(id=a:1, count=3). The
    /// returned delta applied to Bob's mirror must yield "aef", not "af".
    func testRemoteDeleteSpanningLocallyTombstonedCharProducesCorrectDelta() {
        var alice = TextCRDT(site: SiteID("a"))
        var bob = TextCRDT(site: SiteID("b"))

        let setup = alice.insert(at: 0, text: "abcdef")
        _ = bob.applyRemote(setup)

        // Bob locally deletes "c" (visible index 2). Mirror tracks the edit.
        _ = bob.delete(at: 2, length: 1)
        var mirror = "abcdef"
        mirror = applyToMirror(mirror, [.delete(at: 2, length: 1)])
        XCTAssertEqual(mirror, "abdef")
        XCTAssertEqual(bob.text, "abdef")

        // Alice deletes "bcd" (visible index 1, length 3) over the original text.
        let opA = alice.delete(at: 1, length: 3)

        // Bob applies Alice's delete; the returned delta drives the editor mirror.
        let changes = bob.applyRemote(opA)
        mirror = applyToMirror(mirror, changes)

        XCTAssertEqual(bob.text, "aef", "CRDT state must be correct")
        XCTAssertEqual(
            mirror, bob.text,
            "Editor mirror reconstructed from VisibleChanges must match crdt.text"
        )
    }

    /// Fuzz: for many seeds, build divergent local + remote deletes and verify
    /// that the mirror reconstructed solely from `applyRemote` deltas always
    /// equals `crdt.text`. This is what the existing convergence tests never
    /// check — they only compare CRDT state, never the emitted deltas.
    func testFuzzRemoteDeltaKeepsEditorMirrorInSync() {
        for seed in 0..<100 {
            var rng = SeededRNG(seed: UInt64(seed + 5000))
            var alice = TextCRDT(site: SiteID("a"))
            var bob = TextCRDT(site: SiteID("b"))

            // Shared base content.
            let base = randomString(length: 12, rng: &rng)
            let setup = alice.insert(at: 0, text: base)
            _ = bob.applyRemote(setup)
            var mirror = base

            // Bob performs a few LOCAL deletes (tracked in the mirror), creating
            // tombstones that later remote deletes may span.
            for _ in 0..<3 where bob.visibleLength > 1 {
                let len = max(1, Int(rng.next() % UInt64(min(3, bob.visibleLength))))
                let pos = Int(rng.next() % UInt64(bob.visibleLength - len + 1))
                _ = bob.delete(at: pos, length: len)
                mirror = applyToMirror(mirror, [.delete(at: pos, length: len)])
                XCTAssertEqual(mirror, bob.text, "local delete drift (seed \(seed))")
            }

            // Alice performs REMOTE deletes over the original (un-tombstoned)
            // text; their ID ranges can span chars Bob already deleted.
            for _ in 0..<3 where alice.visibleLength > 1 {
                let len = max(1, Int(rng.next() % UInt64(min(4, alice.visibleLength))))
                let pos = Int(rng.next() % UInt64(alice.visibleLength - len + 1))
                let opA = alice.delete(at: pos, length: len)
                let changes = bob.applyRemote(opA)
                mirror = applyToMirror(mirror, changes)
                XCTAssertEqual(
                    mirror, bob.text,
                    "remote-delta drift for seed \(seed): mirror=\(mirror) text=\(bob.text)"
                )
            }
        }
    }
}
