//
//  CrashRecoveryTests.swift
//  burin
//
//  Tests for crash recovery infrastructure: AutoSaveService, CrashDetectionService,
//  RecoverableFile model, and WorkspaceState.TabState persistence.
//

import XCTest
@testable import BurinApp

// MARK: - CrashDetectionService tests

@MainActor
final class CrashDetectionServiceTests: XCTestCase {

    /// Each test gets its own temp directory so parallel runs don't race
    /// on the same PID file.
    private var tempRecoveryDir: URL!
    private var pidFile: URL!
    private var service: CrashDetectionService!

    override func setUp() async throws {
        try await super.setUp()
        tempRecoveryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-crash-test-\(UUID().uuidString)")
        pidFile = tempRecoveryDir.appendingPathComponent("pid")
        service = CrashDetectionService(recoveryDir: tempRecoveryDir)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRecoveryDir)
        service = nil
        try await super.tearDown()
    }

    func testWritePIDCreatesFile() async {
        service.writePID()

        let exists = FileManager.default.fileExists(atPath: pidFile.path)
        XCTAssertTrue(exists, "PID file should exist after writePID()")

        let contents = try? String(contentsOf: pidFile, encoding: .utf8)
        let pid = contents?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(pid, "\(ProcessInfo.processInfo.processIdentifier)")
    }

    func testClearPIDRemovesFile() async {
        service.writePID()
        service.clearPID()

        let exists = FileManager.default.fileExists(atPath: pidFile.path)
        XCTAssertFalse(exists, "PID file should be removed after clearPID()")
    }

    func testCheckForCrashDetectsOrphanedPID() async {
        // Write a PID that definitely doesn't exist (use a very high PID)
        let fakePID: Int32 = 99999
        // Verify this PID isn't actually running
        let running = kill(fakePID, 0)
        guard running == -1 && errno == ESRCH else {
            // PID 99999 happens to be running — skip this test
            return
        }

        try? "\(fakePID)".write(to: pidFile, atomically: true, encoding: .utf8)

        service.checkForCrash()
        let crashed = service.previousSessionCrashed
        XCTAssertTrue(crashed, "Should detect crash when previous PID is not running")
    }

    func testCheckForCrashDetectsRunningProcess() async {
        // Write our own PID — we're obviously still running
        let ourPID = ProcessInfo.processInfo.processIdentifier
        try? "\(ourPID)".write(to: pidFile, atomically: true, encoding: .utf8)

        service.checkForCrash()
        let crashed = service.previousSessionCrashed
        XCTAssertFalse(crashed, "Should not detect crash when PID is still running")
    }

    func testCheckForCrashNoPIDFile() async {
        // Ensure no PID file exists
        try? FileManager.default.removeItem(at: pidFile)

        service.checkForCrash()
        let crashed = service.previousSessionCrashed
        XCTAssertFalse(crashed, "Should not detect crash when no PID file exists")
    }

    func testCheckForCrashCorruptPIDFile() async {
        // Write garbage to PID file
        try? "not-a-number".write(to: pidFile, atomically: true, encoding: .utf8)

        service.checkForCrash()
        let crashed = service.previousSessionCrashed
        XCTAssertTrue(crashed, "Should treat corrupt PID file as a crash")
    }

}

// MARK: - RecoverableFile tests

@MainActor
final class RecoverableFileTests: XCTestCase {

    func testFileNameExtraction() {
        let file = RecoverableFile(
            originalPath: "/Users/test/project/src/main.swift",
            cachedContent: "content",
            timestamp: Date(),
            originalFileExists: true,
            projectRoot: "/Users/test/project"
        )
        XCTAssertEqual(file.fileName, "main.swift")
    }

    func testRelativePathWithProjectRoot() {
        let file = RecoverableFile(
            originalPath: "/Users/test/project/src/main.swift",
            cachedContent: "content",
            timestamp: Date(),
            originalFileExists: true,
            projectRoot: "/Users/test/project"
        )
        XCTAssertEqual(file.relativePath, "src/main.swift")
    }

