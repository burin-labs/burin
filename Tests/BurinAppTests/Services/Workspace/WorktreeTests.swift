//
//  WorktreeTests.swift
//  burin
//
//  Tests for git worktree data models, parsing, bootstrap, and merge services
//

import Foundation
import XCTest
@testable import BurinCore
@testable import BurinApp

// MARK: - WorktreeInfo tests

final class WorktreeInfoTests: XCTestCase {

    func testBranchNameWithBranch() {
        let info = WorktreeInfo(path: "/tmp/wt", head: "abc123", branch: "feature/x", isMain: false, isCurrent: false)
        XCTAssertEqual(info.branchName, "feature/x")
    }

    func testBranchNameDetachedHead() {
        let info = WorktreeInfo(path: "/tmp/wt", head: "abc123", branch: nil, isMain: false, isCurrent: false)
        XCTAssertEqual(info.branchName, "(detached)")
    }

    func testIdentifiableById() {
        let info = WorktreeInfo(path: "/tmp/wt", head: "abc123", branch: "main", isMain: true, isCurrent: true)
        XCTAssertEqual(info.id, "/tmp/wt")
    }

    func testDisplayPathAbbreviatesTilde() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let info = WorktreeInfo(path: home + "/projects/test", head: "abc", branch: "main", isMain: true, isCurrent: false)
        XCTAssertTrue(info.displayPath.hasPrefix("~"))
    }
}

final class WorktreePickerModelTests: XCTestCase {
    func testShowsPickerOnlyWhenMultipleWorktreesExist() {
        XCTAssertFalse(WorktreePickerModel.shouldShowPicker(for: []))
        XCTAssertFalse(WorktreePickerModel.shouldShowPicker(for: [
            WorktreeInfo(path: "/repo", head: "abc1234", branch: "main", isMain: true, isCurrent: true)
        ]))
        XCTAssertTrue(WorktreePickerModel.shouldShowPicker(for: [
            WorktreeInfo(path: "/repo", head: "abc1234", branch: "main", isMain: true, isCurrent: true),
            WorktreeInfo(path: "/repo-feature", head: "def5678", branch: "feature/x", isMain: false, isCurrent: false)
        ]))
    }

    func testOptionsPreserveCurrentAndDetachedLabels() {
        let options = WorktreePickerModel.options(from: [
            WorktreeInfo(path: "/repo", head: "abc123456", branch: "main", isMain: true, isCurrent: true),
            WorktreeInfo(path: "/repo-detached", head: "def567890", branch: nil, isMain: false, isCurrent: false)
        ])

        XCTAssertEqual(options.map(\.title), ["main", "Detached def5678"])
        XCTAssertEqual(options[0].subtitle, "repo - main worktree - current")
        XCTAssertEqual(options[1].subtitle, "repo-detached")
        XCTAssertTrue(options[0].isCurrent)
        XCTAssertFalse(options[1].isCurrent)
        XCTAssertEqual(WorktreePickerModel.currentOption(from: [
            WorktreeInfo(path: "/repo", head: "abc123456", branch: "main", isMain: true, isCurrent: true),
            WorktreeInfo(path: "/repo-detached", head: "def567890", branch: nil, isMain: false, isCurrent: false)
        ])?.title, "main")
    }
}

// MARK: - WorktreeContext tests

final class WorktreeContextTests: XCTestCase {

}

// MARK: - burinDir helper tests

final class BurinDirHelperTests: XCTestCase {

    func testBurinDirAppendsBurin() {
        XCTAssertEqual(burinDir("/Users/ken/project"), "/Users/ken/project/.burin")
    }

    func testBurinDirHandlesTrailingSlash() {
        // NSString.appendingPathComponent handles trailing slashes
        let result = burinDir("/Users/ken/project/")
        XCTAssertTrue(result.hasSuffix(".burin"))
    }
}

// MARK: - Worktree list parsing tests (via GitService)

@MainActor
final class GitServiceWorktreeParsingTests: XCTestCase {

    func testListWorktreesEmpty() async {
        // Empty directory — git worktree list returns empty
        let service = GitService()
        let worktrees = await service.listWorktrees(at: "/nonexistent")
        XCTAssertTrue(worktrees.isEmpty)
    }

    func testDetectWorktreeContextNonGitDir() async {
        // A temp dir with no .git should return .none
        let tmpDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let service = GitService()
        let ctx = await service.detectWorktreeContext(at: tmpDir)
        XCTAssertFalse(ctx.isWorktree)
        XCTAssertNil(ctx.mainRepoPath)
    }

