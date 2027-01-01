import XCTest
@testable import BurinCore

/// What Burin deletes and writes in a project without being asked stays in it.
final class ProjectHousekeepingTests: XCTestCase {
    private var temporary: URL!
    private var project: String { temporary.appendingPathComponent("project").path }
    /// Made up for the test, and not Burin's: what a link leads to.
    private var other: URL { temporary.appendingPathComponent("other") }

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("burin-housekeeping-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: temporary)
    }

    /// Files with the names Burin uses, and some with others, all old.
    private func fill(_ folder: URL) throws {
        let message = PeerMessage(id: "m1", from: "a", to: "me", ts: 1, kind: "msg")
        let files = [
            "notes.md": Data("theirs".utf8), "notes.txt": Data("theirs".utf8), "old.presence.json": Data("theirs".utf8),
            "m1.json": try JSONEncoder().encode(message), "5f0c6c5e-5d0f-4b1e-9d5c-0a1b2c3d4e5f": Data("theirs".utf8)
        ]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        for (name, data) in files {
            let file = folder.appendingPathComponent(name)
            try data.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
        }
    }

    private func contents(of folder: URL) throws -> [String: String] {
        var found: [String: String] = [:]
        for path in [""] + (try FileManager.default.subpathsOfDirectory(atPath: folder.path)) {
            let file = folder.appendingPathComponent(path)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int ?? 0
            found[path] = "\(mode) " + ((try? String(contentsOf: file, encoding: .utf8)) ?? "folder")
        }
        return found
    }

    private func link(_ relativePath: String, to target: URL) throws {
        // Nothing real may ever be behind a link in these tests.
        guard target.standardizedFileURL.path.hasPrefix(temporary.path + "/") else { throw CocoaError(.fileWriteNoPermission) }
        let link = URL(fileURLWithPath: project).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    }

    private func tidyUp(_ root: String) {
        InvalidationCascade.invalidateCaches(path: "main.swift", projectRoot: root)
        ContextDigestFileSyncer(projectRoot: root, digestsDir: root + "/.burin/context-digests").sync([], metadataStore: nil)
        _ = try? BurinGitignoreManager.ensureProjectBurinSubdirectory(projectRoot: root, relativePath: "context-digests")
        let peers = PeerPresenceStore(projectRoot: root)
        peers.writeLease(peers.myLease(sessionId: "me", surface: "ide", hotPaths: []))
        _ = peers.scanLivePeers(keepSession: "me")
        peers.release(sessionId: "old")
        let messages = PeerMessageStore(projectRoot: root)
        messages.send(PeerMessage(id: "m2", from: "me", to: "me", ts: 2, kind: "msg"))
        _ = messages.poll(session: "me", kind: nil)
        ProjectForegroundActivity.endRun(projectRoot: root, token: ProjectForegroundActivity.beginRun(projectRoot: root))
        _ = ProjectForegroundActivity.hasActiveRuns(projectRoot: root)
    }

    private func assertLeftAlone(_ linked: String, line: UInt = #line) throws {
        // Filled at every depth, so that whatever is looked for is there.
        for folder in ["", "context-digests", "agents", "agents/me.inbox", "me.inbox", "active-runs"] {
            try fill(folder.isEmpty ? other : other.appendingPathComponent(folder))
        }
        try link(linked, to: other)
        let before = try contents(of: other)
        tidyUp(project)
        let after = try contents(of: other)
        XCTAssertEqual(after.keys.sorted(), before.keys.sorted(), "names behind \(linked)", line: line)
        XCTAssertEqual(after, before, "contents and permissions behind \(linked)", line: line)
    }

    func testNothingChangesBehindALinkedBurinFolder() throws { try assertLeftAlone(".burin") }
    func testNothingChangesBehindLinkedDigests() throws { try assertLeftAlone(".burin/context-digests") }
    func testNothingChangesBehindLinkedPresence() throws { try assertLeftAlone(".burin/agents") }
    func testNothingChangesBehindALinkedInbox() throws { try assertLeftAlone(".burin/agents/me.inbox") }
    func testNothingChangesBehindALinkedHarnFolder() throws { try assertLeftAlone(".harn") }
    func testNothingChangesBehindLinkedRuns() throws { try assertLeftAlone(".harn/active-runs") }

    func testALinkToAnotherFolderOfTheProjectIsNotFollowedEither() throws {
        let docs = URL(fileURLWithPath: project).appendingPathComponent("docs")
        try fill(docs)
        try link(".burin/context-digests", to: docs)
        let before = try contents(of: docs)
        tidyUp(project)
        XCTAssertEqual(try contents(of: docs), before)
    }

    func testALinkToNothingCreatesNothing() throws {
        for linked in [".burin", ".harn"] { try link(linked, to: temporary.appendingPathComponent("missing")) }
        tidyUp(project)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.path), ["project"])
    }

    func testAProjectOpenedThroughALinkIsStillTidied() throws {
        let opened = temporary.appendingPathComponent("opened")
        try FileManager.default.createSymbolicLink(at: opened, withDestinationURL: URL(fileURLWithPath: project))
        for folder in [".burin/context-digests", ".burin/agents", ".burin/agents/me.inbox", ".harn/active-runs"] {
            try fill(URL(fileURLWithPath: project).appendingPathComponent(folder))
        }
        tidyUp(opened.path)
        let left = try contents(of: URL(fileURLWithPath: project)).keys
        XCTAssertFalse(left.contains(".burin/context-digests/notes.md"))
        XCTAssertFalse(left.contains(".burin/agents/old.presence.json"))
        XCTAssertFalse(left.contains(".burin/agents/me.inbox/m1.json"))
        XCTAssertFalse(left.contains(".harn/active-runs/5f0c6c5e-5d0f-4b1e-9d5c-0a1b2c3d4e5f"))
        XCTAssertTrue(left.contains(".burin/agents/me.presence.json"))
    }

    func testOnlyBurinsOwnMarkersCountAsRuns() throws {
        let runs = URL(fileURLWithPath: project).appendingPathComponent(".harn/active-runs")
        try fill(runs)
        XCTAssertFalse(ProjectForegroundActivity.hasActiveRuns(projectRoot: project))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: runs.path).sorted(), ["m1.json", "notes.md", "notes.txt", "old.presence.json"]
        )
        let token = ProjectForegroundActivity.beginRun(projectRoot: project)
        XCTAssertTrue(ProjectForegroundActivity.hasActiveRuns(projectRoot: project))
        ProjectForegroundActivity.endRun(projectRoot: project, token: token)
        XCTAssertFalse(ProjectForegroundActivity.hasActiveRuns(projectRoot: project))
    }
}
