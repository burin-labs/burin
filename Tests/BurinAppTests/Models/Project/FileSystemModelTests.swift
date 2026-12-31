import Combine
import XCTest
@testable import BurinCore
@testable import BurinApp

final class FileSystemModelTests: XCTestCase {
    private var tempDir: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = NSTemporaryDirectory() + "BurinFileSystemTest_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tempDir)
        super.tearDown()
    }

    @MainActor
    func testScanDirectoryFindsFiles() {
        // Create test files
        FileManager.default.createFile(atPath: "\(tempDir!)/hello.swift", contents: nil)
        FileManager.default.createFile(atPath: "\(tempDir!)/world.ts", contents: nil)

        let model = FileSystemModel()
        let nodes = model.scanDirectory(tempDir, depth: 0)

        XCTAssertEqual(nodes.count, 2)
        XCTAssertTrue(nodes.contains { $0.name == "hello.swift" })
        XCTAssertTrue(nodes.contains { $0.name == "world.ts" })
    }

    @MainActor
    func testScanDirectoryHidesHiddenFiles() throws {
        FileManager.default.createFile(atPath: "\(tempDir!)/.DS_Store", contents: nil)
        FileManager.default.createFile(atPath: "\(tempDir!)/visible.swift", contents: nil)
        try FileManager.default.createDirectory(atPath: "\(tempDir!)/.git", withIntermediateDirectories: true)

        let model = FileSystemModel()
        let nodes = model.scanDirectory(tempDir, depth: 0)

        XCTAssertEqual(nodes.count, 1)
        XCTAssertEqual(nodes[0].name, "visible.swift")
    }

    @MainActor
    func testScanDirectorySortsDirectoriesFirst() throws {
        FileManager.default.createFile(atPath: "\(tempDir!)/zebra.swift", contents: nil)
        try FileManager.default.createDirectory(atPath: "\(tempDir!)/alpha_dir", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(tempDir!)/apple.swift", contents: nil)

        let model = FileSystemModel()
        let nodes = model.scanDirectory(tempDir, depth: 0)

        XCTAssertEqual(nodes.count, 3)
        XCTAssertTrue(nodes[0].isDirectory, "Directory should come first")
        XCTAssertEqual(nodes[0].name, "alpha_dir")
    }

    func testObsoleteTreeScanStopsWalkingFiles() {
        for index in 0..<200 {
            FileManager.default.createFile(atPath: "\(tempDir!)/file-\(index).swift", contents: nil)
        }

        let checks = MutexBox(initialState: 0)
        let cancelled = FileSystemModel.scanDirectorySync(
            tempDir,
            depth: 0,
            fm: .default,
            hiddenNames: [],
            isCancelled: {
                checks.withLock { count in
                    count += 1
                    return count > 10
                }
            }
        )
        XCTAssertTrue(cancelled.isEmpty)
        XCTAssertLessThan(checks.withLock { $0 }, 20)

        let complete = FileSystemModel.scanDirectorySync(
            tempDir, depth: 0, fm: .default, hiddenNames: []
        )
        XCTAssertEqual(complete.count, 200)
    }

    @MainActor
    func testRevealDuringPendingRootScanKeepsTreeAndExpansion() async throws {
        let nested = "\(tempDir!)/Sources/Editor"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        let file = "\(nested)/View.swift"
        XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: nil))

        let model = FileSystemModel()
        model.rootPath = tempDir
        model.restoreExpandedDirectories([])
        model.revealFile(path: file)
        await model.awaitPendingScan()

        let sources = try XCTUnwrap(model.rootNodes.first { $0.name == "Sources" })
        let editor = try XCTUnwrap(sources.children?.first { $0.name == "Editor" })
        XCTAssertTrue(sources.isExpanded)
        XCTAssertTrue(editor.isExpanded)
        XCTAssertEqual(editor.children?.first?.path, file)
    }

    @MainActor
    func testSelectingFileInExpandedFolderDoesNotReassignTree() async throws {
        let nested = "\(tempDir!)/Sources/Editor"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        for name in ["A.swift", "B.swift"] {
            XCTAssertTrue(FileManager.default.createFile(atPath: "\(nested)/\(name)", contents: nil))
        }
        let model = FileSystemModel()
        model.rootPath = tempDir
        model.restoreExpandedDirectories([])
        await model.awaitPendingScan()

        var publishes = 0
        let observation = model.objectWillChange.sink { publishes += 1 }
        defer { observation.cancel() }
        model.revealFile(path: "\(nested)/A.swift")
        XCTAssertGreaterThan(publishes, 0, "Revealing a file in a collapsed folder expands it")
        XCTAssertEqual(model.rootNodes.first?.isLoadingChildren, true, "An unread folder is read off the main actor")
        await model.awaitPendingScan()
        XCTAssertEqual(model.rootNodes.first?.isLoadingChildren, false)
        XCTAssertEqual(model.rootNodes.first?.children?.first?.children?.count, 2)

        publishes = 0
        model.revealFile(path: "\(nested)/B.swift")
        model.revealDirectory(path: nested)
        XCTAssertEqual(publishes, 0, "Nothing was collapsed, so nothing changes")

        // A folder the user collapsed opens again, along with what was open in it.
        model.toggleExpanded(node: try XCTUnwrap(model.rootNodes.first))
        model.revealFile(path: "\(nested)/B.swift")
        XCTAssertEqual(model.rootNodes.first?.isExpanded, true)
    }

    /// Expanding by hand and revealing a file below share one load, so neither
    /// result replaces the other.
    @MainActor
    func testRevealWhileAFolderIsLoadingExpandsTheWholePath() async throws {
        let nested = "\(tempDir!)/Sources/Editor"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: "\(nested)/A.swift", contents: nil))
        let model = FileSystemModel()
        model.rootPath = tempDir
        model.restoreExpandedDirectories([])
        await model.awaitPendingScan()

        model.toggleExpanded(node: try XCTUnwrap(model.rootNodes.first))
        model.revealFile(path: "\(nested)/A.swift")
        await model.awaitPendingScan()
        let editor = try XCTUnwrap(model.rootNodes.first?.children?.first)
        XCTAssertTrue(editor.isExpanded)
        XCTAssertEqual(editor.children?.map(\.name), ["A.swift"])
    }

    @MainActor
    func testFiveThousandFileRestoreAndSupersedingChangeStayAsynchronous() async throws {
        let paths = (0..<5_000).map { "\(tempDir!)/file-\($0).swift" }
        for path in paths {
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: nil))
        }
        let model = FileSystemModel()
        model.rootPath = tempDir
        model.restoreExpandedDirectories([])
        XCTAssertTrue(model.isScanningRoot)
        XCTAssertNotNil(model.pendingScanTask)
        XCTAssertTrue(model.rootNodes.isEmpty, "Restoring expansions must return before walking the tree")
        let duringRestore = "\(tempDir!)/during-restore.swift"
        XCTAssertTrue(FileManager.default.createFile(atPath: duringRestore, contents: nil))
        model.refreshVisibleTree(changedPaths: paths + [duringRestore])
        XCTAssertTrue(model.isScanningRoot)
        await model.awaitPendingScan()
        XCTAssertEqual(Set(model.rootNodes.map(\.path)), Set(paths + [duringRestore]))
        XCTAssertFalse(model.isScanningRoot)
        XCTAssertNil(model.pendingScanTask)

        let later = "\(tempDir!)/later.swift"
        XCTAssertTrue(FileManager.default.createFile(atPath: later, contents: nil))
        model.refreshVisibleTree(changedPaths: [later])
        await model.awaitPendingScan()
        XCTAssertEqual(model.rootNodes.count, 5_002)
        XCTAssertTrue(model.rootNodes.contains { $0.path == later })
    }

}

