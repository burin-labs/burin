import XCTest
import BurinCore
@testable import BurinApp

final class GitGutterServiceTests: XCTestCase {
    func testChangeBlocksKeepGutterCoordinates() {
        let cases: [((old: [String], new: [String]), [Int: GitLineStatus])] = [
            (([], []), [:]),
            ((["a", "b"], ["a", "b"]), [:]),
            (([], ["a", "b"]), [1: .added, 2: .added]),
            (([""], []), [1: .deleted]),
            ((["a", "b"], ["a"]), [2: .deleted]),
            ((["a", "b", "c"], ["a", "B", "c"]), [2: .modified]),
            ((["a", "b", "c"], ["a", "B", "extra", "c"]), [2: .modified, 3: .added]),
            ((["a", "b", "extra", "c"], ["a", "B", "c"]), [2: .modified, 3: .deleted]),
            ((["a", "", ""], ["a", ""]), [3: .deleted]),
            ((["same", "界", "same"], ["same", "🌱", "same"]), [2: .modified])
        ]
        for (inputs, expected) in cases {
            XCTAssertEqual(GitGutterService.computeLineDiff(old: inputs.old, new: inputs.new).lineStatus,
                           expected, "\(inputs)")
        }
    }

    func testLargeFileKeepsUnchangedLinesUnmarked() {
        let old = (0..<3500).map { "line \($0)" }
        XCTAssertTrue(GitGutterService.computeLineDiff(old: old, new: old).lineStatus.isEmpty)
        var new = old
        new[1750] = "changed"
        XCTAssertEqual(GitGutterService.computeLineDiff(old: old, new: new).lineStatus,
                       [1751: .modified])
    }

    @MainActor
    func testGitHeadToGutterAndPreview() async throws {
        let repository = try GutterRepository()
        defer { repository.remove() }
        let old = "first\nold\nlast"
        let file = try repository.commit(old)
        let service = GitGutterService()
        let new = "first\nnew\nextra\nlast"
        await service.computeGutter(forFile: file, currentContent: new)
        XCTAssertEqual(service.gutterInfo[file]?.lineStatus, [2: .modified, 3: .added])
        let lines = DiffEngine.diff(oldText: old, newText: new).flatMap(\.lines)
        XCTAssertEqual(lines.filter { $0.type == .deletion }.map(\.text), ["old"])
        XCTAssertEqual(lines.filter { $0.type == .addition }.map(\.text), ["new", "extra"])
        await service.computeGutter(forFile: file, currentContent: old)
        XCTAssertEqual(service.gutterInfo[file]?.lineStatus, [:])
    }

    /// Git blocks once its output fills the pipe (64 KB), so a service that
    /// waits for exit before reading never returns.
    @MainActor
    func testTrackedFileLargerThanPipeBufferGetsMarks() async throws {
        let repository = try GutterRepository()
        defer { repository.remove() }
        var lines = (0..<20_000).map { "line \($0)" }
        let file = try repository.commit(lines.joined(separator: "\n"))
        lines[10_000] = "changed"
        let edited = lines.joined(separator: "\n")
        XCTAssertGreaterThan(edited.utf8.count, 128 * 1024)

        let service = GitGutterService()
        let finished = expectation(description: "gutter computed")
        Task {
            await service.computeGutter(forFile: file, currentContent: edited)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 30)
        XCTAssertEqual(service.gutterInfo[file]?.lineStatus, [10_001: .modified])
    }

    /// HEAD text is reused only while HEAD stays put, in a main checkout and in
    /// a linked worktree, whose branch lives in the repository it shares.
    @MainActor
    func testCommittedTextFollowsHead() async throws {
        let repository = try GutterRepository()
        defer { repository.remove() }
        _ = try repository.commit("old")
        let linked = repository.root.deletingLastPathComponent().appendingPathComponent("linked")
        try repository.git(["worktree", "add", "--quiet", "-b", "linked", linked.path])

        for checkout in [repository.root, linked] {
            let service = GitGutterService()
            let file = checkout.appendingPathComponent("example.txt").path
            func expect(_ status: [Int: GitLineStatus], _ step: String) async {
                await service.computeGutter(forFile: file, currentContent: "new")
                XCTAssertEqual(service.gutterInfo[file]?.lineStatus, status, "\(checkout.lastPathComponent): \(step)")
            }
            await expect([1: .modified], "first read")

            // Without its objects Git cannot answer, so these marks need no process.
            let objects = repository.root.appendingPathComponent(".git/objects")
            let hidden = repository.root.appendingPathComponent(".git/hidden-objects")
            try FileManager.default.moveItem(at: objects, to: hidden)
            await expect([1: .modified], "unchanged HEAD")
            try FileManager.default.moveItem(at: hidden, to: objects)

            _ = try repository.commit("new", in: checkout)
            await expect([:], "commit")
            try repository.git(["reset", "--quiet", "--hard", "HEAD~1"], in: checkout)
            await expect([1: .modified], "reset")
            try repository.git(["checkout", "--quiet", "--detach", "HEAD@{1}"], in: checkout)
            await expect([:], "checkout of a commit")
            try repository.git(["checkout", "--quiet", "-"], in: checkout)
            await expect([1: .modified], "checkout of a branch")
            _ = try repository.commit("new", in: checkout)
            try repository.git(["pack-refs", "--all"], in: checkout)
            await expect([:], "commit with packed refs")
            try repository.git(["reset", "--quiet", "--hard", "HEAD~1"], in: checkout)
            await expect([1: .modified], "reset over packed refs")
        }
    }
}

private struct GutterRepository {
    let root: URL
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-gutter-\(UUID().uuidString)")
        root = directory.appendingPathComponent("main")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git(["init", "--quiet"])
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func git(_ arguments: [String], in checkout: URL? = nil) throws {
        let result = try SubprocessDrain.run(
            executable: "/usr/bin/git",
            arguments: ["-c", "user.name=Gutter test", "-c", "user.email=gutter@example.invalid",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments,
            currentDirectory: (checkout ?? root).path, environment: [:], timeout: 10,
            drainQueueLabel: "burin.test.gutter"
        )
        XCTAssertEqual(result.exitCode, 0, result.stderr)
    }

    /// Commits `text` as the tracked file and returns the file's path.
    func commit(_ text: String, in checkout: URL? = nil) throws -> String {
        let file = (checkout ?? root).appendingPathComponent("example.txt")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "example.txt"], in: checkout)
        try git(["commit", "--quiet", "-m", "Fixture"], in: checkout)
        return file.path
    }
}