    func testDetectWorktreeContextRegularGitRepo() async {
        // A regular git repo (.git is a directory) should return .none
        let tmpDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        let gitDir = tmpDir + "/.git"
        try? FileManager.default.createDirectory(atPath: gitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let service = GitService()
        let ctx = await service.detectWorktreeContext(at: tmpDir)
        XCTAssertFalse(ctx.isWorktree)
    }

    func testDetectWorktreeContextMalformedGitFileReturnsNone() async {
        let tmpDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        try? "not a gitdir pointer".write(toFile: tmpDir + "/.git", atomically: true, encoding: .utf8)

        let service = GitService()
        let ctx = await service.detectWorktreeContext(at: tmpDir)
        XCTAssertFalse(ctx.isWorktree)
        XCTAssertNil(ctx.mainRepoPath)
    }

    func testASubmoduleIsNotAWorktree() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("submodule-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // As git writes them: in a repository, and in one of its worktrees.
        for place in ["../.git/modules/library", "../../main/.git/worktrees/feature/modules/library"] {
            try Data("gitdir: \(place)\n".utf8).write(to: directory.appendingPathComponent(".git"))
            let found = await GitService().detectWorktreeContext(at: directory.path)
            XCTAssertFalse(found.isWorktree, place)
            XCTAssertNil(found.mainRepoPath, place)
        }
    }

    func testDetectWorktreeContextLinkedWorktree() async {
        // Simulate a linked worktree: .git is a file pointing to main repo
        let tmpDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        let mainRepo = tmpDir + "/main-repo"
        let worktreeDir = tmpDir + "/worktree"
        let mainGitDir = mainRepo + "/.git"
        let worktreeGitDir = mainGitDir + "/worktrees/my-worktree"

        try? FileManager.default.createDirectory(atPath: worktreeGitDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        // Write the .git file that points back to main
        let gitContent = "gitdir: \(worktreeGitDir)\n"
        try? gitContent.write(toFile: worktreeDir + "/.git", atomically: true, encoding: .utf8)

        let service = GitService()
        let ctx = await service.detectWorktreeContext(at: worktreeDir)
        XCTAssertTrue(ctx.isWorktree)
        XCTAssertEqual(ctx.mainRepoPath, mainRepo)
    }

    func testDisposableCleanupUsesProfilePoliciesAndRejectsUnsafePaths() throws {
        let tmpDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        let worktreeDir = tmpDir + "/worktree"
        let outsideDir = tmpDir + "/outside"
        try FileManager.default.createDirectory(
            atPath: worktreeDir + "/frontend/node_modules",
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: worktreeDir + "/node_modules",
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: worktreeDir + "/tracked-output",
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(atPath: worktreeDir + "/.git", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        try RepoEnvironmentProfile(
            artifactPolicies: [
                RepoArtifactPolicy(
                    path: "frontend/node_modules",
                    strategy: .linkOrInstallFromLockfile,
                    reason: "Nested Node dependencies should be recreated."
                ),
                RepoArtifactPolicy(path: "../outside", strategy: .exclude, reason: "Unsafe path is ignored."),
                RepoArtifactPolicy(path: ".git", strategy: .isolatePerWorktree, reason: "Git metadata is protected."),
                RepoArtifactPolicy(path: "tracked-output", strategy: .syncFromMain, reason: "Not disposable.")
            ]
        ).save(projectRoot: worktreeDir)

        let paths = WorktreeRemovalArtifactCleaner.disposablePaths(for: worktreeDir)
        XCTAssertTrue(paths.contains("node_modules"))
        XCTAssertTrue(paths.contains("frontend/node_modules"))
        XCTAssertFalse(paths.contains("../outside"))
        XCTAssertFalse(paths.contains(".git"))
        XCTAssertFalse(paths.contains("tracked-output"))

        let result = WorktreeRemovalArtifactCleaner.cleanDisposableArtifacts(at: worktreeDir)

        XCTAssertTrue(result.removedPaths.contains("node_modules"))
        XCTAssertTrue(result.removedPaths.contains("frontend/node_modules"))
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeDir + "/node_modules"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeDir + "/frontend/node_modules"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideDir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeDir + "/.git"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeDir + "/tracked-output"))
    }

    func testRemoveWorktreeRetriesAfterCleaningProfileDisposableArtifacts() async throws {
        let tmpDir = NSTemporaryDirectory() + "burin-test-\(UUID().uuidString)"
        let mainRepo = tmpDir + "/main-repo"
        let worktreeDir = tmpDir + "/worktree"
        try FileManager.default.createDirectory(atPath: mainRepo, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: tmpDir)
        }

        try runGit(["init", "-b", "main"], at: mainRepo)
        try runGit(["config", "user.email", "test@example.com"], at: mainRepo)
        try runGit(["config", "user.name", "Burin Test"], at: mainRepo)
        try "root\n".write(toFile: mainRepo + "/README.md", atomically: true, encoding: .utf8)
        try runGit(["add", "README.md"], at: mainRepo)
        try runGit(["commit", "-m", "Initial commit"], at: mainRepo)
        try runGit(["worktree", "add", "-b", "feature/cache", worktreeDir], at: mainRepo)

        try FileManager.default.createDirectory(
            atPath: worktreeDir + "/frontend/node_modules",
            withIntermediateDirectories: true
        )
        try "cache\n".write(
            toFile: worktreeDir + "/frontend/node_modules/cache.txt",
            atomically: true,
            encoding: .utf8
        )
        try RepoEnvironmentProfile(
            artifactPolicies: [
                RepoArtifactPolicy(
                    path: "frontend/node_modules",
                    strategy: .linkOrInstallFromLockfile,
                    reason: "Nested Node dependencies should be recreated."
                )
            ]
        ).save(projectRoot: worktreeDir)

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: mainRepo)
        let service = GitService()
        try await service.removeWorktree(at: mainRepo, worktreePath: worktreeDir)

        XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeDir))
    }
}