extension FileSystemModelTests {
    @MainActor
    func testCreateFile() {
        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let success = model.createFile(named: "new_file.swift", in: tempDir)
        XCTAssertTrue(success)
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(tempDir!)/new_file.swift"))
    }

    @MainActor
    func testCreateFileDuplicateFails() {
        FileManager.default.createFile(atPath: "\(tempDir!)/existing.swift", contents: nil)

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let success = model.createFile(named: "existing.swift", in: tempDir)
        XCTAssertFalse(success)
    }

    @MainActor
    func testCreateFolder() {
        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let success = model.createFolder(named: "new_folder", in: tempDir)
        XCTAssertTrue(success)

        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(tempDir!)/new_folder", isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }

    @MainActor
    func testCreateFolderDuplicateFails() {
        try? FileManager.default.createDirectory(
            atPath: "\(tempDir!)/existing_folder", withIntermediateDirectories: false)

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let success = model.createFolder(named: "existing_folder", in: tempDir)
        XCTAssertFalse(success)
    }

    @MainActor
    func testDeleteItemReportsTrashFailure() {
        FileManager.default.createFile(atPath: "\(tempDir!)/doomed.swift", contents: nil)

        let model = FileSystemModel()
        model.trashHandler = { _ in
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        }
        model.openFolder(at: tempDir)

        let success = model.deleteItem(at: "\(tempDir!)/doomed.swift")
        XCTAssertFalse(success)
    }

    @MainActor
    func testRenameItem() {
        FileManager.default.createFile(atPath: "\(tempDir!)/old_name.swift", contents: Data("hello".utf8))

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let newPath = model.renameItem(at: "\(tempDir!)/old_name.swift", to: "new_name.swift")
        XCTAssertNotNil(newPath)
        XCTAssertTrue(newPath!.hasSuffix("new_name.swift"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "\(tempDir!)/old_name.swift"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(tempDir!)/new_name.swift"))
    }

    @MainActor
    func testRenameToExistingNameFails() {
        FileManager.default.createFile(atPath: "\(tempDir!)/a.swift", contents: nil)
        FileManager.default.createFile(atPath: "\(tempDir!)/b.swift", contents: nil)

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let result = model.renameItem(at: "\(tempDir!)/a.swift", to: "b.swift")
        XCTAssertNil(result)
    }

    @MainActor
    func testPreferredLandingFilePrefersRootReadme() async {
        FileManager.default.createFile(atPath: "\(tempDir!)/README.md", contents: Data("# Hello".utf8))
        FileManager.default.createFile(atPath: "\(tempDir!)/main.swift", contents: Data("print(1)".utf8))

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let preferred = await model.preferredLandingFilePath()
        XCTAssertEqual(preferred, "\(tempDir!)/README.md")
    }

    @MainActor
    func testLandingSuggestionsPreferSmallerReadableFiles() async throws {
        let docsDir = "\(tempDir!)/Docs"
        try FileManager.default.createDirectory(atPath: docsDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(tempDir!)/alpha.swift", contents: Data("print(\"a\")".utf8))
        FileManager.default.createFile(atPath: "\(tempDir!)/beta.ts", contents: Data("console.log('b')".utf8))
        FileManager.default.createFile(atPath: "\(docsDir)/notes.md", contents: Data("# Notes".utf8))
        FileManager.default.createFile(atPath: "\(tempDir!)/large.json", contents: Data(repeating: 65, count: 5_000))
        FileManager.default.createFile(atPath: "\(tempDir!)/image.png", contents: Data(repeating: 0x89, count: 200))

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let suggestions = await model.landingSuggestions(limit: 3)

        XCTAssertEqual(suggestions.count, 3)
        XCTAssertTrue(suggestions.contains("\(tempDir!)/alpha.swift"))
        XCTAssertTrue(suggestions.contains("\(tempDir!)/beta.ts"))
        XCTAssertTrue(suggestions.contains("\(docsDir)/notes.md"))
        XCTAssertFalse(suggestions.contains("\(tempDir!)/image.png"))
    }

    @MainActor
    func testDuplicateItem() throws {
        let content = "test content"
        FileManager.default.createFile(atPath: "\(tempDir!)/original.swift", contents: content.data(using: .utf8))

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        let copyPath = model.duplicateItem(at: "\(tempDir!)/original.swift")
        XCTAssertNotNil(copyPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyPath!))
        XCTAssertTrue(copyPath!.contains("copy"))

        // Verify content was copied
        let copiedContent = try String(contentsOfFile: copyPath!, encoding: .utf8)
        XCTAssertEqual(copiedContent, content)
    }

    @MainActor
    func testDeleteItem() {
        let source = "\(tempDir!)/to_delete.swift"
        FileManager.default.createFile(atPath: source, contents: nil)

        let model = FileSystemModel()
        model.openFolder(at: tempDir)

        // Stub the trash strategy so the test stays sandboxed under `tempDir`
        // and never writes to the developer's real `~/.Trash`. Recording the
        // call lets us assert the production path routed through the seam.
        var trashedURLs: [URL] = []
        model.trashHandler = { url in
            trashedURLs.append(url)
            try FileManager.default.removeItem(at: url)
        }

        let success = model.deleteItem(at: source)
        XCTAssertTrue(success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source))
        XCTAssertEqual(trashedURLs, [URL(fileURLWithPath: source)])
    }

    @MainActor
    func testResolvePath() async {
        let model = FileSystemModel()
        XCTAssertTrue(model.openFolder(at: tempDir))
        await model.pendingScanTask?.value

        XCTAssertEqual(model.resolvePath("/absolute/path"), "/absolute/path")
        XCTAssertEqual(model.resolvePath("relative/path"), "\(tempDir!)/relative/path")
    }

    @MainActor
    func testOpenFolderKeepsRootVisibleDuringInitialWatcherRefresh() async throws {
        let root = "\(tempDir!)/project"
        let nested = "\(root)/nested"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        let changedFile = "\(nested)/child.swift"
        XCTAssertTrue(FileManager.default.createFile(atPath: changedFile, contents: nil))
        let store = WorkspaceTrustStore(filePath: "\(tempDir!)/workspace-trust.json")
        store.setTrustLevel(.trusted, forProjectRoot: root)
        let model = FileSystemModel(
            workspaceTrustStore: store,
            workspaceTrustPrompt: WorkspaceTrustPromptSpy(decision: nil),
            firstRunHost: .noHostedRoute
        )
        model.openFolder(at: URL(fileURLWithPath: root, isDirectory: true))

        XCTAssertEqual(model.projectName, "project")
        XCTAssertEqual(model.rootPath, root)
        XCTAssertEqual(model.fileTreeRootPath, root)
        XCTAssertTrue(model.isScanningRoot)
        // A nested watcher event arrives before the initial root task runs.
        // It must reconcile after root population rather than replacing an
        // empty tree with a narrow scan that has no parent to attach to.
        model.refreshVisibleTree(changedPaths: [changedFile])
        await model.awaitPendingScan()
        XCTAssertFalse(model.isScanningRoot)
        XCTAssertTrue(model.rootNodes.contains { $0.path == nested })
    }

    @MainActor
    func testFocusWorkspaceRootSwitchesFileTreeWithoutChangingPrimaryRoot() async throws {
        let primary = (tempDir as NSString).appendingPathComponent("primary")
        let additional = (tempDir as NSString).appendingPathComponent("additional")
        try FileManager.default.createDirectory(atPath: primary, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: additional, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(additional)/Extra.swift", contents: nil)

        let model = FileSystemModel()
        model.openFolder(at: primary)
        XCTAssertEqual(model.mountWorkspaceRoot(path: additional, mountMode: .extend), .added)

        model.focusWorkspaceRoot(path: additional)

        await waitForRootNode(named: "Extra.swift", in: model)

        XCTAssertEqual(model.rootPath, primary)
        XCTAssertEqual(model.workspace?.primary.path, primary)
        XCTAssertEqual(model.fileTreeRootPath, additional)
        XCTAssertTrue(model.rootNodes.contains { $0.name == "Extra.swift" })
    }

    @MainActor
    func testFileTreeChangeAcknowledgementPreservesOtherRootsAndNewEvents() {
        let model = FileSystemModel()
        let firstRoot = "\(tempDir!)/first"
        let secondRoot = "\(tempDir!)/second"
        let firstPath = "\(firstRoot)/A.swift"
        let secondPath = "\(secondRoot)/B.swift"
        model.recordFileTreeChanges([firstPath, secondPath])

        let firstSnapshot = model.fileTreeChangeSnapshot(for: firstRoot)
        XCTAssertEqual(firstSnapshot.paths, [firstPath])
        model.acknowledgeFileTreeChanges(through: firstSnapshot.sequence, paths: firstSnapshot.paths)
        XCTAssertEqual(model.fileTreeChangeSnapshot(for: secondRoot).paths, [secondPath])

        let secondSnapshot = model.fileTreeChangeSnapshot(for: secondRoot)
        model.recordFileTreeChanges([secondPath])
        model.acknowledgeFileTreeChanges(through: secondSnapshot.sequence, paths: secondSnapshot.paths)
        XCTAssertEqual(model.fileTreeChangeSnapshot(for: secondRoot).paths, [secondPath])
    }

    @MainActor
    func testFileTreeChangeSnapshotIncludesDescendantsOfFilesystemRoot() {
        let model = FileSystemModel()
        model.recordFileTreeChanges(["/tmp/A.swift"])

        XCTAssertEqual(model.fileTreeChangeSnapshot(for: "/").paths, ["/tmp/A.swift"])
    }

    @MainActor
    func testFileTreeChangeSnapshotRetainsPhysicalEventForSymlinkedRoot() throws {
        let model = FileSystemModel()
        let realRoot = "\(tempDir!)/real"
        let aliasRoot = "\(tempDir!)/alias"
        try FileManager.default.createDirectory(atPath: realRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: aliasRoot, withDestinationPath: realRoot)
        let physicalPath = "\(realRoot)/Sources/A.swift"
        model.recordFileTreeChanges([physicalPath])

        XCTAssertEqual(model.fileTreeChangeSnapshot(for: aliasRoot).paths, [physicalPath])
    }

    @MainActor
    func testRevealFileUsesDeepestMountedRoot() async throws {
        let primary = (tempDir as NSString).appendingPathComponent("primary")
        let nestedRoot = (primary as NSString).appendingPathComponent("nested")
        let featureDir = (nestedRoot as NSString).appendingPathComponent("Sources/Feature")
        let filePath = (featureDir as NSString).appendingPathComponent("Thing.swift")
        try FileManager.default.createDirectory(atPath: featureDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: filePath, contents: nil)

        let model = FileSystemModel()
        model.openFolder(at: primary)
        XCTAssertEqual(model.mountWorkspaceRoot(path: nestedRoot, mountMode: .extend), .added)

        model.revealFile(path: filePath)

        await waitForRootNode(named: "Sources", in: model)
        XCTAssertEqual(model.fileTreeRootPath, nestedRoot)
        XCTAssertTrue(model.expandedDirectoryPaths.contains(featureDir))
    }

    @MainActor
    func testOpenFolderPromptsAndStoresTrustDecisionForUnknownWorkspace() {
        let store = WorkspaceTrustStore(filePath: "\(tempDir!)/workspace-trust.json")
        let prompt = WorkspaceTrustPromptSpy(decision: .trusted)
        let model = FileSystemModel(workspaceTrustStore: store, workspaceTrustPrompt: prompt, firstRunHost: .noHostedRoute)

        model.openFolder(at: tempDir)

        XCTAssertEqual(prompt.callCount, 1)
        XCTAssertEqual(model.workspaceTrustLevel, .trusted)
        XCTAssertEqual(store.trustLevel(forProjectRoot: tempDir), .trusted)
    }

    /// With a hosted key and nothing saved, the IDE asks the same combined card the
    /// terminal does, and one answer records both trust and the destination.
    @MainActor
    func testOpenFolderAsksCombinedSetupWhenAHostedRouteExists() throws {
        let store = WorkspaceTrustStore(filePath: "\(tempDir!)/workspace-trust.json")
        var saved: [InferenceReach] = []
        let host = FirstRunHost(
            hostedCredential: { true },
            destinationSaved: { false },
            saveDestination: { saved.append($0) }
        )
        let prompt = FirstRunAnswerSpy { card in
            card.options.first { $0.trust && $0.destination == .hostedOpenWeight }
        }
        let model = FileSystemModel(workspaceTrustStore: store, workspaceTrustPrompt: prompt, firstRunHost: host)

        model.openFolder(at: tempDir)

        let card = try XCTUnwrap(prompt.cards.first)
        XCTAssertEqual(card.title, "Set up Burin")
        XCTAssertEqual(card.options.count, 4)
        XCTAssertTrue(card.options[card.defaultIndex].trust)
        XCTAssertEqual(card.options[card.defaultIndex].destination, .localOnly)
        XCTAssertEqual(saved, [.hostedOpenWeight])
        XCTAssertEqual(store.trustLevel(forProjectRoot: tempDir), .trusted)
    }

    /// The card no longer blocks opening: the folder is open and read-only
    /// while it waits, and dismissing it records nothing, so it is asked again.
    @MainActor
    func testOpenFolderOpensReadOnlyWhileTheCardWaitsAndDismissingRecordsNothing() {
        let store = WorkspaceTrustStore(filePath: "\(tempDir!)/workspace-trust.json")
        let prompt = HeldFirstRunPrompt()
        let model = FileSystemModel(workspaceTrustStore: store, workspaceTrustPrompt: prompt, firstRunHost: .noHostedRoute)

        XCTAssertTrue(model.openFolder(at: tempDir))

        XCTAssertNotNil(model.rootPath)
        XCTAssertEqual(model.workspaceTrustLevel, .untrusted)
        XCTAssertEqual(prompt.held.count, 1, "the card is asked after the folder opens")
        prompt.held.removeFirst()(nil)
        XCTAssertNil(store.trustLevel(forProjectRoot: tempDir))
        XCTAssertEqual(model.workspaceTrustLevel, .untrusted)

        XCTAssertTrue(model.openFolder(at: tempDir))
        XCTAssertEqual(prompt.held.count, 1, "an unanswered card is asked again")
        let trust = prompt.cards[1].options.first { $0.trust }
        prompt.held.removeFirst()(trust)
        XCTAssertEqual(model.workspaceTrustLevel, .trusted)
        XCTAssertEqual(store.trustLevel(forProjectRoot: tempDir), .trusted)
    }

    @MainActor
    func testOpenFolderUsesStoredTrustWithoutPrompting() {
        let store = WorkspaceTrustStore(filePath: "\(tempDir!)/workspace-trust.json")
        store.setTrustLevel(.trusted, forProjectRoot: tempDir)
        let prompt = WorkspaceTrustPromptSpy(decision: nil)
        let model = FileSystemModel(workspaceTrustStore: store, workspaceTrustPrompt: prompt, firstRunHost: .noHostedRoute)

        model.openFolder(at: tempDir)

        XCTAssertEqual(prompt.callCount, 0)
        XCTAssertEqual(model.workspaceTrustLevel, .trusted)
        XCTAssertEqual(model.rootPath, tempDir)
    }

    @MainActor
    func testOpenUserCreatedWorktreeRecordsInheritedTrustWithoutPrompting() throws {
        let parent = "\(tempDir!)/checkout"
        let child = "\(tempDir!)/feature"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let gitPath = try XCTUnwrap(ExecutableResolver.resolve("git"))
        func git(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: gitPath)
            process.arguments = ["-C", parent] + args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, "git \(args)")
        }
        try git(["init"])
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-m", "seed"])
        try git(["worktree", "add", "-b", "feature", child])

        let store = WorkspaceTrustStore(filePath: "\(tempDir!)/workspace-trust.json")
        store.setTrustLevel(.trusted, forProjectRoot: parent)
        let prompt = WorkspaceTrustPromptSpy(decision: nil)
        let model = FileSystemModel(
            workspaceTrustStore: store,
            workspaceTrustPrompt: prompt,
            firstRunHost: .noHostedRoute,
            inheritWorktreeTrust: true
        )
        model.openFolder(at: child)

        XCTAssertEqual(prompt.callCount, 0)
        XCTAssertEqual(model.workspaceTrustLevel, .trusted)
        XCTAssertEqual(store.record(forProjectRoot: child)?.derivedFrom?.operation, "git-worktree-open")

        store.setTrustLevel(.untrusted, forProjectRoot: child)
        let reopened = FileSystemModel(
            workspaceTrustStore: store,
            workspaceTrustPrompt: prompt,
            firstRunHost: .noHostedRoute,
            inheritWorktreeTrust: true
        )
        reopened.openFolder(at: child)
        XCTAssertEqual(reopened.workspaceTrustLevel, .untrusted)
        XCTAssertEqual(prompt.callCount, 0)
    }

