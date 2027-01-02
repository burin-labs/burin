import XCTest
import Crypto

@testable import BurinCore

final class WorkspaceTrustStoreTests: XCTestCase {
    func testCanonicalIdentityAndLegacyAliasDecisionsShareTheReaderAndWriter() throws {
        let fixture = try makeFixture()
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.workspace)
        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        let identity = WorkspaceTrustStore.workspaceID(for: fixture.workspace.path)
        XCTAssertEqual(WorkspaceTrustStore.workspaceID(for: alias.path), identity)
        let saved = try XCTUnwrap(store.setTrustLevel(.trusted, forProjectRoot: alias.path))
        XCTAssertEqual(saved.id, identity)
        XCTAssertEqual(saved.path, WorkspaceTrustStore.normalizedProjectRoot(alias.path))
        XCTAssertEqual(store.trustLevel(forProjectRoot: fixture.workspace.path), .trusted)

        let legacyID = "sha256:" + SHA256.hash(data: Data(alias.path.utf8))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(legacyID, identity)
        let legacy: [String: Any] = ["version": 1, "entries": [[
            "id": legacyID, "path": alias.path, "trustLevel": "untrusted",
            "createdAt": "old", "updatedAt": "old", "futureRestriction": "retain"
        ]]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: fixture.store)
        XCTAssertEqual(store.trustLevel(forProjectRoot: fixture.workspace.path), .untrusted)
        XCTAssertEqual(store.trustLevel(forProjectRoot: alias.path), .untrusted)
        XCTAssertEqual(try XCTUnwrap(store.setTrustLevel(.trusted, forProjectRoot: alias.path)).id, identity)
        XCTAssertEqual(store.trustLevel(forProjectRoot: fixture.workspace.path), .trusted)
        XCTAssertTrue(store.forget(projectRoot: fixture.workspace.path))
        XCTAssertNil(store.record(forProjectRoot: alias.path))
    }

    func testTrustUpdatePreservesUnknownLedgerAndEntryFields() throws {
        let fixture = try makeFixture()
        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        let original = try XCTUnwrap(store.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path))
        var ledger = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.store)) as? [String: Any])
        var entries = try XCTUnwrap(ledger["entries"] as? [[String: Any]])
        ledger["futurePolicy"] = ["revision": 7]
        entries[0]["futureRestriction"] = "retain"
        ledger["entries"] = entries
        try JSONSerialization.data(withJSONObject: ledger).write(to: fixture.store)

        let updated = try XCTUnwrap(store.setTrustLevel(.untrusted, forProjectRoot: fixture.workspace.path))
        XCTAssertEqual(updated.createdAt, original.createdAt)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.store)) as? [String: Any])
        XCTAssertEqual((saved["futurePolicy"] as? [String: Int])?["revision"], 7)
        let savedEntries = try XCTUnwrap(saved["entries"] as? [[String: Any]])
        XCTAssertEqual(savedEntries[0]["futureRestriction"] as? String, "retain")
        XCTAssertEqual(savedEntries[0]["trustLevel"] as? String, "untrusted")
    }

    func testMalformedLedgerRefusesTrustWithoutDiscardingPriorBytes() throws {
        let fixture = try makeFixture()
        try FileManager.default.createDirectory(at: fixture.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("broken trust ledger\n".utf8)
        try original.write(to: fixture.store)
        let store = WorkspaceTrustStore(filePath: fixture.store.path)

        XCTAssertNil(store.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path))
        XCTAssertFalse(store.forget(projectRoot: fixture.workspace.path))
        XCTAssertEqual(try Data(contentsOf: fixture.store), original)
        XCTAssertFalse(store.isTrusted(projectRoot: fixture.workspace.path))
    }

    private struct WorkspaceTrustFixture {
        let root: URL
        let workspace: URL
        let store: URL
    }

    private func git(_ root: URL, _ args: [String]) throws {
        let gitPath = try XCTUnwrap(ExecutableResolver.resolve("git"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gitPath)
        process.arguments = ["-C", root.path] + args
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let error = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(data: error, encoding: .utf8) ?? "git failed")
    }

    func testUserCreatedLinkedWorktreeRecordsTrustAndRevocationPersists() throws {
        let fixture = try makeFixture()
        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        let child = fixture.root.appendingPathComponent("feature")
        let sibling = fixture.root.appendingPathComponent("feature-sibling")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try git(fixture.workspace, ["init"])
        try git(fixture.workspace, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", "seed"])
        try git(fixture.workspace, ["worktree", "add", "-b", "feature", child.path])

        XCTAssertNil(store.recordDiscoveredWorktreeTrust(forProjectRoot: sibling.path))
        XCTAssertNil(store.recordDiscoveredWorktreeTrust(forProjectRoot: child.path), "untrusted parent must not grant")
        store.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)
        XCTAssertNil(store.recordDiscoveredWorktreeTrust(forProjectRoot: child.path, enabled: false))
        let inherited = try XCTUnwrap(store.recordDiscoveredWorktreeTrust(forProjectRoot: child.path))
        XCTAssertEqual(inherited.trustLevel, .trusted)
        XCTAssertEqual(inherited.derivedFrom?.path, WorkspaceTrustStore.normalizedProjectRoot(fixture.workspace.path))
        XCTAssertEqual(inherited.derivedFrom?.operation, "git-worktree-open")
        XCTAssertEqual(store.inheritedPolicyParent(forProjectRoot: child.path), WorkspaceTrustStore.normalizedProjectRoot(fixture.workspace.path))

        let parentPolicy = PermissionPolicyStore.workspacePolicyPath(projectRoot: fixture.workspace.path)
        try FileManager.default.createDirectory(
            atPath: (parentPolicy as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try #"{"version":1,"rules":[{"id":"parent-deny","action":"deny","match":{"tool":"edit"}},{"id":"parent-allow","action":"allow","match":{"tool":"run"}}],"repeat_action":"deny","repeat_limit":2}"#
            .write(toFile: parentPolicy, atomically: true, encoding: .utf8)
        let policy = PermissionPolicyStore(
            projectRoot: child.path,
            userPolicyPath: fixture.root.appendingPathComponent("empty-user-policy.json").path,
            workspaceTrustStore: store
        ).effectiveApprovalPolicy(mode: .auto).asDict
        let ruleIDs = Set((policy?["rules"]?.asList ?? []).compactMap { $0.asDict?["id"]?.asString })
        XCTAssertTrue(ruleIDs.contains("parent-deny"))
        XCTAssertFalse(ruleIDs.contains("parent-allow"), "a parent workspace cannot grant through inheritance")

        let childPolicy = PermissionPolicyStore.workspacePolicyPath(projectRoot: child.path)
        try FileManager.default.createDirectory(
            atPath: (childPolicy as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try #"{"version":1,"rules":[{"id":"child-ask","action":"ask","match":{"tool":"edit"}}],"repeat_action":"ask","repeat_limit":5}"#
            .write(toFile: childPolicy, atomically: true, encoding: .utf8)
        let local = PermissionPolicyStore(
            projectRoot: child.path,
            userPolicyPath: fixture.root.appendingPathComponent("empty-user-policy.json").path,
            workspaceTrustStore: store
        ).effectiveApprovalPolicy(mode: .auto).asDict
        let localIDs = Set((local?["rules"]?.asList ?? []).compactMap { $0.asDict?["id"]?.asString })
        XCTAssertTrue(localIDs.contains("child-ask"))
        XCTAssertTrue(localIDs.contains("parent-deny"))
        XCTAssertEqual(local?["repeat_action"]?.asString, "deny")
        XCTAssertEqual(local?["repeat_limit"]?.asInt, 2)

        store.setTrustLevel(.untrusted, forProjectRoot: child.path)
        XCTAssertNil(store.recordDiscoveredWorktreeTrust(forProjectRoot: child.path))
        XCTAssertEqual(store.trustLevel(forProjectRoot: child.path), .untrusted)
        XCTAssertNil(store.inheritedPolicyParent(forProjectRoot: child.path))
    }

    func testTrustStorePersistsTrustByWorkspaceHash() throws {
        let fixture = try makeFixture()
        let store = WorkspaceTrustStore(filePath: fixture.store.path)

        let record = try XCTUnwrap(store.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path))

        XCTAssertTrue(record.id.hasPrefix("sha256:"))
        XCTAssertEqual(record.path, WorkspaceTrustStore.normalizedProjectRoot(fixture.workspace.path))
        XCTAssertEqual(store.trustLevel(forProjectRoot: fixture.workspace.path), .trusted)

        let reloaded = WorkspaceTrustStore(filePath: fixture.store.path)
        XCTAssertEqual(reloaded.trustLevel(forProjectRoot: fixture.workspace.path), .trusted)
    }

    func testUnknownWorkspaceDefaultsToUntrustedForCapabilities() throws {
        let fixture = try makeFixture()
        let store = WorkspaceTrustStore(filePath: fixture.store.path)

        XCTAssertNil(store.trustLevel(forProjectRoot: fixture.workspace.path))
        XCTAssertEqual(
            WorkspaceTrustStore.effectiveTrustLevel(
                projectRoot: fixture.workspace.path,
                store: store
            ),
            .untrusted
        )
    }

    func testTrustFileIsWrittenWith0600Perms() throws {
        let fixture = try makeFixture()
        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        store.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)

        let attrs = try FileManager.default.attributesOfItem(atPath: store.path)
        guard let perms = attrs[.posixPermissions] as? NSNumber else {
            XCTFail("Missing posixPermissions attribute")
            return
        }
        XCTAssertEqual(perms.intValue & 0o777, 0o600)
    }

    /// Regression: a pre-existing loose `~/.burin` directory must be
    /// re-tightened to 0700 on every write, not left world-listable.
    /// Before the fix `ensureDirectoryExists` only set 0700 when it
    /// created the directory itself, so a 0755 dir stayed traversable
    /// and the brief first-write window on the trust file was reachable.
    func testWriteReTightensPreexistingLooseDirectory() throws {
        let fixture = try makeFixture()
        let dir = fixture.store.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)

        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        store.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)

        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        guard let perms = attrs[.posixPermissions] as? NSNumber else {
            XCTFail("Missing posixPermissions attribute on directory")
            return
        }
        XCTAssertEqual(perms.intValue & 0o777, 0o700)
    }

    /// A mid-turn trust answer settles a hold only for the folder it names,
    /// and only while the session still works in that folder.
    func testAHeldFolderReadsTrustedOnlyWhileItIsStillTheOpenFolder() throws {
        let fixture = try makeFixture()
        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        let other = fixture.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let trusted = fixture.workspace.path
        store.setTrustLevel(.trusted, forProjectRoot: trusted)

        XCTAssertTrue(store.isTrusted(heldRoot: trusted, activeRoot: trusted + "/"))
        XCTAssertFalse(store.isTrusted(heldRoot: trusted, activeRoot: other.path),
                       "a workspace that moved off the trusted folder must be asked again")
        XCTAssertFalse(store.isTrusted(heldRoot: other.path, activeRoot: other.path))
        XCTAssertFalse(store.isTrusted(heldRoot: nil, activeRoot: trusted),
                       "a hold that names no folder is never settled")
    }

    /// Made-up home folder. An answer for it counts for it alone; an answer for
    /// a project covers the folders inside.
    func testTrustInHomeDoesNotReachTheFoldersBelow() throws {
        let fixture = try makeFixture()
        let home = fixture.root.appendingPathComponent("home").resolvingSymlinksInPath()
        let project = home.appendingPathComponent("work/demo")
        let inside = project.appendingPathComponent("Sources")
        let worktree = home.appendingPathComponent("trees/demo")
        let entry = home.appendingPathComponent(".git/worktrees/demo")
        for folder in [inside, worktree, entry] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "gitdir: \(entry.path)\n".write(
            to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8
        )
        try "\(worktree.path)/.git\n".write(
            to: entry.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8
        )
        func store(home: String) -> WorkspaceTrustStore {
            WorkspaceTrustStore(filePath: fixture.store.path, boundaries: {
                BurinPlatformPaths.projectSearchBoundaries(home: home, burinHome: home + "/.burin")
            })
        }
        let trust = store(home: home.path)
        trust.setTrustLevel(.trusted, forProjectRoot: home.path)
        XCTAssertEqual(trust.trustedProject(containing: home.path), home.path)
        for folder in [inside, project, worktree] {
            XCTAssertNil(trust.trustedProject(containing: folder.path), folder.path)
        }
        XCTAssertFalse(trust.allowsProjectPrograms(in: worktree.path))

        // The same answers where that folder is a project and home is elsewhere.
        let elsewhere = store(home: fixture.root.appendingPathComponent("elsewhere/home").path)
        XCTAssertEqual(elsewhere.trustedProject(containing: inside.path), home.path)
        XCTAssertTrue(elsewhere.allowsProjectPrograms(in: worktree.path))

        trust.setTrustLevel(.trusted, forProjectRoot: project.path)
        XCTAssertEqual(trust.trustedProject(containing: inside.path), project.path)
    }

    private func makeFixture() throws -> WorkspaceTrustFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-trust-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let store = root.appendingPathComponent("home/.burin/workspace-trust.json")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return WorkspaceTrustFixture(root: root, workspace: workspace, store: store)
    }

    /// bc#6598. The Rust host writes `derivedFrom` to record that Burin granted
    /// itself trust to a worktree it created. `writeAll` re-encodes the whole
    /// ledger from these structs, so a key this type did not know about was
    /// dropped from *every* entry the first time the IDE recorded any decision
    /// — provenance that evaporates on an unrelated write is not auditable.
    ///
    /// Measured before the fix: the entry survived, the provenance did not.
    func testDerivedProvenanceSurvivesAnUnrelatedWriteFromThisStore() throws {
        let fixture = try makeFixture()
        let ledger: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": "sha256:deadbeef",
                "path": "/tmp/derived-child",
                "trustLevel": "trusted",
                "createdAt": "2026-01-01T00:00:00.000Z",
                "updatedAt": "2026-01-01T00:00:00.000Z",
                "derivedFrom": [
                    "path": "/tmp/parent",
                    "id": "sha256:cafe",
                    "operation": "peer_coordination_isolation_worktree"
                ]
            ]]
        ]
        try FileManager.default.createDirectory(
            at: fixture.store.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONSerialization.data(withJSONObject: ledger).write(to: fixture.store)

        // A decision about a completely different folder.
        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        _ = store.setTrustLevel(.trusted, forProjectRoot: fixture.workspace.path)

        let raw = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fixture.store)) as? [String: Any]
        )
        let entries = try XCTUnwrap(raw["entries"] as? [[String: Any]])
        let derived = try XCTUnwrap(
            entries.first { ($0["id"] as? String) == "sha256:deadbeef" },
            "the derived entry itself must survive"
        )
        let provenance = try XCTUnwrap(
            derived["derivedFrom"] as? [String: Any],
            "provenance must survive an unrelated write"
        )
        XCTAssertEqual(provenance["operation"] as? String, "peer_coordination_isolation_worktree")
        XCTAssertEqual(provenance["path"] as? String, "/tmp/parent")
    }

    /// A user confirming or revoking trust does not make Burin not have created
    /// the tree, so the origin is kept across an explicit decision on that same
    /// path.
    func testDerivedProvenanceSurvivesAnExplicitDecisionOnTheSamePath() throws {
        let fixture = try makeFixture()
        let normalized = WorkspaceTrustStore.normalizedProjectRoot(fixture.workspace.path)
        let ledger: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": WorkspaceTrustStore.workspaceID(for: normalized),
                "path": normalized,
                "trustLevel": "trusted",
                "createdAt": "2026-01-01T00:00:00.000Z",
                "updatedAt": "2026-01-01T00:00:00.000Z",
                "derivedFrom": [
                    "path": "/tmp/parent",
                    "id": "sha256:cafe",
                    "operation": "peer_coordination_isolation_worktree"
                ]
            ]]
        ]
        try FileManager.default.createDirectory(
            at: fixture.store.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONSerialization.data(withJSONObject: ledger).write(to: fixture.store)

        let store = WorkspaceTrustStore(filePath: fixture.store.path)
        let updated = try XCTUnwrap(store.setTrustLevel(.untrusted, forProjectRoot: fixture.workspace.path))

        XCTAssertEqual(updated.trustLevel, .untrusted)
        XCTAssertEqual(updated.derivedFrom?.operation, "peer_coordination_isolation_worktree")
    }

}
