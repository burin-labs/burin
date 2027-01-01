//
//  DelegatedTaskReviewModelTests.swift
//  burin
//
//  Tests for the delegated-task review view model. Each test seeds a
//  fixture git repository with two branches and exercises the model's load,
//  diff selection, and apply flow against real git plumbing.
//

import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class DelegatedTaskReviewModelTests: XCTestCase {

    private var tmpDir: String!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = NSTemporaryDirectory() + "burin-review-model-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: tmpDir)
        tmpDir = nil
        try await super.tearDown()
    }

    // MARK: - Load

    func testLoadPopulatesCommitsFilesAndDefaultMessage() async throws {
        let repo = try await makeFeatureRepo(branch: "feature/load")

        let task = makeTask(
            branch: "feature/load",
            baseRef: "main",
            worktreePath: repo,
            repoPath: repo,
            taskDescription: "Improve the loader"
        )

        let model = DelegatedTaskReviewModel(task: task, parentProjectRoot: repo)
        await model.load()

        XCTAssertFalse(model.commits.isEmpty, "Expected commits between main and feature/load")
        XCTAssertFalse(model.changedFiles.isEmpty, "Expected file changes between main and feature/load")
        XCTAssertNotNil(model.selectedFile)
        XCTAssertEqual(model.commitMessage, "Improve the loader")
        XCTAssertEqual(model.prTitle, "Improve the loader")
        XCTAssertGreaterThanOrEqual(model.summary.filesChanged, 1)
        XCTAssertNil(model.loadError)
    }

    func testLoadReportsErrorWhenMetadataMissing() async {
        let task = makeTask(
            branch: nil,
            baseRef: nil,
            worktreePath: nil,
            repoPath: nil,
            taskDescription: "missing"
        )

        let model = DelegatedTaskReviewModel(task: task, parentProjectRoot: tmpDir)
        await model.load()

        XCTAssertTrue(model.commits.isEmpty)
        XCTAssertTrue(model.changedFiles.isEmpty)
        XCTAssertNotNil(model.loadError)
        XCTAssertTrue(model.hasUnreviewableMetadata)
    }

    /// A read git refuses must not look like a branch with nothing to review:
    /// the screen says why, and opening a pull request stops before the push.
    func testFailedGitReadIsReportedAndStopsThePullRequest() async throws {
        let repo = try await makeFeatureRepo(branch: "feature/bad-base")
        let origin = tmpDir + "/origin.git"
        try await runGit(["init", "--bare", origin], in: repo)
        try await runGit(["remote", "add", "origin", origin], in: repo)

        let task = makeTask(
            branch: "feature/bad-base",
            baseRef: "no-such-base",
            worktreePath: repo,
            repoPath: repo
        )
        let model = DelegatedTaskReviewModel(task: task, parentProjectRoot: repo)
        await model.load()

        let loadError = try XCTUnwrap(model.loadError)
        XCTAssertTrue(loadError.contains("no-such-base"), loadError)

        await model.openPullRequest()

        guard case .failure(let message) = model.actionResult else {
            return XCTFail("Expected the pull request to stop, got \(String(describing: model.actionResult))")
        }
        XCTAssertTrue(message.contains("git diff failed") && message.contains("no-such-base"), message)
        let pushed = try await runGitOutput(["ls-remote", "origin"], in: repo)
        XCTAssertEqual(pushed, "", "The branch was pushed without a review")
    }

    // MARK: - Diff selection caches results

    func testSelectFileLoadsAndCachesDiff() async throws {
        let repo = try await makeFeatureRepo(branch: "feature/cache")

        let task = makeTask(
            branch: "feature/cache",
            baseRef: "main",
            worktreePath: repo,
            repoPath: repo
        )
        let model = DelegatedTaskReviewModel(task: task, parentProjectRoot: repo)
        await model.load()

        guard let file = model.changedFiles.first else {
            XCTFail("Expected at least one changed file, load error: \(model.loadError ?? "none")")
            return
        }

        await model.selectFile(file)
        XCTAssertNotNil(model.fileDiffs[file.path])
        XCTAssertFalse((model.fileDiffs[file.path] ?? []).isEmpty)
    }

    // MARK: - Apply success path

    func testApplySquashMergeSucceeds() async throws {
        let repo = try await makeFeatureRepo(branch: "feature/apply")
        try await runGit(["checkout", "main"], in: repo)

        let task = makeTask(
            branch: "feature/apply",
            baseRef: "main",
            worktreePath: repo,
            repoPath: repo,
            taskDescription: "Squash apply"
        )
        let model = DelegatedTaskReviewModel(task: task, parentProjectRoot: repo)
        model.strategy = .squashMerge
        await model.load()
        model.commitMessage = "Apply review squash"
        await model.apply()

        switch model.actionResult {
        case .success(let message, _):
            XCTAssertTrue(message.contains("feature/apply"))
        case .failure(let message):
            XCTFail("Apply failed: \(message)")
        case .none:
            XCTFail("Expected an action result after apply")
        }

        let logArgs = ["log", "--pretty=format:%s"]
        let log = try await runGitOutput(logArgs, in: repo)
        XCTAssertTrue(log.contains("Apply review squash"))
    }

    // MARK: - Helpers

    private func makeFeatureRepo(branch: String) async throws -> String {
        let path = tmpDir + "/repo-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: path)

        try await runGit(["init", "-b", "main"], in: path)
        try await runGit(["config", "user.email", "burin-tests@example.com"], in: path)
        try await runGit(["config", "user.name", "Burin Tests"], in: path)
        try await runGit(["config", "commit.gpgsign", "false"], in: path)

        try "init\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
        try await runGit(["add", "README.md"], in: path)
        try await runGit(["commit", "-m", "initial"], in: path)

        try await runGit(["checkout", "-b", branch], in: path)
        try "feature\n".write(toFile: path + "/feature.txt", atomically: true, encoding: .utf8)
        try await runGit(["add", "feature.txt"], in: path)
        try await runGit(["commit", "-m", "Add feature"], in: path)

        try "feature\nupdated\n".write(toFile: path + "/feature.txt", atomically: true, encoding: .utf8)
        try await runGit(["add", "feature.txt"], in: path)
        try await runGit(["commit", "-m", "Update feature"], in: path)

        return path
    }

    private func makeTask(
        branch: String?,
        baseRef: String?,
        worktreePath: String?,
        repoPath: String?,
        taskDescription: String = "Test task"
    ) -> HarnDelegatedTask {
        let execution = HarnDelegatedTaskExecution(
            adapter: "worktree",
            repoPath: repoPath,
            worktreePath: worktreePath,
            branch: branch,
            baseRef: baseRef,
            cleanup: "preserve"
        )
        return HarnDelegatedTask(
            workerId: "worker-test",
            workerName: "worker",
            task: taskDescription,
            status: .completed,
            parentStageId: nil,
            startedAt: nil,
            finishedAt: nil,
            runPath: nil,
            snapshotPath: nil,
            hasTranscript: false,
            artifactCount: 0,
            execution: execution,
            artifacts: []
        )
    }

    @discardableResult
    private func runGit(_ args: [String], in dir: String) async throws -> String {
        let service = GitService()
        let result = await service.runGitWithStatus(args, at: dir)
        if result.exitCode != 0 {
            throw GitError.commandFailed("git \(args.joined(separator: " ")) failed: \(result.stderr)")
        }
        return result.stdout
    }

    @discardableResult
    private func runGitOutput(_ args: [String], in dir: String) async throws -> String {
        try await runGit(args, in: dir)
    }
}