    @MainActor
    func testTrustCurrentWorkspacePersistsTrustDecision() {
        let store = WorkspaceTrustStore(filePath: "\(tempDir!)/workspace-trust.json")
        let prompt = WorkspaceTrustPromptSpy(decision: .untrusted)
        let model = FileSystemModel(workspaceTrustStore: store, workspaceTrustPrompt: prompt, firstRunHost: .noHostedRoute)

        model.openFolder(at: tempDir)
        model.trustCurrentWorkspace()

        XCTAssertEqual(model.workspaceTrustLevel, .trusted)
        XCTAssertEqual(store.trustLevel(forProjectRoot: tempDir), .trusted)
    }

    @MainActor
    func testDepthLimitPreventsInfiniteRecursion() throws {
        // Create deeply nested structure
        var path = tempDir!
        for i in 0..<12 {
            path = (path as NSString).appendingPathComponent("level\(i)")
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }

        let model = FileSystemModel()
        let nodes = model.scanDirectory(tempDir, depth: 0)
        // Should not crash or hang — depth is limited to 10
        XCTAssertFalse(nodes.isEmpty)
    }

    @MainActor
    func testRefreshDirectoryPreservesExpandedNestedDirectories() async throws {
        let parent = "\(tempDir!)/Sources"
        let nested = "\(parent)/BurinApp"
        try FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(nested)/main.swift", contents: nil)

        let model = FileSystemModel()
        model.rootPath = tempDir
        model.restoreExpandedDirectories([parent, nested])
        await model.awaitPendingScan()

        guard let sourcesNode = model.rootNodes.first(where: { $0.path == parent }),
              let nestedNode = sourcesNode.children?.first(where: { $0.path == nested }) else {
            return XCTFail("Expected nested folder structure in initial scan")
        }

        XCTAssertTrue(nestedNode.isExpanded)
        XCTAssertTrue(model.expandedDirectoryPaths.contains(nested))

        FileManager.default.createFile(atPath: "\(tempDir!)/README.md", contents: Data("# Readme".utf8))
        model.refreshDirectory(path: tempDir)

        guard let refreshedParent = model.rootNodes.first(where: { $0.path == parent }),
              let refreshedNested = refreshedParent.children?.first(where: { $0.path == nested }) else {
            return XCTFail("Expected nested folder structure after refresh")
        }

        XCTAssertTrue(refreshedParent.isExpanded, "Top-level folders should remain expanded after refresh")
        XCTAssertTrue(refreshedNested.isExpanded, "Expanded nested folders should stay open after refresh")
        XCTAssertNotNil(refreshedNested.children, "Expanded nested folders should keep loaded children after refresh")
    }