// MARK: - WorktreeBootstrapService tests

final class WorktreeBootstrapServiceTests: XCTestCase {

    private var tmpDir: String!
    private var parentRoot: String!
    private var worktreeRoot: String!

    override func setUp() {
        super.setUp()
        tmpDir = NSTemporaryDirectory() + "burin-bootstrap-\(UUID().uuidString)"
        parentRoot = tmpDir + "/parent"
        worktreeRoot = tmpDir + "/worktree"
        try? FileManager.default.createDirectory(atPath: parentRoot + "/.burin", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: parentRoot + "/.harn", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: worktreeRoot, withIntermediateDirectories: true)
        // Bootstrap owns manifest dispatch, not environment discovery. Persist
        // its typed upstream input so these unit tests never launch the Harn
        // environment pipeline as an incidental subprocess.
        try? RepoEnvironmentProfile().save(projectRoot: parentRoot)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmpDir)
        super.tearDown()
    }

    func testBootstrapCopiesSettingsJson() {
        let source = parentRoot + "/.burin/settings.json"
        try? "{}".write(toFile: source, atomically: true, encoding: .utf8)

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        let dest = worktreeRoot + "/.burin/settings.json"
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest))
        XCTAssertEqual(try? String(contentsOfFile: dest, encoding: .utf8), "{}")
    }

    func testBootstrapWritesDefaultWorktreeSyncManifest() throws {
        let source = parentRoot + "/.burin/settings.json"
        try "{}".write(toFile: source, atomically: true, encoding: .utf8)

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        let manifest = try WorktreeSyncManifestStore.load(projectRoot: parentRoot)
        XCTAssertTrue(manifest.paths.contains {
            $0.path == ".burin/settings.json" && $0.enabled && $0.strategy == .copy
        })
    }

    func testBootstrapRespectsDisabledManifestPath() throws {
        let source = parentRoot + "/.burin/settings.json"
        try "{\"parent\": true}".write(toFile: source, atomically: true, encoding: .utf8)
        try WorktreeSyncManifestStore.write(
            WorktreeSyncManifest(paths: [
                WorktreeSyncPath(path: ".burin/settings.json", enabled: false)
            ]),
            projectRoot: parentRoot
        )

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin/settings.json"))
    }

    func testBootstrapCopiesCustomManifestPath() throws {
        let sourceDirectory = parentRoot + "/.cache/tool"
        try FileManager.default.createDirectory(atPath: sourceDirectory, withIntermediateDirectories: true)
        try "state".write(toFile: sourceDirectory + "/state.txt", atomically: true, encoding: .utf8)
        try WorktreeSyncManifestStore.write(
            WorktreeSyncManifest(paths: [
                WorktreeSyncPath(path: ".cache/tool", label: "tool cache")
            ]),
            projectRoot: parentRoot
        )

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertEqual(
            try String(contentsOfFile: worktreeRoot + "/.cache/tool/state.txt", encoding: .utf8),
            "state"
        )
    }

    func testBootstrapSkipsUnsupportedManifestStrategies() throws {
        let sourceDirectory = parentRoot + "/node_modules/pkg"
        try FileManager.default.createDirectory(atPath: sourceDirectory, withIntermediateDirectories: true)
        try "module".write(toFile: sourceDirectory + "/index.js", atomically: true, encoding: .utf8)
        try WorktreeSyncManifestStore.write(
            WorktreeSyncManifest(paths: [
                WorktreeSyncPath(path: "node_modules", enabled: true, strategy: .installFromLockfile)
            ]),
            projectRoot: parentRoot
        )

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeRoot + "/node_modules/pkg/index.js"))
    }

    func testBootstrapCopiesEnvironmentProfile() {
        let source = parentRoot + "/.burin/environment-profile.json"
        let profile = """
        {
          "schemaVersion": 1,
          "packageManagers": ["npm"],
          "runtimes": ["node"],
          "setupCommands": [{"id":"node-setup-root","label":"Install","command":"npm ci","workingDirectory":".","environment":{},"reason":"lockfile"}],
          "testCommands": [],
          "serviceCommands": [],
          "lockFiles": ["package-lock.json"],
          "containerRequirements": [],
          "artifactPolicies": [],
          "concurrencyGuards": []
        }
        """
        try? profile.write(toFile: source, atomically: true, encoding: .utf8)

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        let destination = worktreeRoot + "/.burin/environment-profile.json"
        XCTAssertEqual(try? String(contentsOfFile: destination, encoding: .utf8), profile)
    }

    func testBootstrapCopiesLessonsMd() {
        let source = parentRoot + "/.burin/lessons.md"
        try? "- lesson one\n".write(toFile: source, atomically: true, encoding: .utf8)

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        let dest = worktreeRoot + "/.burin/lessons.md"
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest))
    }

    func testBootstrapSkipsNonexistentItems() {
        // Parent .burin/ has no files — nothing should crash
        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)
        // .burin/ dir should still be created
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin"))
    }

    func testBootstrapDoesNotOverwriteExisting() {
        let source = parentRoot + "/.burin/settings.json"
        try? "{\"parent\": true}".write(toFile: source, atomically: true, encoding: .utf8)

        let dest = worktreeRoot + "/.burin/settings.json"
        try? FileManager.default.createDirectory(atPath: worktreeRoot + "/.burin", withIntermediateDirectories: true)
        try? "{\"worktree\": true}".write(toFile: dest, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)],
            ofItemAtPath: source
        )
        try? FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2_000)],
            ofItemAtPath: dest
        )

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertEqual(try? String(contentsOfFile: dest, encoding: .utf8), "{\"worktree\": true}")
    }

    func testBootstrapDoesNotCopyConversations() {
        let convDir = parentRoot + "/.burin/conversations"
        try? FileManager.default.createDirectory(atPath: convDir, withIntermediateDirectories: true)
        try? "{}".write(toFile: convDir + "/test.json", atomically: true, encoding: .utf8)

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertFalse(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin/conversations"))
    }

    func testBootstrapCopiesOnboardingDirectory() {
        let onboardingDir = parentRoot + "/.burin/onboarding"
        try? FileManager.default.createDirectory(atPath: onboardingDir, withIntermediateDirectories: true)
        try? "answer".write(toFile: onboardingDir + "/q1.txt", atomically: true, encoding: .utf8)

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin/onboarding/q1.txt"))
    }

    func testBootstrapCopiesDurableProjectIntelligence() {
        let digestsDir = parentRoot + "/.burin/context-digests"
        let templatesDir = parentRoot + "/.burin/templates/files"
        let indexDir = parentRoot + "/.burin/index"
        let metadataDir = parentRoot + "/.harn/metadata"
        try? FileManager.default.createDirectory(atPath: digestsDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: templatesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: indexDir, withIntermediateDirectories: true)
        let classificationDir = metadataDir + "/classification"
        try? FileManager.default.createDirectory(atPath: classificationDir, withIntermediateDirectories: true)

        try? "digest".write(toFile: digestsDir + "/feature-root.md", atomically: true, encoding: .utf8)
        try? "{\"version\":3,\"templates\":[]}".write(
            toFile: parentRoot + "/.burin/templates/manifest.json",
            atomically: true,
            encoding: .utf8
        )
        try? "template".write(toFile: templatesDir + "/example.tmpl", atomically: true, encoding: .utf8)
        try? "{\"files\":[]}".write(toFile: indexDir + "/scan-result.json", atomically: true, encoding: .utf8)
        try? "{\"version\":1,\"namespace\":\"classification\",\"entries\":{}}".write(
            toFile: classificationDir + "/entries.json",
            atomically: true,
            encoding: .utf8
        )

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin/context-digests/feature-root.md"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin/templates/manifest.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin/templates/files/example.tmpl"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktreeRoot + "/.burin/index/scan-result.json"))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: worktreeRoot + "/.harn/metadata/classification/entries.json")
        )
    }

    func testBootstrapRefreshesOlderWorktreeFiles() {
        let source = parentRoot + "/.burin/index/scan-result.json"
        let destination = worktreeRoot + "/.burin/index/scan-result.json"
        try? FileManager.default.createDirectory(atPath: parentRoot + "/.burin/index", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: worktreeRoot + "/.burin/index", withIntermediateDirectories: true)
        try? "{\"version\":\"parent\"}".write(toFile: source, atomically: true, encoding: .utf8)
        try? "{\"version\":\"worktree\"}".write(toFile: destination, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)],
            ofItemAtPath: destination
        )
        try? FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2_000)],
            ofItemAtPath: source
        )

        WorktreeBootstrapService.bootstrap(worktreePath: worktreeRoot, from: parentRoot)

        XCTAssertEqual(try? String(contentsOfFile: destination, encoding: .utf8), "{\"version\":\"parent\"}")
    }

    func testSyncFromMainProjectIfNeededDetectsLinkedWorktree() {
        let mainRepo = tmpDir + "/main-repo"
        let worktree = tmpDir + "/linked-worktree"
        let mainGitDir = mainRepo + "/.git"
        let worktreeGitDir = mainGitDir + "/worktrees/linked-worktree"
        let source = mainRepo + "/.burin/context-digests/feature-root.md"

        try? FileManager.default.createDirectory(atPath: mainRepo + "/.burin/context-digests", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: worktreeGitDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        try? RepoEnvironmentProfile().save(projectRoot: mainRepo)
        try? "digest".write(toFile: source, atomically: true, encoding: .utf8)
        try? "gitdir: \(worktreeGitDir)\n".write(toFile: worktree + "/.git", atomically: true, encoding: .utf8)

        WorktreeBootstrapService.syncFromMainProjectIfNeeded(projectRoot: worktree)

        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/.burin/context-digests/feature-root.md"))
    }
}

