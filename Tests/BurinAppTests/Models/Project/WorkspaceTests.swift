//
//  WorkspaceTests.swift
//  BurinAppTests
//

import Foundation
import XCTest
@testable import BurinApp
import AcceptanceSupport

final class WorkspaceTests: XCTestCase {

    func testWorkspaceCreationNormalizesPrimaryRoot() {
        let workspace = Workspace(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000001130")!,
            primaryPath: "/tmp/test/."
        )

        XCTAssertEqual(Workspace(primaryPath: "/tmp/test/.").id, Workspace(primaryPath: "/tmp/test").id)
        XCTAssertEqual(workspace.primary.path, "/tmp/test")
        XCTAssertEqual(workspace.primary.displayName, "test")
        XCTAssertTrue(workspace.additionalRoots.isEmpty)
        XCTAssertTrue(workspace.worktrees.isEmpty)
        XCTAssertTrue(workspace.openFiles.isEmpty)
        XCTAssertNil(workspace.activeFileId)
    }

    func testMountedRootUsesRawCodableMountMode() throws {
        let root = MountedRoot(
            path: "/tmp/../tmp/deps",
            mountMode: .readOnly,
            mountedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let data = try JSONEncoder().encode(root)
        let decoded = try JSONDecoder().decode(MountedRoot.self, from: data)

        XCTAssertEqual(decoded.path, "/tmp/deps")
        XCTAssertEqual(decoded.mountMode, .readOnly)
    }

    func testAllRootPathsIncludesPrimaryAndMountedRoots() {
        let workspace = Workspace(
            primaryPath: "/tmp/app",
            additionalRoots: [
                MountedRoot(path: "/tmp/lib", mountMode: .extend),
                MountedRoot(path: "/tmp/docs", mountMode: .readOnly),
                MountedRoot(path: "/tmp/app/.", mountMode: .sandboxed),
                MountedRoot(path: "/tmp/sandbox", mountMode: .sandboxed)
            ]
        )

        XCTAssertEqual(workspace.allRootPaths, ["/tmp/app", "/tmp/lib", "/tmp/docs", "/tmp/sandbox"])
        XCTAssertEqual(workspace.toolAdditionalRootPaths, ["/tmp/lib", "/tmp/sandbox"])
        XCTAssertEqual(workspace.readOnlyAdditionalRootPaths, ["/tmp/docs"])
    }

    func testAddOrUpdateAdditionalRootDedupesPrimaryAndUpdatesMode() {
        var workspace = Workspace(primaryPath: "/tmp/app")

        XCTAssertEqual(
            workspace.addOrUpdateAdditionalRoot(path: "/tmp/app/.", mountMode: .readOnly),
            .primaryRoot
        )
        XCTAssertTrue(workspace.additionalRoots.isEmpty)

        XCTAssertEqual(
            workspace.addOrUpdateAdditionalRoot(path: "/tmp/lib/.", mountMode: .readOnly),
            .added
        )
        XCTAssertEqual(workspace.additionalRoots.map(\.path), ["/tmp/lib"])
        XCTAssertEqual(workspace.readOnlyAdditionalRootPaths, ["/tmp/lib"])

        XCTAssertEqual(
            workspace.addOrUpdateAdditionalRoot(path: "/tmp/lib", mountMode: .readOnly),
            .alreadyMounted
        )

        XCTAssertEqual(
            workspace.addOrUpdateAdditionalRoot(path: "/tmp/lib", mountMode: .extend),
            .updated
        )
        XCTAssertEqual(workspace.additionalRoots.first?.mountMode, .extend)
        XCTAssertEqual(workspace.toolAdditionalRootPaths, ["/tmp/lib"])
    }

    func testReanchorPrimaryRootClearsMountedRootsAndKeepsOpenFiles() {
        let activeFile = OpenFile(name: "old.swift", path: "/tmp/app/old.swift", content: "old")
        var workspace = Workspace(
            primaryPath: "/tmp/app",
            additionalRoots: [MountedRoot(path: "/tmp/lib", mountMode: .readOnly)],
            worktrees: [Worktree(path: "/tmp/app", branch: "main", isDetached: false, isCurrent: true)],
            openFiles: [activeFile],
            activeFileId: activeFile.id
        )

        XCTAssertEqual(workspace.reanchorPrimary(path: "/tmp/next/."), .reanchored)
        XCTAssertEqual(workspace.primary.path, "/tmp/next")
        XCTAssertTrue(workspace.additionalRoots.isEmpty)
        XCTAssertTrue(workspace.worktrees.isEmpty)
        XCTAssertEqual(workspace.openFiles, [activeFile])
        XCTAssertEqual(workspace.activeFileId, activeFile.id)

        XCTAssertEqual(workspace.reanchorPrimary(path: "/tmp/next"), .alreadyPrimary)
    }

    func testDefaultWorkspaceMountModeSettingsDefaultsToReadOnly() {
        let suiteName = "DefaultWorkspaceMountModeSettings-\(UUID().uuidString)"
        let defaults = TestUserDefaults.suite(suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(DefaultWorkspaceMountModeSettings.load(defaults: defaults), .readOnly)

        DefaultWorkspaceMountModeSettings.set(.sandboxed, defaults: defaults)
        XCTAssertEqual(DefaultWorkspaceMountModeSettings.load(defaults: defaults), .sandboxed)

        defaults.set("bogus", forKey: DefaultWorkspaceMountModeSettings.defaultsKey)
        XCTAssertEqual(DefaultWorkspaceMountModeSettings.load(defaults: defaults), .readOnly)
    }

    @MainActor
    func testFileSystemModelUpdatesWorkspaceWorktreesWithoutChangingPrimaryRoot() {
        let model = FileSystemModel()
        model.workspace = Workspace(primaryPath: "/tmp/app")

        model.updateWorkspaceWorktrees([
            Worktree(path: "/tmp/app", branch: "main", isDetached: false, isCurrent: true),
            Worktree(path: "/tmp/app-feature", branch: "feature/ui", isDetached: false, isCurrent: false)
        ])

        XCTAssertEqual(model.workspace?.primary.path, "/tmp/app")
        XCTAssertEqual(model.workspace?.worktrees.map(\.branch), ["main", "feature/ui"])
    }

    func testOpenAndCloseFile() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burin-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("test.swift")
        try "let value = 1\n".write(to: file, atomically: true, encoding: .utf8)

        var workspace = Workspace(primaryPath: root.path)
        try workspace.openFile(at: file.path)

        XCTAssertEqual(workspace.openFiles.count, 1)
        XCTAssertEqual(workspace.openFiles.first?.name, "test.swift")
        XCTAssertEqual(workspace.openFiles.first?.content, "let value = 1\n")
        XCTAssertEqual(workspace.activeFileId, workspace.openFiles.first?.id)

        let fileId = try XCTUnwrap(workspace.activeFileId)
        workspace.closeFile(id: fileId)

        XCTAssertTrue(workspace.openFiles.isEmpty)
        XCTAssertNil(workspace.activeFileId)
    }

    func testSaveActiveFileClearsUnsavedFlag() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burin-workspace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("test.swift")
        try "old\n".write(to: file, atomically: true, encoding: .utf8)

        var workspace = Workspace(primaryPath: root.path)
        try workspace.openFile(at: file.path)
        workspace.openFiles[0].hasUnsavedChanges = true

        try workspace.saveActiveFile(content: "new\n")

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new\n")
        XCTAssertFalse(workspace.openFiles[0].hasUnsavedChanges)
    }