    /// A change the watcher reports reaches the visible tree as its own path.
    /// Events come from `ManualFileSystemEvents`: a loaded CI Mac's event
    /// service can hold a write's event for over a minute. OS delivery and the
    /// root-sentinel filter are covered in `FSEventsFileSystemWatcherTests`.
    @MainActor
    func testExternalFileChangeRefreshesVisibleTree() async throws {
        let projectRoot = "\(tempDir!)/project"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: false)
        let events = ManualFileSystemEvents()
        let model = FileSystemModel()
        model.makeFileTreeWatcher = { _ in FileSystemWatcher(events: events) }
        model.openFolder(at: projectRoot)
        model.startWatchingFileTree()
        defer { model.stopWatchingFileTree() }
        await model.awaitPendingScan()

        for (name, directory) in [("created-outside-ide", true), ("created-outside-ide.swift", false)] {
            let path = "\(projectRoot)/\(name)"
            let before = model.fileTreeChangeSnapshot(for: projectRoot)
            let appeared = expectation(description: "Watcher publishes \(name)")
            let observation = model.$rootNodes
                .first { nodes in nodes.contains { $0.path == path } }
                .sink { _ in appeared.fulfill() }
            if directory {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            } else {
                XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data("// external edit\n".utf8)))
            }
            events.report([path])
            await fulfillment(of: [appeared], timeout: 10)
            observation.cancel()
            let after = model.fileTreeChangeSnapshot(for: projectRoot)
            XCTAssertGreaterThan(after.sequence, before.sequence, "The model must consume a watcher event")
            XCTAssertTrue(after.paths.contains { $0.hasSuffix("/\(name)") }, "The model must record \(name) itself: changed=\(after.paths.sorted())")
        }
    }

    @MainActor
    func testWatcherRefreshesOnlyChangedBranchAcrossSymlinkedRoot() async throws {
        let physicalRoot = "\(tempDir!)/physical"
        let aliasRoot = "\(tempDir!)/alias"
        for name in ["A", "B"] {
            try FileManager.default.createDirectory(
                atPath: "\(physicalRoot)/\(name)", withIntermediateDirectories: true
            )
        }
        try FileManager.default.createSymbolicLink(atPath: aliasRoot, withDestinationPath: physicalRoot)

        let model = FileSystemModel()
        model.rootPath = aliasRoot
        model.restoreExpandedDirectories(["\(aliasRoot)/A", "\(aliasRoot)/B"])
        await model.awaitPendingScan()

        let first = "\(physicalRoot)/A/new.swift"
        let second = "\(physicalRoot)/B/later.swift"
        XCTAssertTrue(FileManager.default.createFile(atPath: first, contents: nil))
        XCTAssertTrue(FileManager.default.createFile(atPath: second, contents: nil))
        model.refreshVisibleTree(changedPaths: [first])
        await model.awaitPendingScan()

        let a = model.rootNodes.first { $0.name == "A" }
        let b = model.rootNodes.first { $0.name == "B" }
        XCTAssertTrue(a?.children?.contains { $0.name == "new.swift" } == true)
        XCTAssertFalse(b?.children?.contains { $0.name == "later.swift" } == true,
                       "An unrelated expanded branch must not be scanned")

        // Two watcher deliveries can arrive before the first scan returns to
        // the main actor. The newer generation must retain both dirty folders.
        let another = "\(physicalRoot)/A/another.swift"
        XCTAssertTrue(FileManager.default.createFile(atPath: another, contents: nil))
        model.refreshVisibleTree(changedPaths: [another])
        model.refreshVisibleTree(changedPaths: [second])
        await model.awaitPendingScan()
        XCTAssertTrue(model.rootNodes.first { $0.name == "A" }?.children?.contains {
            $0.name == "another.swift"
        } == true)
        XCTAssertTrue(model.rootNodes.first { $0.name == "B" }?.children?.contains {
            $0.name == "later.swift"
        } == true)

        // A bare directory event is the watcher's overflow fallback. It must
        // still reconcile all expanded descendants rather than trusting the
        // narrower file-event path.
        let overflowFile = "\(physicalRoot)/B/overflow.swift"
        XCTAssertTrue(FileManager.default.createFile(atPath: overflowFile, contents: nil))
        model.refreshVisibleTree(changedPaths: [physicalRoot])
        await model.awaitPendingScan()
        XCTAssertTrue(model.rootNodes.first { $0.name == "B" }?.children?.contains {
            $0.name == "overflow.swift"
        } == true)
    }

    @MainActor
    func testRestoreExpandedDirectoriesCanKeepTopLevelFoldersCollapsed() async throws {
        try FileManager.default.createDirectory(atPath: "\(tempDir!)/Sources", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: "\(tempDir!)/Tests", withIntermediateDirectories: true)

        let model = FileSystemModel()
        model.rootPath = tempDir
        model.restoreExpandedDirectories([])
        await model.awaitPendingScan()

        XCTAssertEqual(model.rootNodes.count, 2)
        XCTAssertTrue(model.rootNodes.allSatisfy { !$0.isExpanded }, "Saved collapsed state should not auto-expand top-level folders")
        XCTAssertTrue(model.expandedDirectoryPaths.isEmpty)
    }

    @MainActor
    /// Deterministically wait for the model's in-flight root-tree scan to finish.
    ///
    /// The previous implementation polled `rootNodes` with `Task.yield()`, which
    /// only relinquishes the current main-actor execution; it does NOT guarantee
    /// the off-actor `Task.detached` filesystem walk (and the continuation that
    /// assigns `rootNodes` back on the main actor) has completed. When the OS
    /// scheduler hadn't run that detached work within 200 yields, the helper
    /// returned silently and the subsequent assertion saw stale `rootNodes`,
    /// producing the CI flake. Awaiting the tracked scan task removes the race.
    private func waitForRootNode(named _: String, in model: FileSystemModel) async {
        await model.awaitPendingScan()
    }
}