// MARK: - WorktreeLifecycleRunner tests

final class WorktreeLifecycleRunnerTests: XCTestCase {

    private var tmpDir: String!
    private var projectRoot: String!
    private var sourceRoot: String!

    override func setUp() {
        super.setUp()
        tmpDir = NSTemporaryDirectory() + "burin-lifecycle-runner-\(UUID().uuidString)"
        projectRoot = tmpDir + "/worktree"
        sourceRoot = tmpDir + "/source"
        try? FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: sourceRoot, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: projectRoot)
    }

    override func tearDown() {
        WorkspaceTrustStore.shared.forget(projectRoot: projectRoot)
        try? FileManager.default.removeItem(atPath: tmpDir)
        super.tearDown()
    }

    /// As when the folder loses its trust after `run` has looked.
    func testACommandEndsWithTheTrustOfItsFolder() throws {
        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: projectRoot)
        let wait = WorktreeLifecycleCommand(id: "wait", label: "Wait", command: "sleep 20", timeoutSeconds: 20)
        try WorktreeLifecyclePlanStore.write(WorktreeLifecyclePlan(setupCommands: [wait, wait]), projectRoot: projectRoot)

        let result = WorktreeLifecycleRunner.runBlocking(phase: .setup, projectRoot: projectRoot)

        XCTAssertEqual(result.receipts.map(\.output), [ProjectPrograms.needsTrustMessage])
        XCTAssertLessThan(result.receipts.first?.durationSeconds ?? 20, 10)
    }

    func testRunnerExecutesSetupWithWorktreeEnvironment() throws {
        let plan = WorktreeLifecyclePlan(setupCommands: [
            WorktreeLifecycleCommand(
                id: "setup-write-env",
                label: "Write environment",
                command: "printf '%s' \"$BURIN_WORKTREE_ROOT|$BURIN_SOURCE_ROOT|$ROOT_WORKSPACE_PATH\" > .burin/env.txt",
                timeoutSeconds: 5
            )
        ])
        try WorktreeLifecyclePlanStore.write(plan, projectRoot: projectRoot)

        let result = WorktreeLifecycleRunner.runBlocking(
            phase: .setup,
            projectRoot: projectRoot,
            sourceRoot: sourceRoot
        )

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(result.executedCount, 1)
        XCTAssertEqual(
            try String(contentsOfFile: projectRoot + "/.burin/env.txt", encoding: .utf8),
            "\(projectRoot!)|\(sourceRoot!)|\(sourceRoot!)"
        )
        let receipts = try String(
            contentsOfFile: WorktreeLifecycleRunner.receiptPath(projectRoot: projectRoot),
            encoding: .utf8
        )
        XCTAssertTrue(receipts.contains(#""commandID":"setup-write-env""#))
        XCTAssertEqual(
            WorktreeLifecycleRunner.latestReceipt(projectRoot: projectRoot)?.commandID,
            "setup-write-env"
        )
    }

    func testRunnerStopsAfterFailedCommand() throws {
        let plan = WorktreeLifecyclePlan(setupCommands: [
            WorktreeLifecycleCommand(
                id: "setup-fail",
                label: "Fail",
                command: "exit 7",
                timeoutSeconds: 5
            ),
            WorktreeLifecycleCommand(
                id: "setup-after-fail",
                label: "After fail",
                command: "touch .burin/after-fail.txt",
                timeoutSeconds: 5
            )
        ])
        try WorktreeLifecyclePlanStore.write(plan, projectRoot: projectRoot)

        let result = WorktreeLifecycleRunner.runBlocking(phase: .setup, projectRoot: projectRoot)

        XCTAssertFalse(result.isSuccessful)
        XCTAssertEqual(result.executedCount, 1)
        XCTAssertEqual(result.receipts.first?.exitCode, 7)
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectRoot + "/.burin/after-fail.txt"))
    }

    func testRunnerSkipsMissingTeardownPlanWithoutCreatingOne() {
        let result = WorktreeLifecycleRunner.runBlocking(phase: .teardown, projectRoot: projectRoot)

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(result.skippedReason, "No lifecycle plan.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectRoot + "/.burin/worktree-lifecycle.toml"))
    }
}

