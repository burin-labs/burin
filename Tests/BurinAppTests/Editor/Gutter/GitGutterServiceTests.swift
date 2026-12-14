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
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-gutter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String]) throws {
            let result = try SubprocessDrain.run(
                executable: "/usr/bin/git", arguments: arguments,
                currentDirectory: root.path, environment: [:], timeout: 10,
                drainQueueLabel: "burin.test.gutter"
            )
            XCTAssertEqual(result.exitCode, 0)
        }
        try git(["init", "--quiet"])
        let file = root.appendingPathComponent("example.txt")
        let old = "first\nold\nlast"
        try old.write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "example.txt"])
        try git(["-c", "user.name=Gutter test", "-c", "user.email=gutter@example.invalid",
                 "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                 "commit", "--quiet", "-m", "Fixture"])
        let service = GitGutterService()
        let new = "first\nnew\nextra\nlast"
        await service.computeGutter(forFile: file.path, currentContent: new)
        XCTAssertEqual(service.gutterInfo[file.path]?.lineStatus, [2: .modified, 3: .added])
        let lines = DiffEngine.diff(oldText: old, newText: new).flatMap(\.lines)
        XCTAssertEqual(lines.filter { $0.type == .deletion }.map(\.text), ["old"])
        XCTAssertEqual(lines.filter { $0.type == .addition }.map(\.text), ["new", "extra"])
        await service.computeGutter(forFile: file.path, currentContent: old)
        XCTAssertEqual(service.gutterInfo[file.path]?.lineStatus, [:])
    }
}