@MainActor
private final class WorkspaceTrustPromptSpy: WorkspaceTrustPrompting {
    private let decision: WorkspaceTrustLevel?
    private(set) var callCount = 0

    init(decision: WorkspaceTrustLevel?) {
        self.decision = decision
    }

    func presentFirstRunSetup(
        projectRoot: String,
        card: FirstRunSetupCard,
        answer: @escaping @MainActor (FirstRunSetupOption?) -> Void
    ) {
        callCount += 1
        guard let decision else { return answer(nil) }
        answer(card.options.first { $0.trust == (decision == .trusted) })
    }
}

@MainActor
private final class FirstRunAnswerSpy: WorkspaceTrustPrompting {
    private let answer: (FirstRunSetupCard) -> FirstRunSetupOption?
    private(set) var cards: [FirstRunSetupCard] = []

    init(answer: @escaping (FirstRunSetupCard) -> FirstRunSetupOption?) {
        self.answer = answer
    }

    func presentFirstRunSetup(
        projectRoot: String,
        card: FirstRunSetupCard,
        answer reply: @escaping @MainActor (FirstRunSetupOption?) -> Void
    ) {
        cards.append(card)
        reply(answer(card))
    }
}

private extension FirstRunHost {
    /// No hosted key: the card asks trust and nothing else.
    static let noHostedRoute = FirstRunHost(
        hostedCredential: { false },
        destinationSaved: { false },
        saveDestination: { _ in }
    )
}

/// Holds each card's answer until the test gives it, the way a sheet waits.
@MainActor
private final class HeldFirstRunPrompt: WorkspaceTrustPrompting {
    private(set) var cards: [FirstRunSetupCard] = []
    var held: [@MainActor (FirstRunSetupOption?) -> Void] = []

    func presentFirstRunSetup(
        projectRoot: String,
        card: FirstRunSetupCard,
        answer: @escaping @MainActor (FirstRunSetupOption?) -> Void
    ) {
        cards.append(card)
        held.append(answer)
    }
}