// MARK: - WorktreeDispatcher tests

final class WorktreeDispatcherTests: XCTestCase {

    private var tmpDir: String!
    private var parentRoot: String!
    private var worktreeRoot: String!

    override func setUp() {
        super.setUp()
        tmpDir = NSTemporaryDirectory() + "burin-dispatcher-\(UUID().uuidString)"
        parentRoot = tmpDir + "/parent"
        worktreeRoot = tmpDir + "/worktree"
        try? FileManager.default.createDirectory(atPath: parentRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: worktreeRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmpDir)
        super.tearDown()
    }

    func testDispatcherDoesNotOverwriteNewerWorktreeFile() {
        let source = parentRoot + "/.burin/settings.json"
        let destination = worktreeRoot + "/.burin/settings.json"
        try? FileManager.default.createDirectory(atPath: parentRoot + "/.burin", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: worktreeRoot + "/.burin", withIntermediateDirectories: true)
        try? "{\"parent\":true}".write(toFile: source, atomically: true, encoding: .utf8)
        try? "{\"worktree\":true}".write(toFile: destination, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)],
            ofItemAtPath: destination
        )
        let manifest = WorktreeSyncManifest(paths: [
            WorktreeSyncPath(path: ".burin/settings.json", strategy: .copy)
        ])

        let result = WorktreeDispatcher.dispatch(
            manifest: manifest,
            worktreePath: worktreeRoot,
            from: parentRoot,
            platform: .macOS
        )

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(try? String(contentsOfFile: destination, encoding: .utf8), "{\"worktree\":true}")
    }

    func testDispatcherReplacesExtraneousFilesWhenRequested() {
        let source = parentRoot + "/cache"
        let destination = worktreeRoot + "/cache"
        try? FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        try? "keep".write(toFile: source + "/keep.txt", atomically: true, encoding: .utf8)
        try? "stale".write(toFile: destination + "/stale.txt", atomically: true, encoding: .utf8)
        let manifest = WorktreeSyncManifest(paths: [
            WorktreeSyncPath(path: "cache", strategy: .copy, deleteExtraneous: true)
        ])

        let result = WorktreeDispatcher.dispatch(
            manifest: manifest,
            worktreePath: worktreeRoot,
            from: parentRoot,
            platform: .macOS
        )

        XCTAssertTrue(result.isSuccessful)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination + "/keep.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination + "/stale.txt"))
    }

    func testDispatcherReportsProgressForManifestPaths() {
        let source = parentRoot + "/.burin/settings.json"
        try? FileManager.default.createDirectory(atPath: parentRoot + "/.burin", withIntermediateDirectories: true)
        try? "{}".write(toFile: source, atomically: true, encoding: .utf8)
        let manifest = WorktreeSyncManifest(paths: [
            WorktreeSyncPath(path: ".burin/settings.json", label: "settings", strategy: .copy)
        ])
        let updates = MutexBox<[WorktreeSyncProgress]>(initialState: [])

        let result = WorktreeDispatcher.dispatch(
            manifest: manifest,
            worktreePath: worktreeRoot,
            from: parentRoot,
            platform: .macOS
        ) { progress in
            updates.withLock { $0.append(progress) }
        }

        let capturedUpdates = updates.withLock { $0 }
        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(capturedUpdates.map(\.phase), [.running, .completed])
        XCTAssertEqual(capturedUpdates.last?.label, "settings")
        XCTAssertEqual(capturedUpdates.last?.fractionComplete, 1)
    }

    func testDispatcherUsesRsyncAndDeletesExtraneousFilesWhenAvailable() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/rsync"))

        let source = parentRoot + "/node_modules"
        let destination = worktreeRoot + "/node_modules"
        try FileManager.default.createDirectory(atPath: source + "/pkg", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: destination, withIntermediateDirectories: true)
        try "fresh".write(toFile: source + "/pkg/index.js", atomically: true, encoding: .utf8)
        try "stale".write(toFile: destination + "/stale.js", atomically: true, encoding: .utf8)
        let manifest = WorktreeSyncManifest(paths: [
            WorktreeSyncPath(path: "node_modules", strategy: .rsync, deleteExtraneous: true)
        ])

        let result = WorktreeDispatcher.dispatch(
            manifest: manifest,
            worktreePath: worktreeRoot,
            from: parentRoot,
            platform: .linux
        )

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(
            try String(contentsOfFile: destination + "/pkg/index.js", encoding: .utf8),
            "fresh"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination + "/stale.js"))
    }

    func testDispatcherSkipsUnsafeManifestPath() {
        let manifest = WorktreeSyncManifest(paths: [
            WorktreeSyncPath(path: "../outside", strategy: .copy)
        ])

        let result = WorktreeDispatcher.dispatch(
            manifest: manifest,
            worktreePath: worktreeRoot,
            from: parentRoot,
            platform: .macOS
        )

        XCTAssertTrue(result.isSuccessful)
        XCTAssertEqual(result.skipped, ["../outside"])
    }
}

