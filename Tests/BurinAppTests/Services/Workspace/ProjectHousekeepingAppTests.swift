import XCTest
@testable import BurinApp
@testable import BurinCore

/// The app's own tidying: copies of unsaved text, and worktrees.
@MainActor
final class ProjectHousekeepingAppTests: XCTestCase {
    private var temporary: URL!
    private var project: URL { temporary.appendingPathComponent("project") }
    private var other: URL { temporary.appendingPathComponent("other") }

    override func setUp() async throws {
        temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("burin-housekeeping-\(UUID().uuidString)")
        try write("theirs", to: other.appendingPathComponent("notes.txt"))
        try write("theirs", to: other.appendingPathComponent("unsaved/notes.txt"))
        try write("theirs", to: other.appendingPathComponent("sub/notes.txt"))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        UnsavedChangesManager.shared.openDocuments.removeAll()
        UnsavedChangesManager.shared.projectRoot = nil
        try? FileManager.default.removeItem(at: temporary)
    }

    private func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func link(_ relativePath: String, to target: URL) throws {
        // Nothing real may ever be behind a link in these tests.
        guard target.standardizedFileURL.path.hasPrefix(temporary.path + "/") else { throw CocoaError(.fileWriteNoPermission) }
        let link = project.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    }

    private func assertOtherIsUntouched(line: UInt = #line) throws {
        XCTAssertEqual(
            try FileManager.default.subpathsOfDirectory(atPath: other.path).sorted(),
            ["notes.txt", "sub", "sub/notes.txt", "unsaved", "unsaved/notes.txt"], line: line
        )
        XCTAssertEqual(try String(contentsOf: other.appendingPathComponent("sub/notes.txt"), encoding: .utf8), "theirs", line: line)
    }

    private func editAFile() -> UnsavedChangesManager {
        let manager = UnsavedChangesManager.shared
        manager.openDocuments.removeAll()
        manager.projectRoot = project.path
        let document = DocumentModel(filePath: project.appendingPathComponent("main.swift").path)
        document.change(to: "unsaved", basedOn: document.content)
        manager.openDocuments[document.filePath] = document
        return manager
    }

    func testCopiesOfUnsavedTextLeaveALinkedFolderAlone() throws {
        for linked in [".burin", ".burin/unsaved"] {
            try link(linked, to: other)
            let manager = editAFile()
            manager.cacheUnsavedContent()
            try assertOtherIsUntouched()
            manager.clearCache()
            try assertOtherIsUntouched()
            try FileManager.default.removeItem(at: project)
        }
    }

    func testCopiesOfUnsavedTextReplaceOnlyEachOther() throws {
        let unsaved = project.appendingPathComponent(".burin/unsaved")
        try write("theirs", to: unsaved.appendingPathComponent("notes.txt"))
        try write("old", to: unsaved.appendingPathComponent("old.burin-unsaved"))
        let manager = editAFile()
        manager.cacheUnsavedContent()
        XCTAssertEqual(manager.cachedFilePaths(), [project.appendingPathComponent("main.swift").path])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: unsaved.path).count, 2)
        manager.clearCache()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: unsaved.path), ["notes.txt"])
    }

    /// `project` is the new worktree here, as Git checked it out.
    func testAWorktreeIsNotFilledThroughALink() throws {
        let parent = temporary.appendingPathComponent("parent")
        try write("ours", to: parent.appendingPathComponent("cache/sub/notes.txt"))
        for platform in [WorktreeSyncPlatform.macOS, .linux] {
            for strategy in [WorktreeSyncStrategy.copy, .auto] {
                for replaces in [true, false] {
                    for (linked, path, target) in [("cache", "cache/sub", other), ("cache", "cache", other), ("cache/sub", "cache", other.appendingPathComponent("sub"))] {
                        if platform == .linux, linked == "cache/sub" { continue }
                        try link(linked, to: target)
                        let manifest = WorktreeSyncManifest(paths: [
                            WorktreeSyncPath(path: path, strategy: strategy, deleteExtraneous: replaces)
                        ])
                        _ = WorktreeDispatcher.dispatch(manifest: manifest, worktreePath: project.path, from: parent.path, platform: platform)
                        XCTAssertEqual(
                            try? String(contentsOf: other.appendingPathComponent("sub/notes.txt"), encoding: .utf8), "theirs",
                            "\(platform) \(strategy) replaces: \(replaces), \(linked) linked, \(path) copied"
                        )
                        try? FileManager.default.removeItem(at: other)
                        try write("theirs", to: other.appendingPathComponent("sub/notes.txt"))
                        // Older than the parent's, so that copying would replace it.
                        try FileManager.default.setAttributes(
                            [.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: other.appendingPathComponent("sub/notes.txt").path
                        )
                        try FileManager.default.removeItem(at: project)
                    }
                }
            }
        }
    }

    func testAWorktreeIsNotCleanedUpThroughALink() throws {
        try link("node_modules", to: other)
        try RepoEnvironmentProfile(
            artifactPolicies: [RepoArtifactPolicy(path: "ios/sub", strategy: .exclude, reason: "Made when built.")]
        ).save(projectRoot: project.path)
        try link("ios", to: other)

        let result = WorktreeRemovalArtifactCleaner.cleanDisposableArtifacts(at: project.path)

        try assertOtherIsUntouched()
        XCTAssertTrue(result.removedPaths.contains("node_modules"), "the link itself goes")
        XCTAssertNotNil(result.failures["ios/sub"])
    }
}