    func testRelativePathWithoutProjectRoot() {
        let file = RecoverableFile(
            originalPath: "/Users/test/project/src/main.swift",
            cachedContent: "content",
            timestamp: Date(),
            originalFileExists: true,
            projectRoot: nil
        )
        XCTAssertEqual(file.relativePath, "/Users/test/project/src/main.swift")
    }

    func testRelativePathProjectRootNotPrefix() {
        let file = RecoverableFile(
            originalPath: "/other/path/file.swift",
            cachedContent: "content",
            timestamp: Date(),
            originalFileExists: true,
            projectRoot: "/Users/test/project"
        )
        XCTAssertEqual(file.relativePath, "/other/path/file.swift")
    }

    func testFormattedTimestampNotEmpty() {
        let file = RecoverableFile(
            originalPath: "/test.swift",
            cachedContent: "",
            timestamp: Date(),
            originalFileExists: true,
            projectRoot: nil
        )
        XCTAssertFalse(file.formattedTimestamp.isEmpty)
    }

    func testIdentifiable() {
        let file = RecoverableFile(
            originalPath: "/Users/test/main.swift",
            cachedContent: "content",
            timestamp: Date(),
            originalFileExists: true,
            projectRoot: nil
        )
        XCTAssertEqual(file.id, "/Users/test/main.swift")
    }
}

// MARK: - AutoSaveService tests

@MainActor
final class AutoSaveServiceTests: XCTestCase {

    override func tearDown() async throws {
        // Restore defaults so tests don't leak state
        await MainActor.run {
            let service = AutoSaveService.shared
            service.isEnabled = true
            service.interval = .thirtySeconds
            service.saveMode = .both
        }
        try await super.tearDown()
    }

    func testIntervalValues() {
        XCTAssertEqual(AutoSaveService.Interval.fiveSeconds.rawValue, 5)
        XCTAssertEqual(AutoSaveService.Interval.tenSeconds.rawValue, 10)
        XCTAssertEqual(AutoSaveService.Interval.fifteenSeconds.rawValue, 15)
        XCTAssertEqual(AutoSaveService.Interval.thirtySeconds.rawValue, 30)
        XCTAssertEqual(AutoSaveService.Interval.sixtySeconds.rawValue, 60)
        XCTAssertEqual(AutoSaveService.Interval.twoMinutes.rawValue, 120)
        XCTAssertEqual(AutoSaveService.Interval.fiveMinutes.rawValue, 300)
    }

    func testIntervalIdentifiable() {
        let interval = AutoSaveService.Interval.thirtySeconds
        XCTAssertEqual(interval.id, 30)
    }

    func testSaveModeValues() {
        XCTAssertEqual(AutoSaveService.SaveMode.interval.rawValue, "interval")
        XCTAssertEqual(AutoSaveService.SaveMode.focusLoss.rawValue, "focusLoss")
        XCTAssertEqual(AutoSaveService.SaveMode.both.rawValue, "both")
    }

    func testSaveModeIdentifiable() {
        let mode = AutoSaveService.SaveMode.both
        XCTAssertEqual(mode.id, "both")
    }

    func testStartAndStop() async {
        let service = AutoSaveService.shared
        service.start()
        service.stop()
        // Should not crash — basic lifecycle test
    }

    func testStartWhenDisabled() async {
        let service = AutoSaveService.shared
        await MainActor.run { service.isEnabled = false }
        service.start()
        service.stop()
        await MainActor.run { service.isEnabled = true }
    }

    func testSaveOnFocusLossGuardsDisabled() async {
        let service = AutoSaveService.shared
        await MainActor.run {
            service.isEnabled = false
            service.saveMode = .both
        }
        // Should return immediately without crashing
        service.saveOnFocusLoss()
    }

