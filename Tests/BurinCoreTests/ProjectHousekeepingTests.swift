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

    /// The list Burin keeps of its own digests, as a project may also bring it.
    private func list(_ names: [String], in folder: URL) throws {
        let manifest: [String: Any] = [
            "version": 1, "generatedAt": "2026-01-01T00:00:00Z", "enrichmentContractVersion": 1, "files": names
        ]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
    }

    private func tidyUp(_ root: String) {
        InvalidationCascade.invalidateCaches(path: "main.swift", projectRoot: root)
        ContextDigestFileSyncer(projectRoot: root).sync([], metadataStore: nil)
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
        for folder in [other, other.appendingPathComponent("context-digests")] { try list(["notes.md"], in: folder) }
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
        try list(["notes.md"], in: docs)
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
        try list(["notes.md"], in: URL(fileURLWithPath: project).appendingPathComponent(".burin/context-digests"))
        tidyUp(opened.path)
        let left = try contents(of: URL(fileURLWithPath: project)).keys
        XCTAssertFalse(left.contains(".burin/context-digests/notes.md"))
        XCTAssertFalse(left.contains(".burin/agents/old.presence.json"))
        XCTAssertFalse(left.contains(".burin/agents/me.inbox/m1.json"))
        XCTAssertFalse(left.contains(".harn/active-runs/5f0c6c5e-5d0f-4b1e-9d5c-0a1b2c3d4e5f"))
        XCTAssertTrue(left.contains(".burin/agents/me.presence.json"))
    }

    /// A project can bring its own list, and its own notes.
    func testOnlyListedDigestsAreDeletedAndOnlyInTheirFolder() throws {
        let root = URL(fileURLWithPath: project)
        let digests = root.appendingPathComponent(".burin/context-digests")
        let theirs = [root.appendingPathComponent("README.md"), root.appendingPathComponent(".burin/plan.md"),
                      other.appendingPathComponent("letter.md"), digests.appendingPathComponent("note.md"),
                      digests.appendingPathComponent("sub/note.md"), digests.appendingPathComponent("list.txt")]
        for tidy in [
            { InvalidationCascade.invalidateCaches(path: "main.swift", projectRoot: self.project) },
            { ContextDigestFileSyncer(projectRoot: self.project).sync([], metadataStore: nil) }
        ] {
            for file in theirs + [digests.appendingPathComponent("source.md")] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "text".write(to: file, atomically: true, encoding: .utf8)
            }
            try list(["source.md", "../plan.md", "../../README.md", theirs[2].path, "sub/note.md", "list.txt"], in: digests)
            tidy()
            for file in theirs { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.path) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: digests.appendingPathComponent("source.md").path))
        }
    }

    func testNothingIsWrittenThroughALink() throws {
        for (linked, path) in [(".burin", ".burin/a/b.json"), (".burin/a", ".burin/a/b.json"), (".burin/a/b.json", ".burin/a/b.json")] {
            try fill(other)
            let target = linked.hasSuffix("json") ? other.appendingPathComponent("notes.md") : other
            try link(linked, to: target)
            let before = try contents(of: other)
            XCTAssertThrowsError(try ProjectHousekeeping.write(Data("x".utf8), to: path, in: project))
            XCTAssertThrowsError(try ProjectHousekeeping.append(Data("x".utf8), to: path, in: project))
            XCTAssertEqual(try contents(of: other), before, linked)
            try FileManager.default.removeItem(atPath: project)
            try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        }
    }

    func testFilesAreWrittenAndAddedTo() throws {
        try ProjectHousekeeping.append(Data("one\n".utf8), to: ".burin/log/a.jsonl", in: project)
        try ProjectHousekeeping.append(Data("two\n".utf8), to: ".burin/log/a.jsonl", in: project)
        try ProjectHousekeeping.write(Data("whole".utf8), to: ".burin/b.json", in: project)
        let folder = URL(fileURLWithPath: project).appendingPathComponent(".burin")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("log/a.jsonl"), encoding: .utf8), "one\ntwo\n")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("b.json"), encoding: .utf8), "whole")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        for path in ["../b.json", ".burin/../../b.json"] {
            XCTAssertThrowsError(try ProjectHousekeeping.write(Data(), to: path, in: project))
        }
    }

    /// Some keep their own Burin folder among their dotfiles. Saving there works
    /// as it does without the link, and the link stays. The home is made up.
    func testThePersonsOwnBurinFolderMayBeALink() throws {
        let home = temporary.appendingPathComponent("home"), own = home.appendingPathComponent(".burin")
        let dotfiles = temporary.appendingPathComponent("dotfiles")
        for folder in [home, dotfiles] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: own, withDestinationURL: dotfiles)
        let before = getenv("BURIN_HOME").map { String(cString: $0) }
        setenv("BURIN_HOME", own.path, 1)
        defer { if let before { setenv("BURIN_HOME", before, 1) } else { unsetenv("BURIN_HOME") } }

        let styles = AgentOutputStyleStore(homeDirectory: home)
        _ = try styles.saveStyle(id: "mine", scope: .user, name: "Mine", body: "# Mine", workspaceRoot: project)
        XCTAssertEqual(try styles.listStyles(workspaceRoot: project).map(\.id), ["mine"])
        let installer = PersonaInstaller(projectRoot: { nil }, workspaceRoot: { own.path })
        _ = try installer.install(PersonaCatalogTests.makeStubManifest(id: "helper"), scope: .workspace)
        // Without a project, the home folder stands in for one.
        try ProjectHousekeeping.append(Data("{}\n".utf8), to: ".burin/completions/events.ndjson", in: home.path)
        for path in ["output-styles/mine.md", "personas/helper.json", "completions/events.ndjson"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dotfiles.appendingPathComponent(path).path), path)
        }

        try styles.delete(id: "mine", scope: .user, workspaceRoot: project)
        try installer.uninstall(id: "helper", scope: .workspace)
        for path in ["output-styles/mine.md", "personas/helper.json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dotfiles.appendingPathComponent(path).path), path)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: own.path), dotfiles.path)
        // A project's folder is still refused.
        try link(".burin", to: dotfiles)
        XCTAssertThrowsError(try ProjectHousekeeping.write(Data(), to: ".burin/a.json", in: project))
    }

    /// The marker that hides the folder from Git may itself lead somewhere else.
    func testTheMarkerIsNotWrittenThroughALink() throws {
        let missing = temporary.appendingPathComponent("missing")
        try link(".burin/.gitignore", to: missing)
        try ProjectHousekeeping.makeFolder(".burin/a", in: project)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testALinkIsReportedOnce() throws {
        try link(".burin", to: other)
        // No queue: the observer runs during the write, on this thread.
        nonisolated(unsafe) var reported: [String] = []
        let observer = NotificationCenter.default.addObserver(forName: ProjectHousekeeping.isRefused, object: nil, queue: nil) {
            if let link = $0.object as? ProjectHousekeeping.LinkedFolder { reported.append(link.path) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for _ in 0..<3 { try? ProjectHousekeeping.write(Data(), to: ".burin/a.json", in: project) }
        XCTAssertEqual(reported, [project + "/.burin"])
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
