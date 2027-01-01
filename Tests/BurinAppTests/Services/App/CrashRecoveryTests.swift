//
//  CrashRecoveryTests.swift
//  burin
//
//  Tests for AutoSaveService and WorkspaceState.TabState persistence.
//

import XCTest
@testable import BurinApp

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

// MARK: - WorkspaceState.TabState tests

@MainActor
final class TabStateTests: XCTestCase {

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
