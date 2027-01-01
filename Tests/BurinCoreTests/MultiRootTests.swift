//
//  MultiRootTests.swift
//  BurinCoreTests
//
//  Tests for multi-root workspace support: validatePathInProject with
//  additional roots, CoreLSPManager workspace folders, AgentEnvironment defaults.
//

import XCTest
@testable import BurinCore

final class MultiRootTests: XCTestCase {

    private var tempDir: String!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "burin-multiroot-test-\(UUID().uuidString)"
        try fm.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? fm.removeItem(atPath: tempDir)
        super.tearDown()
    }

    // MARK: - CoreToolExecutor multi-root validation

    func testValidatePathAcceptsPrimaryRoot() {
        let executor = CoreToolExecutor(projectRoot: tempDir)
        let filePath = (tempDir as NSString).appendingPathComponent("src/main.swift")
        XCTAssertNil(executor.validatePathInProject(filePath))
    }

    func testValidatePathAcceptsAdditionalRoot() throws {
        let otherRoot = tempDir + "-other"
        try fm.createDirectory(atPath: otherRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: otherRoot) }

        let executor = CoreToolExecutor(projectRoot: tempDir)
        executor.additionalRoots = [otherRoot]

        let filePath = (otherRoot as NSString).appendingPathComponent("lib.swift")
        XCTAssertNil(executor.validatePathInProject(filePath))
    }

    func testReadOnlyAdditionalRootAllowsReadButRejectsWriteValidation() throws {
        let readonlyRoot = tempDir + "-readonly"
        try fm.createDirectory(atPath: readonlyRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: readonlyRoot) }

        let executor = CoreToolExecutor(projectRoot: tempDir)
        executor.applyWorkspace(
            projectRoot: tempDir,
            additionalRoots: [],
            readOnlyAdditionalRoots: [readonlyRoot]
        )

        let filePath = (readonlyRoot as NSString).appendingPathComponent("lib.swift")
        XCTAssertNil(executor.validatePathForRead(filePath))
        XCTAssertNotNil(executor.validatePathInProject(filePath))
    }

    func testNoLinkLeadsIntoBurinsOwnFolder() throws {
        let home = tempDir + "/home"
        let own = home + "/.burin"
        let settings = home + "/.config/burin"
        let worker = own + "/workers/app/one"
        for folder in [home + "/project", home + "/beside", own + "/skills", settings, worker] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        for (link, target) in [
            ("/project/file", own + "/config.json"), ("/beside/folder", own), ("/beside/settings", settings),
            ("/beside/later", own + "/later.json"), ("/beside/twice", home + "/beside/folder"),
            ("/beside/ordinary", home + "/project"), ("/worker", worker),
            ("/.burin/skills/other", own + "/config.json"), ("/.burin/skills/same", own + "/skills/a")
        ] {
            try fm.createSymbolicLink(atPath: home + link, withDestinationPath: target)
        }
        let refusal = { (path: String, project: String) in
            CoreToolExecutor.validateResolvedPath(
                home + path, roots: [home + project, home], ownFolders: [own, settings]
            )
        }
        for path in [
            "/project/file", "/beside/folder/config.json", "/beside/folder/skills/new.md",
            "/beside/settings/credentials.json", "/beside/later", "/beside/twice/new.json", "/worker/file.txt",
            "/.burin/skills/other", "/project/../beside/folder/config.json"
        ] {
            XCTAssertTrue(refusal(path, "/project")?.contains("Burin's own folder") == true, path)
        }
        // Written names are left to the pipeline's rule, ordinary links stay usable.
        for path in [
            "/.burin/skills/a/SKILL.md", "/.burin/skills/same/SKILL.md", "/beside/ordinary/new.txt",
            "/project/new/file.txt", "/beside/a.txt"
        ] {
            XCTAssertNil(refusal(path, "/project"), path)
        }
        // A project that Burin keeps in its folder, opened by either name.
        for project in ["/worker", "/.burin/workers/app/one"] {
            XCTAssertNil(refusal("/worker/file.txt", project))
            XCTAssertNil(refusal("/.burin/workers/app/one/file.txt", project))
            XCTAssertNotNil(refusal("/beside/folder/config.json", project))
        }
    }

    /// An allowed folder above Burin's, named by way of a link.
    func testNoChangeReachesBurinsOwnFolderThroughAnAllowedFolder() throws {
        let own = BurinPlatformPaths.burinDirectory
        let file = own + "/made-up-\(UUID().uuidString)"
        try fm.createDirectory(atPath: own, withIntermediateDirectories: true)
        try "kept".write(toFile: file, atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(atPath: file) }
        let above = (own as NSString).deletingLastPathComponent
        let project = tempDir + "/project", link = tempDir + "/link"
        try fm.createDirectory(atPath: project, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link, withDestinationPath: above)
        try "moved".write(toFile: project + "/a.txt", atomically: true, encoding: .utf8)
        let executor = CoreToolExecutor(projectRoot: project)
        executor.additionalRoots = [above]
        executor.trashHandler = { _ in nil }
        let path = link + file.dropFirst(above.count)
        let hash = CoreToolExecutor.contentHashLabel(Data("kept".utf8))
        let swap = executor.compareSwapText(["path": path, "content": "new", "expected_hash": hash])
        for (message, failed) in [
            executor.writeFile(["path": path, "content": "new", "overwrite": true]), (swap.message, swap.isError),
            executor.deleteFile(["path": path]), executor.createDirectory(["path": path + "-folder"]),
            executor.moveFile(["path": path, "new_path": "b.txt"]),
            executor.moveFile(["path": "a.txt", "new_path": path + "-new"])
        ] {
            XCTAssertTrue(failed && message.contains("Burin's own folder"), message)
        }
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "kept")
        XCTAssertFalse(executor.writeFile(["path": "c.txt", "content": "new"]).1)
        XCTAssertNotNil(CoreToolExecutor.validateResolvedPath(project + "/a.txt", roots: []))
        // Search without ripgrep doesn't follow a link either.
        try fm.createSymbolicLink(atPath: project + "/leads-in", withDestinationPath: own)
        let found = executor.workspaceSearch(["pattern": "kept|moved"], backend: .native)
        XCTAssertEqual(found.matches.map(\.path), ["a.txt"])
    }

    func testPathRestrictionRootNarrowsValidationAndRelativeResolution() throws {
        let packageRoot = (tempDir as NSString).appendingPathComponent("packages/auth")
        try fm.createDirectory(atPath: packageRoot, withIntermediateDirectories: true)

        let executor = CoreToolExecutor(projectRoot: tempDir)
        executor.pathRestrictionRoot = packageRoot
        executor.additionalRoots = [tempDir + "-other"]

        XCTAssertEqual(executor.resolvePath("src/login.ts"), "\(packageRoot)/src/login.ts")
        XCTAssertNil(executor.validatePathInProject("\(packageRoot)/src/login.ts"))
        XCTAssertNotNil(executor.validatePathInProject("\(tempDir!)/README.md"))
        XCTAssertNotNil(executor.validatePathInProject("\(tempDir!)-other/file.ts"))
    }

    func testApplyWorkspaceUpdatesRootAndClearsRootScopedState() throws {
        let nextRoot = tempDir + "-next"
        let extraRoot = tempDir + "-extra"
        try fm.createDirectory(atPath: nextRoot, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: extraRoot, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(atPath: nextRoot)
            try? fm.removeItem(atPath: extraRoot)
        }

        let executor = CoreToolExecutor(projectRoot: tempDir)
        executor.additionalRoots = [tempDir + "-other"]
        executor.pathRestrictionRoot = (tempDir as NSString).appendingPathComponent("packages/auth")
        executor.changedFiles = [
            ChangedFile(
                path: "Sources/App.swift",
                toolName: "write_file",
                summary: "old-root edit",
                oldContent: "old",
                newContent: "new"
            )
        ]
        executor.lastSeenContent = ["Sources/App.swift": "old"]
        executor.fileReadCache["Sources/App.swift"] = ("old", Date())
        executor.cacheHits = 1

        executor.applyWorkspace(
            projectRoot: (nextRoot as NSString).appendingPathComponent("."),
            additionalRoots: [extraRoot, extraRoot, nextRoot]
        )

        XCTAssertEqual(executor.projectRoot, (nextRoot as NSString).standardizingPath)
        XCTAssertEqual(executor.additionalRoots, [(extraRoot as NSString).standardizingPath])
        XCTAssertTrue(executor.readOnlyAdditionalRoots.isEmpty)
        XCTAssertTrue(executor.changedFiles.isEmpty)
        XCTAssertTrue(executor.lastSeenContent.isEmpty)
        XCTAssertTrue(executor.fileReadCache.isEmpty)
        XCTAssertEqual(executor.cacheHits, 0)
        XCTAssertNil(executor.pathRestrictionRoot)
        XCTAssertNil(executor.validatePathInProject((extraRoot as NSString).appendingPathComponent("lib.swift")))
    }

    func testValidatePathRejectsOutsideAllRoots() throws {
        let otherRoot = tempDir + "-other"
        try fm.createDirectory(atPath: otherRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: otherRoot) }

        let executor = CoreToolExecutor(projectRoot: tempDir)
        executor.additionalRoots = [otherRoot]

        let result = executor.validatePathInProject("/etc/passwd")
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("outside all project directories"))
    }

    func testValidatePathSingleRootErrorMessage() {
        let executor = CoreToolExecutor(projectRoot: tempDir)
        let result = executor.validatePathInProject("/etc/passwd")
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.contains("outside the project directory"))
        XCTAssertFalse(result!.contains("all project directories"))
    }

    // MARK: - CoreLSPManager multi-root

    func testLSPManagerMultiRootInit() {
        let other = tempDir + "-other"
        let manager = CoreLSPManager(
            projectRoot: tempDir,
            additionalRoots: [other]
        )
        XCTAssertEqual(manager.projectRoot, WorkspaceTrustStore.normalizedProjectRoot(tempDir))
        XCTAssertEqual(manager.additionalRoots.count, 1)
        XCTAssertEqual(manager.allProjectRoots.count, 2)
    }

    func testLSPManagerNormalizesAdditionalRoots() {
        let other = tempDir + "-other/"
        let manager = CoreLSPManager(
            projectRoot: tempDir,
            additionalRoots: [other]
        )
        let stored = manager.additionalRoots.first ?? ""
        XCTAssertFalse(stored.hasSuffix("/"), "Paths should be normalized (no trailing slash)")
    }

    func testAddWorkspaceFolder() async {
        let manager = CoreLSPManager(projectRoot: tempDir)
        let other = tempDir + "-other"
        await manager.addWorkspaceFolder(other)
        XCTAssertEqual(manager.additionalRoots.count, 1)
        XCTAssertEqual(manager.allProjectRoots.count, 2)
    }

    func testAddWorkspaceFolderDeduplicates() async {
        let manager = CoreLSPManager(projectRoot: tempDir)
        let other = tempDir + "-other"
        await manager.addWorkspaceFolder(other)
        await manager.addWorkspaceFolder(other)
        XCTAssertEqual(manager.additionalRoots.count, 1)
    }

    func testAddWorkspaceFolderRejectsPrimaryRoot() async {
        let manager = CoreLSPManager(projectRoot: tempDir)
        await manager.addWorkspaceFolder(tempDir)
        XCTAssertTrue(manager.additionalRoots.isEmpty)
    }

    func testRemoveWorkspaceFolder() async {
        let other = tempDir + "-other"
        let manager = CoreLSPManager(
            projectRoot: tempDir,
            additionalRoots: [other]
        )
        await manager.removeWorkspaceFolder(other)
        XCTAssertTrue(manager.additionalRoots.isEmpty)
        XCTAssertEqual(manager.allProjectRoots, [WorkspaceTrustStore.normalizedProjectRoot(tempDir)])
    }

    func testRemoveNonexistentWorkspaceFolderIsNoOp() async {
        let manager = CoreLSPManager(projectRoot: tempDir)
        await manager.removeWorkspaceFolder("/nonexistent")
        XCTAssertTrue(manager.additionalRoots.isEmpty)
    }

    // MARK: - AgentEnvironment defaults

    func testAgentEnvironmentDefaultAdditionalRoots() {
        // Verify the default extension provides empty additional roots
        // We can't instantiate the protocol directly, but we can check
        // that the defaults compile and are accessible via the mock below
        let mock = MultiRootMockEnvironment(projectRoot: tempDir)
        XCTAssertTrue(mock.additionalRoots.isEmpty)
        XCTAssertEqual(mock.allProjectRoots, [tempDir])
    }
}