    @MainActor
    func testOpenFolderCreatesWorkspaceAndDiscoversGitWorktrees() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burin-workspace-git-\(UUID().uuidString)", isDirectory: true)
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        let linked = root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try runGit(["init"], at: repo.path)
        try runGit(["checkout", "-b", "main"], at: repo.path)
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "README.md"], at: repo.path)
        try runGit([
            "-c", "user.name=Burin Tests",
            "-c", "user.email=burin@example.invalid",
            "commit", "-m", "initial"
        ], at: repo.path)
        try runGit(["worktree", "add", linked.path, "-b", "feature/workspace"], at: repo.path)

        let model = FileSystemModel()
        model.openFolder(at: repo.path)

        for _ in 0..<50 {
            if let workspace = model.workspace, workspace.worktrees.count == 2 {
                XCTAssertEqual(workspace.primary.path, repo.path)
                XCTAssertEqual(workspace.primary.displayName, "repo")
                XCTAssertTrue(workspace.additionalRoots.isEmpty)
                XCTAssertTrue(workspace.worktrees.contains {
                    $0.path == repo.path && $0.branch == "main" && !$0.isDetached && $0.isCurrent
                })
                XCTAssertTrue(workspace.worktrees.contains {
                    $0.path == linked.path && $0.branch == "feature/workspace" && !$0.isDetached && !$0.isCurrent
                })
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTFail("Expected FileSystemModel to publish git worktrees for the opened workspace")
    }

    private func runGit(_ arguments: [String], at workingDirectory: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "WorkspaceTests.Git",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
    }
}
