import XCTest
@testable import BurinCore

/// Swift-side parity tests for `PeerPresenceStore` — the IDE-surface counterpart
/// of the Rust `presence_lease` module. These assert the SAME liveness rule,
/// decision policy, glob overlap, prune behavior, and atomic write so the two
/// surfaces interoperate over the shared `.burin/agents/` lease directory.
final class PeerPresenceLeaseTests: XCTestCase {

    private func tempRoot() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-peer-presence-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.path
    }

    private func lease(
        _ session: String,
        pid: Int32,
        heartbeat: Int,
        hot: [String] = []
    ) -> PeerPresenceLease {
        PeerPresenceLease(
            sessionId: session,
            pid: pid,
            host: "test",
            surface: "headless",
            startedAt: heartbeat,
            heartbeatAt: heartbeat,
            hotPaths: hot
        )
    }

    private var ownPID: Int32 { ProcessInfo.processInfo.processIdentifier }

    // MARK: - Glob overlap parity

    func testGlobOverlapMatchesRustVocabulary() {
        XCTAssertTrue(PeerPresenceStore.globsOverlap("src/foo", "src/foo"))
        XCTAssertTrue(PeerPresenceStore.globsOverlap("src/foo/**", "src/foo/bar.swift"))
        XCTAssertTrue(PeerPresenceStore.globsOverlap("src/foo", "src/foo/bar.swift"))
        XCTAssertTrue(PeerPresenceStore.globsOverlap("src/**", "src/foo/bar.swift"))
        XCTAssertTrue(PeerPresenceStore.globsOverlap("src/*.swift", "src/main.swift"))
        XCTAssertFalse(PeerPresenceStore.globsOverlap("src/foo", "src/bar"))
        XCTAssertFalse(PeerPresenceStore.globsOverlap("src/foo/a.swift", "src/foo/b.swift"))
        XCTAssertFalse(PeerPresenceStore.globsOverlap("docs/x", "src/foo"))
    }

    // MARK: - Decision policy

    func testDecideNoPeerProceeds() {
        XCTAssertEqual(PeerPresenceStore.decide(peers: [], myHotPaths: ["src/foo"]), .proceed)
    }

    func testDecideOverlapTakesWorktree() {
        let peers = [lease("a", pid: 1, heartbeat: PeerPresenceStore.nowSeconds(), hot: ["src/foo/**"])]
        XCTAssertEqual(
            PeerPresenceStore.decide(peers: peers, myHotPaths: ["src/foo/bar.swift"]),
            .takeWorktree
        )
    }

    func testDecideNoOverlapProceeds() {
        let peers = [lease("a", pid: 1, heartbeat: PeerPresenceStore.nowSeconds(), hot: ["src/foo/**"])]
        XCTAssertEqual(
            PeerPresenceStore.decide(peers: peers, myHotPaths: ["src/baz/qux.swift"]),
            .proceed
        )
    }

    func testDecidePeerWithoutHotPathsIsConservative() {
        let peers = [lease("a", pid: 1, heartbeat: PeerPresenceStore.nowSeconds(), hot: [])]
        XCTAssertEqual(
            PeerPresenceStore.decide(peers: peers, myHotPaths: ["src/foo"]),
            .takeWorktree
        )
    }

    // MARK: - Liveness

    func testStaleHeartbeatIsNotLive() {
        let now = PeerPresenceStore.nowSeconds()
        let stale = lease("a", pid: ownPID, heartbeat: now - PeerPresenceStore.staleAfterSeconds - 10)
        XCTAssertFalse(PeerPresenceStore.isLive(stale, now: now))
    }

    func testDeadPIDIsNotLive() {
        let now = PeerPresenceStore.nowSeconds()
        let dead = lease("a", pid: Int32.max, heartbeat: now)
        XCTAssertFalse(PeerPresenceStore.isLive(dead, now: now))
    }

    func testFreshAndAliveIsLive() {
        let now = PeerPresenceStore.nowSeconds()
        let live = lease("a", pid: ownPID, heartbeat: now)
        XCTAssertTrue(PeerPresenceStore.isLive(live, now: now))
    }

    // MARK: - Scan + prune

    func testScanPrunesDeadAndStale() {
        let store = PeerPresenceStore(projectRoot: tempRoot())
        let now = PeerPresenceStore.nowSeconds()
        store.writeLease(lease("dead", pid: Int32.max, heartbeat: now, hot: ["src/foo"]))
        store.writeLease(lease("stale", pid: ownPID, heartbeat: now - PeerPresenceStore.staleAfterSeconds - 5, hot: ["src/foo"]))
        store.writeLease(lease("live", pid: ownPID, heartbeat: now, hot: ["src/foo"]))

        let peers = store.scanLivePeers(keepSession: "me")
        XCTAssertEqual(peers.map { $0.sessionId }, ["live"])
    }

    func testScanKeepsOwnStaleLease() {
        let store = PeerPresenceStore(projectRoot: tempRoot())
        let now = PeerPresenceStore.nowSeconds()
        store.writeLease(lease("me", pid: ownPID, heartbeat: now - PeerPresenceStore.staleAfterSeconds - 5))
        XCTAssertTrue(store.scanLivePeers(keepSession: "me").isEmpty)
    }

    // MARK: - Round-trip + heartbeat

    func testClaimRoundTripAndHeartbeat() {
        let store = PeerPresenceStore(projectRoot: tempRoot())
        // Round-trip I/O should not depend on scheduler latency between lease
        // creation and scan; liveness age boundaries are covered above.
        let heartbeat = PeerPresenceStore.nowSeconds() + PeerPresenceStore.staleAfterSeconds
        let mine = lease("solo", pid: ownPID, heartbeat: heartbeat, hot: ["src/foo/**"])
        XCTAssertTrue(store.writeLease(mine))
        // A second store over the same root reads it back off disk as a peer.
        let other = PeerPresenceStore(projectRoot: store.projectRoot)
        let peers = other.scanLivePeers(keepSession: "another")
        XCTAssertEqual(peers.count, 1)
        XCTAssertEqual(peers.first?.sessionId, "solo")
        // Heartbeat refreshes.
        XCTAssertTrue(store.heartbeat(sessionId: "solo"))
        XCTAssertTrue(store.release(sessionId: "solo"))
        XCTAssertTrue(other.scanLivePeers(keepSession: "another").isEmpty)
    }

    // MARK: - Sanitization (no path traversal)

    func testSanitizeBlocksTraversal() {
        for evil in ["../../etc/passwd", "a/b", "/abs/path"] {
            let s = PeerPresenceStore.sanitize(evil)
            XCTAssertFalse(s.contains("/"))
            XCTAssertFalse(s.hasPrefix("."))
        }
        XCTAssertEqual(PeerPresenceStore.sanitize(""), "session")
        XCTAssertEqual(PeerPresenceStore.sanitize("agent-a5f4-ide"), "agent-a5f4-ide")
    }
}
