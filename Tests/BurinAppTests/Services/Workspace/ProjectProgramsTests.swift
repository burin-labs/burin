import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class ProjectProgramsTests: XCTestCase {
    private var root = ""

    override func setUp() async throws {
        root = NSTemporaryDirectory() + "project-programs-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root + "/.burin", withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        WorkspaceTrustStore.shared.forget(projectRoot: root)
        try? FileManager.default.removeItem(atPath: root)
    }

    private func trust() { WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root) }

    func testTheProjectsTestCommandWaitsForTrust() async throws {
        let marker = root + "/ran"
        let runner = TestRunnerService.shared
        let previous = runner.config
        defer { runner.config = previous }
        runner.config = TestRunnerConfig(testAllCommand: "touch '\(marker)'", testFileCommand: "", testSingleCommand: "")

        runner.runAllTests(projectRoot: root)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))

        trust()
        runner.runAllTests(projectRoot: root)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
    }

    func testAWorktreesSetupCommandWaitsForTrust() async throws {
        try WorktreeLifecyclePlanStore.write(WorktreeLifecyclePlan(setupCommands: [
            WorktreeLifecycleCommand(id: "one", label: "one", command: "touch ran", timeoutSeconds: 20)
        ]), projectRoot: root)
        let held = await WorktreeLifecycleRunner.run(phase: .setup, projectRoot: root)
        XCTAssertEqual(held.failureSummary, ProjectPrograms.needsTrustMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/ran"))

        trust()
        let ran = await WorktreeLifecycleRunner.run(phase: .setup, projectRoot: root)
        XCTAssertTrue(ran.isSuccessful, ran.failureSummary ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/ran"))
    }

    func testWorkUnderWayFinishesWhenTrustIsTakenAwayAndNothingNewStarts() async throws {
        let git = GitService()
        trust()
        for arguments in [["init", "-q"], ["config", "user.name", "t"], ["config", "user.email", "t@example.com"]] {
            _ = await git.runGitWithStatus(arguments, at: root)
        }
        let hook = root + "/.git/hooks/pre-commit"
        try FileManager.default.createDirectory(atPath: root + "/.git/hooks", withIntermediateDirectories: true)
        try "#!/bin/sh\n: > started\nsleep 1\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)

        let folder = root
        let commit = Task { await git.runGitWithStatus(["commit", "--allow-empty", "-m", "one"], at: folder) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: root + "/started") {
            try await Task.sleep(for: .milliseconds(50))
        }
        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: root)
        let finished = await commit.value
        XCTAssertEqual(finished.exitCode, 0, finished.stderr)
        let next = await git.runGitWithStatus(["commit", "--allow-empty", "-m", "two"], at: root)
        XCTAssertEqual(next.stderr, GitService.needsTrustMessage)
        let count = await git.runGit(["rev-list", "--count", "HEAD"], at: root)
        XCTAssertEqual(count, "1\n")
    }

    func testSourceControlReadsBeforeTrustAndChangesAfterIt() async throws {
        let git = GitService()
        trust()
        let created = await git.runGitWithStatus(["init", "-q"], at: root)
        XCTAssertEqual(created.exitCode, 0, created.stderr)
        WorkspaceTrustStore.shared.forget(projectRoot: root)

        try "new".write(toFile: root + "/note.txt", atomically: true, encoding: .utf8)
        let status = await git.getStatus(at: root)
        XCTAssertEqual(status.map(\.path), ["note.txt"])
        let held = await git.runGitWithStatus(["add", "note.txt"], at: root)
        XCTAssertEqual(held.stderr, GitService.needsTrustMessage)
        trust()
        let staged = await git.runGitWithStatus(["add", "note.txt"], at: root)
        XCTAssertEqual(staged.exitCode, 0, staged.stderr)
    }
}