    func testSaveOnFocusLossGuardsIntervalMode() async {
        let service = AutoSaveService.shared
        await MainActor.run {
            service.isEnabled = true
            service.saveMode = .interval
        }
        // Should return immediately — focus loss not active in interval-only mode
        service.saveOnFocusLoss()
    }

}

// MARK: - UnsavedChangesManager untitled detection tests

@MainActor
final class UntitledPathTests: XCTestCase {

    func testUntitledExactMatch() {
        XCTAssertTrue(UnsavedChangesManager.isUntitledPath("/project/Untitled"))
    }

    func testUntitledWithNumber() {
        XCTAssertTrue(UnsavedChangesManager.isUntitledPath("/project/Untitled-1"))
        XCTAssertTrue(UnsavedChangesManager.isUntitledPath("/project/Untitled-42"))
    }

    func testRegularFileNotUntitled() {
        XCTAssertFalse(UnsavedChangesManager.isUntitledPath("/project/main.swift"))
        XCTAssertFalse(UnsavedChangesManager.isUntitledPath("/project/README.md"))
    }

    func testUntitledInFilenameNotPrefix() {
        XCTAssertFalse(UnsavedChangesManager.isUntitledPath("/project/MyUntitled"))
        XCTAssertFalse(UnsavedChangesManager.isUntitledPath("/project/NotUntitled-1"))
    }

    func testUntitledInDirectoryPath() {
        // Only the filename matters, not parent directories
        XCTAssertFalse(UnsavedChangesManager.isUntitledPath("/Untitled/main.swift"))
    }
}

@MainActor
final class UnsavedChangesManagerCacheTests: XCTestCase {

    func testCacheAndRestoreRoundTrip() throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-unsaved-\(UUID().uuidString)", isDirectory: true)
        let sourceDir = projectRoot.appendingPathComponent("Sources", isDirectory: true)
        let fileURL = sourceDir.appendingPathComponent("Main.swift")

        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try "print(\"saved\")\n".write(to: fileURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        let manager = UnsavedChangesManager.shared
        manager.clearCache()
        manager.projectRoot = projectRoot.path

        let documents = OpenDocuments()
        let doc = try documents.open(fileURL.path)
        doc.change(to: "print(\"unsaved\")\n", basedOn: doc.content)

        manager.cacheUnsavedContent()

        XCTAssertTrue(manager.hasCachedContent())
        XCTAssertEqual(manager.cachedFilePaths(), [fileURL.path])
        XCTAssertEqual(manager.restoreCachedContent(for: fileURL.path), "print(\"unsaved\")\n")

        manager.clearCache()
        documents.closeAll()
        manager.projectRoot = nil
    }
}

// MARK: - WorkspaceState.TabState tests

@MainActor
final class TabStateTests: XCTestCase {

    /// The older state is saved by a timer. On a busy Mac its write can still
    /// be waiting when the project is left and its tabs are saved for good.
    func testAnOlderStateNeverReplacesANewerOne() async throws {
        let workspace = Workspace(primaryPath: "/tmp/burin-state-order-\(UUID().uuidString)")
        defer { WorkspaceStateManager.shared.clear(for: workspace) }
        var (older, newer) = (WorkspaceState.empty, WorkspaceState.empty)
        older.terminalHeight = 1
        newer.terminalHeight = 2

        // Keeps every thread for background work taken until the newer one is saved.
        let busy = (0..<200).map { _ in Task.detached(priority: .background) { _ = usleep(50_000) } }
        WorkspaceStateManager.shared.save(state: older, for: workspace)
        try await Task.sleep(for: .seconds(1.3))
        WorkspaceStateManager.shared.saveImmediately(state: newer, for: workspace)
        for task in busy { await task.value }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(WorkspaceStateManager.shared.load(for: workspace)?.terminalHeight, 2)
    }