// MARK: - Mock for testing AgentEnvironment defaults

private final class MultiRootMockEnvironment: AgentEnvironment {
    let provider: LLMProviderInfo? = nil
    let projectRoot: String
    let hasProjectOpen: Bool = true
    let webToolsEnabled: Bool = false
    let lspManager: (any LSPRPCManaging)? = nil
    let scanResult: ScanResult? = nil

    // Non-Sendable protocol requirements are surfaced as computed constants
    // so the class holds no non-Sendable stored state and stays genuinely
    // Sendable. This mock only exercises the multi-root default helpers.
    var toolExecutor: CoreToolExecutor? { nil }
    var agentMode: AgentMode { .agent }
    var messageHistory: [[String: Any]] { [] }

    init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    func executeHook(_ request: HookExecutionRequest) async -> HookExecutionResponse { .init() }
    func executeHook(event: HookEvent, context: [String: String]) async -> HookResult { .proceed }
    func validateFiles(_ paths: [String]) async -> [String] { [] }
    func formatFiles(_ paths: [String]) async {}
    func notifyFilesChanged(_ paths: [String]) {}
    func appendMessage(_ message: [String: Any]) {}
    func replaceMessage(at index: Int, with message: [String: Any]) {}
    func compressHistoryIfNeeded() {}
    func agentRunDidStart() {}
    func agentRunDidStep() {}
    func agentRunDidFinish() {}
}
