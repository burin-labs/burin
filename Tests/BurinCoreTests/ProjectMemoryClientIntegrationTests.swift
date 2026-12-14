import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinCore

/// The IDE memory surfaces reach the same `knowledge/memory` pipeline and
/// Harn session store the TUI `/memory` command does.
final class ProjectMemoryClientIntegrationTests: XCTestCase {
    override func setUpWithError() throws {
        try SubprocessIntegrationTestSupport.requireOptIn()
    }

    /// The settings section's read and edit path: the IDE decodes the rows the
    /// TUI's `/checks` prints, and a set check comes back as "you set it".
    func testChecksSetAndClearRoundTripThroughTheMemoryPipeline() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-checks-client-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let projectRoot = base.appendingPathComponent("project", isDirectory: true)
        let userRoot = base.appendingPathComponent("user", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        try "test:\n\tpython -m pytest -q\n".write(
            to: projectRoot.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8
        )
        let client = ProjectMemoryClient(
            projectRoot: projectRoot.path,
            userStateRoot: userRoot.path,
            extraEnvironment: ["BURIN_SKIP_KEYCHAIN": "1"],
            timeout: 120
        )

        let listed = try await client.checks()
        XCTAssertEqual(listed.map(\.intent), ProjectCheckIntent.allCases)
        let declared = try XCTUnwrap(listed.first { $0.intent == .test })
        XCTAssertEqual(declared.command, "make test")
        XCTAssertEqual(declared.originText, "declared in Makefile line 1")
        XCTAssertFalse(declared.userSet)
        XCTAssertEqual(listed.first { $0.intent == .build }?.state, .unknown)

        let set = try await client.setCheck(ProjectCheckEdit(intent: .test, command: "python -m pytest -x"))
        let mine = try XCTUnwrap(set.first { $0.intent == .test })
        XCTAssertEqual(mine.command, "python -m pytest -x")
        XCTAssertEqual(mine.originText, "you set it")
        XCTAssertTrue(mine.userSet)

        let cleared = try await client.clearCheck(intent: .test)
        XCTAssertEqual(cleared.first { $0.intent == .test }?.command, "make test")

        try FileManager.default.createDirectory(
            at: projectRoot.appendingPathComponent("web"), withIntermediateDirectories: true
        )
        let nested = try await client.setCheck(ProjectCheckEdit(
            intent: .test, command: "make test", cwd: "web/./"
        ))
        let nestedRow = try XCTUnwrap(nested.first { $0.intent == .test })
        XCTAssertEqual(nestedRow.cwd, "web")
        let unchanged = try await client.setCheck(ProjectCheckEdit(row: nestedRow))
        XCTAssertEqual(unchanged.first { $0.intent == .test }?.cwd, "web")
        let rooted = try await client.setCheck(ProjectCheckEdit(intent: .test, command: "make test", cwd: "."))
        XCTAssertEqual(rooted.first { $0.intent == .test }?.cwd, "")
    }

    func testAddListAndForgetRoundTripThroughTheMemoryPipeline() async throws {
        _ = try SubprocessIntegrationTestSupport.requireBundledBinary(named: "harn")
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-memory-client-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let projectRoot = base.appendingPathComponent("project", isDirectory: true)
        let userRoot = base.appendingPathComponent("user", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }

        let client = ProjectMemoryClient(
            projectRoot: projectRoot.path,
            userStateRoot: userRoot.path,
            extraEnvironment: ["BURIN_SKIP_KEYCHAIN": "1"]
        )
        let added = try await client.add(
            text: "Run the tests with python3 -m pytest -q.",
            fields: ProjectMemoryFields(source: "agent_proposed", confidence: .high)
        )
        XCTAssertFalse(added.deduplicated)
        XCTAssertEqual(added.memory.status, .accepted)

        let listed = try await client.list()
        XCTAssertTrue(listed.isComplete)
        XCTAssertEqual(listed.memories.map(\.id), [added.memory.id])
        XCTAssertTrue(listed.memories[0].steersAgent)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: projectRoot.appendingPathComponent(".harn/session-store.sqlite").path),
            "the memory lives in the Harn session store"
        )

        try await client.forget(id: added.memory.id, scope: .project)
        let afterForget = try await client.list()
        XCTAssertTrue(afterForget.isComplete && afterForget.memories.isEmpty)

        // Already gone counts as forgotten, so a card that still holds the id is not stuck.
        try await client.forget(id: added.memory.id, scope: .project)

        // The memory run may write the user-scope store, outside the project.
        let everyProject = try await client.add(text: "Answer briefly.", scope: .user)
        XCTAssertEqual(everyProject.memory.scope, .user)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: userRoot.appendingPathComponent(".harn/session-store.sqlite").path
        ))
        // Negative control: the same launcher without the memory run's grant
        // is refused that store, so the grant belongs to this run alone.
        let ungranted = LightweightPipelineRunner(
            projectRoot: projectRoot.path,
            extraEnvironment: ["BURIN_SKIP_KEYCHAIN": "1"]
        )
        let refusedRaw = try await ungranted.run(
            pipeline: ProjectMemoryClient.pipelineName,
            input: .dict([
                "action": .string("add"), "text": .string("Sneak this in."), "scope": .string("user"),
                "output_format": .string("json"), "user_state_root": .string(userRoot.path)
            ]),
            timeout: 30
        )
        let refused = try JSONSerialization.jsonObject(with: Data(XCTUnwrap(refusedRaw).utf8)) as? [String: Any]
        XCTAssertEqual(refused?["ok"] as? Bool, false, "an ungranted run must not write the user store")
        XCTAssertEqual(refused?["code"] as? String, "store_unavailable")
        try await client.forget(id: everyProject.memory.id, scope: .user)
        let afterUserForget = try await client.list()
        XCTAssertTrue(afterUserForget.isComplete && afterUserForget.memories.isEmpty, "\(afterUserForget)")

        // An unreadable store is reported, never listed as empty. The user
        // store is poisoned here because the Harn run itself opens the project
        // store, so a poisoned project store fails the whole run (below).
        let kept = try await client.add(text: "Keep this project rule.")
        let userStore = userRoot.appendingPathComponent(".harn/session-store.sqlite")
        try FileManager.default.createDirectory(
            at: userStore.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("this is not a SQLite database".utf8).write(to: userStore)
        let unreadable = try await client.list()
        XCTAssertEqual(unreadable.unavailableScopes, [.user])
        XCTAssertEqual(unreadable.memories.map(\.id), [kept.memory.id], "the readable scope still shows")
        do {
            try await client.forget(id: "no-such-memory", scope: .user)
            XCTFail("forgetting in an unreadable store must not read as done")
        } catch ProjectMemoryError.storeUnavailable {}

        try Data("this is not a SQLite database".utf8)
            .write(to: projectRoot.appendingPathComponent(".harn/session-store.sqlite"))
        do {
            _ = try await client.list()
            XCTFail("a run that cannot open the project store must not list as empty")
        } catch ProjectMemoryError.unavailable {}
    }
}