    /// Even one that is handed over after it.
    func testAStateTakenEarlierButWrittenLaterIsDropped() {
        let (manager, writer) = (WorkspaceStateManager.shared, WorkspaceStateWriter())
        let workspace = Workspace(primaryPath: "/tmp/burin-state-number-\(UUID().uuidString)")
        let other = Workspace(primaryPath: workspace.primary.path + "-other")
        defer { for each in [workspace, other] { manager.clear(for: each) } }
        var (older, newer) = (WorkspaceState.empty, WorkspaceState.empty)
        older.terminalHeight = 1
        newer.terminalHeight = 2

        let first = manager.capture(older, of: workspace)
        let elsewhere = manager.capture(older, of: other)
        let second = manager.capture(newer, of: workspace)
        for state in [second, first, elsewhere] { writer.write(state) }
        writer.finish()

        XCTAssertEqual(manager.load(for: workspace)?.terminalHeight, 2)
        XCTAssertEqual(manager.load(for: other)?.terminalHeight, 1, "each project has its own order")
    }

    func testQuittingWritesTheStateThatWasStillWaiting() {
        let workspace = Workspace(primaryPath: "/tmp/burin-state-quit-\(UUID().uuidString)")
        defer { WorkspaceStateManager.shared.clear(for: workspace) }
        var state = WorkspaceState.empty
        state.terminalHeight = 3
        WorkspaceStateManager.shared.save(state: state, for: workspace)
        WorkspaceStateManager.shared.finishSaving()
        XCTAssertEqual(WorkspaceStateManager.shared.load(for: workspace)?.terminalHeight, 3)
    }

    func testTabStateLookup() {
        let state = WorkspaceState(
            openTabPaths: ["/a.swift", "/b.swift"],
            selectedFilePath: "/a.swift",
            fileTreeWidth: 240,
            llmPanelWidth: 320,
            terminalHeight: 180,
            showTerminal: true,
            showLLMPanel: true,
            showMinimap: true,
            tabStates: [
                .init(filePath: "/a.swift", cursorPosition: 10, scrollOffset: nil),
                .init(filePath: "/b.swift", cursorPosition: 25, scrollOffset: 100.0)
            ],
            lastSaved: Date()
        )

        let tabA = state.tabState(for: "/a.swift")
        XCTAssertNotNil(tabA)
        XCTAssertEqual(tabA?.cursorPosition, 10)
        XCTAssertNil(tabA?.scrollOffset)

        let tabB = state.tabState(for: "/b.swift")
        XCTAssertNotNil(tabB)
        XCTAssertEqual(tabB?.cursorPosition, 25)
        XCTAssertEqual(tabB?.scrollOffset, 100.0)

        let missing = state.tabState(for: "/c.swift")
        XCTAssertNil(missing)
    }

    func testTabStateLookupNilTabStates() {
        let state = WorkspaceState.empty
        XCTAssertNil(state.tabState(for: "/any.swift"))
    }

    func testWorkspaceStateWithTabStatesRoundTrip() throws {
        let referenceDate = Date(timeIntervalSince1970: 1_700_000_000)
        let original = WorkspaceState(
            openTabPaths: ["/a.swift", "/b.swift"],
            selectedFilePath: "/a.swift",
            fileTreeWidth: 240,
            llmPanelWidth: 320,
            terminalHeight: 180,
            showTerminal: true,
            showLLMPanel: true,
            showMinimap: true,
            tabStates: [
                .init(filePath: "/a.swift", cursorPosition: 10, scrollOffset: 50.0),
                .init(filePath: "/b.swift", cursorPosition: nil, scrollOffset: nil)
            ],
            lastSaved: referenceDate
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WorkspaceState.self, from: data)

        XCTAssertEqual(decoded.tabStates?.count, 2)
        XCTAssertEqual(decoded.tabStates?[0].filePath, "/a.swift")
        XCTAssertEqual(decoded.tabStates?[0].cursorPosition, 10)
        XCTAssertEqual(decoded.tabStates?[0].scrollOffset, 50.0)
        XCTAssertEqual(decoded.tabStates?[1].filePath, "/b.swift")
        XCTAssertNil(decoded.tabStates?[1].cursorPosition)
        XCTAssertNil(decoded.tabStates?[1].scrollOffset)
    }