// MARK: - WorktreeMergeService tests

final class WorktreeMergeServiceTests: XCTestCase {

    private var tmpDir: String!
    private var worktreeRoot: String!
    private var mainRoot: String!

    override func setUp() {
        super.setUp()
        tmpDir = NSTemporaryDirectory() + "burin-merge-\(UUID().uuidString)"
        worktreeRoot = tmpDir + "/worktree"
        mainRoot = tmpDir + "/main"
        try? FileManager.default.createDirectory(atPath: burinDir(worktreeRoot), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: burinDir(mainRoot), withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmpDir)
        super.tearDown()
    }

    // MARK: Experience bank

    func testMergeExperienceBankCopiesNewTrajectories() {
        let sourceEB = burinDir(worktreeRoot) + "/experience-bank"
        let destEB = burinDir(mainRoot) + "/experience-bank"
        try? FileManager.default.createDirectory(atPath: sourceEB, withIntermediateDirectories: true)
        try? "{}".write(toFile: sourceEB + "/traj-1.json", atomically: true, encoding: .utf8)

        WorktreeMergeService.merge(from: worktreeRoot, to: mainRoot)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destEB + "/traj-1.json"))
    }

    func testMergeExperienceBankSkipsDuplicates() {
        let sourceEB = burinDir(worktreeRoot) + "/experience-bank"
        let destEB = burinDir(mainRoot) + "/experience-bank"
        try? FileManager.default.createDirectory(atPath: sourceEB, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: destEB, withIntermediateDirectories: true)

        try? "{\"source\": \"worktree\"}".write(toFile: sourceEB + "/traj-1.json", atomically: true, encoding: .utf8)
        try? "{\"source\": \"main\"}".write(toFile: destEB + "/traj-1.json", atomically: true, encoding: .utf8)

        WorktreeMergeService.merge(from: worktreeRoot, to: mainRoot)

        // Main's version should be preserved
        let content = try? String(contentsOfFile: destEB + "/traj-1.json", encoding: .utf8)
        XCTAssertEqual(content, "{\"source\": \"main\"}")
    }

    func testMergeExperienceBankHandlesNoSourceDir() {
        // No experience-bank in worktree — should not crash
        WorktreeMergeService.merge(from: worktreeRoot, to: mainRoot)
        // Should not create empty experience-bank dir in main
    }

    // MARK: Lessons

    func testMergeLessonsAppendsNew() {
        let sourceLessons = burinDir(worktreeRoot) + "/lessons.md"
        let destLessons = burinDir(mainRoot) + "/lessons.md"

        try? "# Lessons learned\n\n- existing lesson\n".write(toFile: destLessons, atomically: true, encoding: .utf8)
        try? "# Lessons learned\n\n- new lesson from worktree\n".write(toFile: sourceLessons, atomically: true, encoding: .utf8)

        WorktreeMergeService.merge(from: worktreeRoot, to: mainRoot)

        let content = try? String(contentsOfFile: destLessons, encoding: .utf8)
        XCTAssertTrue(content?.contains("- existing lesson") ?? false)
        XCTAssertTrue(content?.contains("- new lesson from worktree") ?? false)
    }

    func testMergeLessonsDeduplicates() {
        let sourceLessons = burinDir(worktreeRoot) + "/lessons.md"
        let destLessons = burinDir(mainRoot) + "/lessons.md"

        try? "# Lessons learned\n\n- same lesson\n".write(toFile: destLessons, atomically: true, encoding: .utf8)
        try? "# Lessons learned\n\n- same lesson\n".write(toFile: sourceLessons, atomically: true, encoding: .utf8)

        WorktreeMergeService.merge(from: worktreeRoot, to: mainRoot)

        let content = try? String(contentsOfFile: destLessons, encoding: .utf8)
        let bullets = content?.components(separatedBy: "\n").filter { $0.hasPrefix("- ") } ?? []
        XCTAssertEqual(bullets.count, 1)
    }

    func testMergeLessonsRespectsCapOf20() {
        let destLessons = burinDir(mainRoot) + "/lessons.md"
        let sourceLessons = burinDir(worktreeRoot) + "/lessons.md"

        // Create 19 existing lessons
        var existing = "# Lessons learned\n\n"
        for i in 1...19 {
            existing += "- lesson \(i)\n"
        }
        try? existing.write(toFile: destLessons, atomically: true, encoding: .utf8)

        // 5 new lessons from worktree
        var source = "# Lessons learned\n\n"
        for i in 20...24 {
            source += "- lesson \(i)\n"
        }
        try? source.write(toFile: sourceLessons, atomically: true, encoding: .utf8)

        WorktreeMergeService.merge(from: worktreeRoot, to: mainRoot)

        let content = try? String(contentsOfFile: destLessons, encoding: .utf8)
        let bullets = content?.components(separatedBy: "\n").filter { $0.hasPrefix("- ") } ?? []
        // Should have 19 + 1 = 20 (capped)
        XCTAssertEqual(bullets.count, 20)
    }

    func testMergeLessonsCreatesFileIfMissing() {
        let sourceLessons = burinDir(worktreeRoot) + "/lessons.md"
        let destLessons = burinDir(mainRoot) + "/lessons.md"

        try? "- new lesson\n".write(toFile: sourceLessons, atomically: true, encoding: .utf8)

        WorktreeMergeService.merge(from: worktreeRoot, to: mainRoot)

        XCTAssertTrue(FileManager.default.fileExists(atPath: destLessons))
        let content = try? String(contentsOfFile: destLessons, encoding: .utf8)
        XCTAssertTrue(content?.contains("- new lesson") ?? false)
    }
}

@discardableResult
private func runGit(_ arguments: [String], at workingDirectory: String) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    try process.run()
    process.waitUntilExit()

    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
    let stderr = String(data: stderrData, encoding: .utf8) ?? ""

    guard process.terminationStatus == 0 else {
        throw GitTestError.commandFailed(arguments: arguments, output: stdout + stderr)
    }
    return stdout
}

private enum GitTestError: LocalizedError {
    case commandFailed(arguments: [String], output: String)

    var errorDescription: String? {
        switch self {
        case let .commandFailed(arguments, output):
            "git \(arguments.joined(separator: " ")) failed: \(output)"
        }
    }
}
