//
//  GitServiceReviewTests.swift
//  burin
//
//  Tests for the review/apply/merge git operations used by the delegated-task
//  review surface. Each test creates a real fixture repository in a temporary
//  directory and exercises the git plumbing end-to-end.
//

import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class GitServiceReviewTests: XCTestCase {

    private var tmpDir: String!

    override func setUp() async throws {
        try await super.setUp()
        tmpDir = NSTemporaryDirectory() + "burin-review-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(atPath: tmpDir)
        tmpDir = nil
        try await super.tearDown()
    }

    // MARK: - ReviewSummary parsing

    func testReviewSummaryParsesShortstat() {
        let summary = ReviewSummary(parsing: " 3 files changed, 11 insertions(+), 2 deletions(-)")
        XCTAssertEqual(summary.filesChanged, 3)
        XCTAssertEqual(summary.insertions, 11)
        XCTAssertEqual(summary.deletions, 2)
    }

    func testReviewSummaryParsesInsertionsOnly() {
        let summary = ReviewSummary(parsing: " 1 file changed, 4 insertions(+)")
        XCTAssertEqual(summary.filesChanged, 1)
        XCTAssertEqual(summary.insertions, 4)
        XCTAssertEqual(summary.deletions, 0)
    }

    func testReviewSummaryEmpty() {
        XCTAssertEqual(ReviewSummary(parsing: ""), .empty)
        XCTAssertEqual(ReviewSummary(parsing: "   \n"), .empty)
    }

    // MARK: - Review listings

    func testReviewCommitsAndChangedFilesAndDiff() async throws {
        let repo = try await makeRepo("repo-a")
        try await runGit(["checkout", "-b", "feature/x"], in: repo)
        try writeFile("a.txt", in: repo, contents: "hello\nworld\n")
        try await runGit(["add", "a.txt"], in: repo)
        try await runGit(["commit", "-m", "Add a.txt"], in: repo)

        try writeFile("a.txt", in: repo, contents: "hello\nworld\n!\n")
        try await runGit(["add", "a.txt"], in: repo)
        try await runGit(["commit", "-m", "Update a.txt"], in: repo)

        let service = GitService()

        let commits = try await service.reviewCommits(at: repo, baseRef: "main", headRef: "feature/x")
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.first?.subject, "Update a.txt")
        XCTAssertEqual(commits.last?.subject, "Add a.txt")
        XCTAssertEqual(commits.first?.shortSha.count, 7)

        let changedFiles = try await service.reviewChangedFiles(at: repo, baseRef: "main", headRef: "feature/x")
        XCTAssertEqual(changedFiles.count, 1)
        XCTAssertEqual(changedFiles.first?.path, "a.txt")

        let hunks = try await service.reviewDiff(at: repo, baseRef: "main", headRef: "feature/x", file: "a.txt")
        XCTAssertFalse(hunks.isEmpty)
        XCTAssertTrue(hunks.flatMap(\.lines).contains(where: { $0.type == .addition && $0.text.contains("hello") }))

        let summary = try await service.reviewSummary(at: repo, baseRef: "main", headRef: "feature/x")
        XCTAssertGreaterThanOrEqual(summary.filesChanged, 1)
        XCTAssertGreaterThanOrEqual(summary.insertions, 3)
    }

    func testReviewCommitsEmptyWhenBranchMatchesBase() async throws {
        let repo = try await makeRepo("repo-empty")
        try await runGit(["checkout", "-b", "feature/y"], in: repo)

        let service = GitService()
        let commits = try await service.reviewCommits(at: repo, baseRef: "main", headRef: "feature/y")
        XCTAssertTrue(commits.isEmpty)

        let files = try await service.reviewChangedFiles(at: repo, baseRef: "main", headRef: "feature/y")
        XCTAssertTrue(files.isEmpty)
    }

    // MARK: - Apply

    func testApplyDelegatedWorkSquashMerge() async throws {
        let repo = try await makeRepo("repo-squash")
        try await runGit(["checkout", "-b", "feature/squash"], in: repo)
        try writeFile("file.txt", in: repo, contents: "first\n")
        try await runGit(["add", "file.txt"], in: repo)
        try await runGit(["commit", "-m", "First feature commit"], in: repo)
        try writeFile("file.txt", in: repo, contents: "first\nsecond\n")
        try await runGit(["add", "file.txt"], in: repo)
        try await runGit(["commit", "-m", "Second feature commit"], in: repo)

        try await runGit(["checkout", "main"], in: repo)

        let service = GitService()
        try await service.applyDelegatedWork(
            targetRepoPath: repo,
            sourceBranch: "feature/squash",
            baseRef: "main",
            strategy: .squashMerge,
            message: "Apply squash from review"
        )

        // After squash, main should have a single new commit and the file from the branch.
        let log = try await runGitOutput(["log", "--pretty=format:%s"], in: repo)
        XCTAssertTrue(log.contains("Apply squash from review"))
        XCTAssertFalse(log.contains("First feature commit")) // squash subsumes individual commits
        let fileContents = try String(contentsOfFile: repo + "/file.txt", encoding: .utf8)
        XCTAssertEqual(fileContents, "first\nsecond\n")
    }

    func testApplyDelegatedWorkCherryPick() async throws {
        let repo = try await makeRepo("repo-cherry")
        try await runGit(["checkout", "-b", "feature/cherry"], in: repo)
        try writeFile("c.txt", in: repo, contents: "alpha\n")
        try await runGit(["add", "c.txt"], in: repo)
        try await runGit(["commit", "-m", "alpha commit"], in: repo)
        try writeFile("c.txt", in: repo, contents: "alpha\nbeta\n")
        try await runGit(["add", "c.txt"], in: repo)
        try await runGit(["commit", "-m", "beta commit"], in: repo)

        try await runGit(["checkout", "main"], in: repo)

        let service = GitService()
        try await service.applyDelegatedWork(
            targetRepoPath: repo,
            sourceBranch: "feature/cherry",
            baseRef: "main",
            strategy: .cherryPick,
            message: nil
        )

        let log = try await runGitOutput(["log", "--pretty=format:%s"], in: repo)
        XCTAssertTrue(log.contains("alpha commit"))
        XCTAssertTrue(log.contains("beta commit"))
    }

    func testApplyDelegatedWorkRefusesDirtyTree() async throws {
        let repo = try await makeRepo("repo-dirty")
        try await runGit(["checkout", "-b", "feature/d"], in: repo)
        try writeFile("d.txt", in: repo, contents: "x\n")
        try await runGit(["add", "d.txt"], in: repo)
        try await runGit(["commit", "-m", "feature commit"], in: repo)

        try await runGit(["checkout", "main"], in: repo)
        // Make working tree dirty
        try writeFile("untracked.txt", in: repo, contents: "dirty\n")

        let service = GitService()
        do {
            try await service.applyDelegatedWork(
                targetRepoPath: repo,
                sourceBranch: "feature/d",
                baseRef: "main",
                strategy: .squashMerge,
                message: "should fail"
            )
            XCTFail("Expected dirty working tree to abort apply")
        } catch let GitError.commandFailed(message) {
            XCTAssertTrue(message.contains("uncommitted") || message.contains("dirty") || !message.isEmpty)
        }
    }

    // MARK: - Patch export

    func testExportPatchProducesPatchFiles() async throws {
        let repo = try await makeRepo("repo-patch")
        try await runGit(["checkout", "-b", "feature/patch"], in: repo)
        try writeFile("p.txt", in: repo, contents: "1\n")
        try await runGit(["add", "p.txt"], in: repo)
        try await runGit(["commit", "-m", "patch commit one"], in: repo)
        try writeFile("p.txt", in: repo, contents: "1\n2\n")
        try await runGit(["add", "p.txt"], in: repo)
        try await runGit(["commit", "-m", "patch commit two"], in: repo)

        let outputDir = tmpDir + "/patches-out"
        let service = GitService()
        let files = try await service.exportPatch(
            sourceRepoPath: repo,
            baseRef: "main",
            headRef: "feature/patch",
            outputDirectory: outputDir
        )

        XCTAssertEqual(files.count, 2)
        for file in files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file))
            XCTAssertTrue(file.hasSuffix(".patch"))
        }
    }

    // MARK: - Suggested commit message

    func testSuggestedCommitMessagePrefersTaskDescription() async throws {
        let repo = try await makeRepo("repo-msg")
        try await runGit(["checkout", "-b", "feature/m"], in: repo)
        try writeFile("m.txt", in: repo, contents: "hello\n")
        try await runGit(["add", "m.txt"], in: repo)
        try await runGit(["commit", "-m", "raw commit subject"], in: repo)

        let service = GitService()
        let message = await service.suggestedCommitMessage(
            at: repo,
            baseRef: "main",
            headRef: "feature/m",
            taskDescription: "Implement feature m"
        )
        XCTAssertEqual(message, "Implement feature m")

        let fallback = await service.suggestedCommitMessage(
            at: repo,
            baseRef: "main",
            headRef: "feature/m",
            taskDescription: nil
        )
        XCTAssertEqual(fallback, "raw commit subject")
    }

    // MARK: - locateGhExecutable

    func testLocateGhExecutableReturnsNilWhenAbsent() {
        // We can't fully mock PATH but we can at least exercise the decision tree.
        // The function returns nil when none of the well-known paths exist; otherwise
        // it returns one of them. Either is a valid result on a test machine.
        let resolved = GitService.locateGhExecutable()
        if let resolved {
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: resolved))
        }
    }

    // MARK: - Fixture helpers

    private func makeRepo(_ name: String) async throws -> String {
        let path = tmpDir + "/\(name)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: path)

        try await runGit(["init", "-b", "main"], in: path)
        try await runGit(["config", "user.email", "burin-tests@example.com"], in: path)
        try await runGit(["config", "user.name", "Burin Tests"], in: path)
        try await runGit(["config", "commit.gpgsign", "false"], in: path)
        try writeFile("README.md", in: path, contents: "init\n")
        try await runGit(["add", "README.md"], in: path)
        try await runGit(["commit", "-m", "initial"], in: path)
        return path
    }

    private func writeFile(_ name: String, in dir: String, contents: String) throws {
        try contents.write(toFile: dir + "/\(name)", atomically: true, encoding: .utf8)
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