    func testBackwardsCompatibilityWithoutTabStates() throws {
        // Simulate JSON from before tabStates was added
        let json = """
        {
            "openTabPaths": ["/a.swift"],
            "selectedFilePath": "/a.swift",
            "fileTreeWidth": 240,
            "llmPanelWidth": 320,
            "terminalHeight": 180,
            "showTerminal": true,
            "showLLMPanel": true,
            "showMinimap": true,
            "lastSaved": "2024-01-01T00:00:00Z"
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let state = try decoder.decode(WorkspaceState.self, from: Data(json.utf8))

        XCTAssertEqual(state.openTabPaths, ["/a.swift"])
        XCTAssertNil(state.tabStates, "tabStates should be nil when absent from JSON")
        XCTAssertNil(state.pinnedTabPaths, "pinnedTabPaths should be nil when absent from JSON")
        XCTAssertNil(state.splitPanes, "splitPanes should be nil when absent from JSON")
    }

    func testSaveAndLoadWithTabStates() throws {
        let manager = WorkspaceStateManager.shared
        let projectRoot = "/tmp/burin-test-tabstate-\(UUID().uuidString)"
        let workspace = Workspace(primaryPath: projectRoot)
        defer { manager.clear(for: workspace) }

        let tempFile = projectRoot + "/test.swift"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: tempFile, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let original = WorkspaceState(
            openTabPaths: [tempFile],
            selectedFilePath: tempFile,
            fileTreeWidth: 240,
            llmPanelWidth: 320,
            terminalHeight: 180,
            showTerminal: true,
            showLLMPanel: true,
            showMinimap: true,
            tabStates: [
                .init(filePath: tempFile, cursorPosition: 55, scrollOffset: 200.0)
            ],
            lastSaved: Date()
        )

        manager.saveImmediately(state: original, for: workspace)
        let loaded = manager.load(for: workspace)

        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.tabStates?.count, 1)
        XCTAssertEqual(loaded?.tabStates?[0].filePath, tempFile)
        XCTAssertEqual(loaded?.tabStates?[0].cursorPosition, 55)
        XCTAssertEqual(loaded?.tabStates?[0].scrollOffset, 200.0)
    }

    func testLoadFiltersTabStatesForDeletedFiles() throws {
        let manager = WorkspaceStateManager.shared
        let projectRoot = "/tmp/burin-test-filter-\(UUID().uuidString)"
        let workspace = Workspace(primaryPath: projectRoot)
        defer { manager.clear(for: workspace) }

        let existingFile = projectRoot + "/exists.swift"
        let deletedFile = projectRoot + "/deleted.swift"
        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: existingFile, contents: nil)
        FileManager.default.createFile(atPath: deletedFile, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let original = WorkspaceState(
            openTabPaths: [existingFile, deletedFile],
            selectedFilePath: existingFile,
            fileTreeWidth: 240,
            llmPanelWidth: 320,
            terminalHeight: 180,
            showTerminal: true,
            showLLMPanel: true,
            showMinimap: true,
            tabStates: [
                .init(filePath: existingFile, cursorPosition: 10, scrollOffset: nil),
                .init(filePath: deletedFile, cursorPosition: 20, scrollOffset: nil)
            ],
            lastSaved: Date()
        )

        manager.saveImmediately(state: original, for: workspace)

        // Delete one file before loading
        try FileManager.default.removeItem(atPath: deletedFile)

        let loaded = manager.load(for: workspace)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.openTabPaths, [existingFile])
        XCTAssertEqual(loaded?.tabStates?.count, 1)
        XCTAssertEqual(loaded?.tabStates?[0].filePath, existingFile)
    }
}
