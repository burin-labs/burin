//
//  WorkspaceStateManagerTests.swift
//  burin
//

import XCTest
@testable import BurinApp

@MainActor
final class WorkspaceStateManagerTests: XCTestCase {

    // MARK: - WorkspaceState.empty defaults

    func testEmptyStateHasSensibleDefaults() {
        let state = WorkspaceState.empty

        XCTAssertNil(state.workspaceID)
        XCTAssertNil(state.primaryPath)
        XCTAssertTrue(state.openTabPaths.isEmpty)
        XCTAssertNil(state.selectedFilePath)
        XCTAssertNil(state.expandedDirectoryPaths)
        XCTAssertEqual(state.fileTreeWidth, 240)
        XCTAssertEqual(state.llmPanelWidth, 320)
        XCTAssertEqual(state.terminalHeight, 180)
        XCTAssertTrue(state.showTerminal)
        XCTAssertTrue(state.showLLMPanel)
        XCTAssertTrue(state.showMinimap)
        XCTAssertNil(state.splitPanes)
        XCTAssertNil(state.isHomeTabOpen)
        XCTAssertNil(state.isHomeTabActive)
    }

    // MARK: - Codable round-trip (empty state)

    func testEmptyStateRoundTrip() throws {
        let original = WorkspaceState.empty

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WorkspaceState.self, from: data)

        XCTAssertEqual(decoded.openTabPaths, original.openTabPaths)
        XCTAssertEqual(decoded.selectedFilePath, original.selectedFilePath)
        XCTAssertEqual(decoded.expandedDirectoryPaths, original.expandedDirectoryPaths)
        XCTAssertEqual(decoded.fileTreeWidth, original.fileTreeWidth)
        XCTAssertEqual(decoded.llmPanelWidth, original.llmPanelWidth)
        XCTAssertEqual(decoded.terminalHeight, original.terminalHeight)
        XCTAssertEqual(decoded.showTerminal, original.showTerminal)
        XCTAssertEqual(decoded.showLLMPanel, original.showLLMPanel)
        XCTAssertEqual(decoded.showMinimap, original.showMinimap)
        XCTAssertNil(decoded.splitPanes)
        XCTAssertEqual(decoded.isHomeTabOpen, original.isHomeTabOpen)
        XCTAssertEqual(decoded.isHomeTabActive, original.isHomeTabActive)
    }

    func testHomeTabStateRoundTrip() throws {
        let original = WorkspaceState(
            openTabPaths: [],
            selectedFilePath: nil,
            fileTreeWidth: 280,
            llmPanelWidth: 420,
            terminalHeight: 160,
            showTerminal: false,
            showLLMPanel: true,
            showMinimap: true,
            splitPanes: nil,
            isHomeTabOpen: true,
            isHomeTabActive: true,
            lastSaved: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WorkspaceState.self, from: data)

        XCTAssertEqual(decoded.isHomeTabOpen, true)
        XCTAssertEqual(decoded.isHomeTabActive, true)
    }

    func testWorkspaceStateDecodesOldJSONWithoutHomeFields() throws {
        let legacyJSON = """
        {
          "openTabPaths": [],
          "selectedFilePath": null,
          "fileTreeWidth": 240,
          "llmPanelWidth": 320,
          "terminalHeight": 180,
          "showTerminal": true,
          "showLLMPanel": true,
          "showMinimap": true,
          "lastSaved": "2023-11-14T22:13:20Z"
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WorkspaceState.self, from: Data(legacyJSON.utf8))

        XCTAssertNil(decoded.isHomeTabOpen)
        XCTAssertNil(decoded.isHomeTabActive)
    }

    // MARK: - SplitPaneState encoding/decoding

    func testSplitPaneStateWithNilFilePath() throws {
        let pane = WorkspaceState.SplitPaneState(filePath: nil, isFocused: false)

        let encoder = JSONEncoder()
        let data = try encoder.encode(pane)
        let decoded = try JSONDecoder().decode(WorkspaceState.SplitPaneState.self, from: data)

        XCTAssertNil(decoded.filePath)
        XCTAssertFalse(decoded.isFocused)
    }

    // MARK: - Fully populated state round-trip

    func testFullyPopulatedStateRoundTrip() throws {
        let referenceDate = Date(timeIntervalSince1970: 1_700_000_000)
        let original = WorkspaceState(
            openTabPaths: ["/Users/test/project/main.swift", "/Users/test/project/README.md"],
            selectedFilePath: "/Users/test/project/main.swift",
            expandedDirectoryPaths: ["/Users/test/project/Sources", "/Users/test/project/Sources/BurinApp"],
            fileTreeWidth: 300,
            llmPanelWidth: 450,
            terminalHeight: 200,
            showTerminal: false,
            showLLMPanel: false,
            showMinimap: false,
            splitPanes: [
                .init(filePath: "/Users/test/project/main.swift", isFocused: true),
                .init(filePath: "/Users/test/project/README.md", isFocused: false)
            ],
            lastSaved: referenceDate
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(WorkspaceState.self, from: data)

        XCTAssertEqual(decoded.openTabPaths, original.openTabPaths)
        XCTAssertEqual(decoded.selectedFilePath, original.selectedFilePath)
        XCTAssertEqual(decoded.expandedDirectoryPaths ?? [], original.expandedDirectoryPaths ?? [])
        XCTAssertEqual(decoded.fileTreeWidth, original.fileTreeWidth)
        XCTAssertEqual(decoded.llmPanelWidth, original.llmPanelWidth)
        XCTAssertEqual(decoded.terminalHeight, original.terminalHeight)
        XCTAssertEqual(decoded.showTerminal, original.showTerminal)
        XCTAssertEqual(decoded.showLLMPanel, original.showLLMPanel)
        XCTAssertEqual(decoded.showMinimap, original.showMinimap)

        XCTAssertNotNil(decoded.splitPanes)
        XCTAssertEqual(decoded.splitPanes?.count, 2)
        XCTAssertEqual(decoded.splitPanes?[0].filePath, "/Users/test/project/main.swift")
        XCTAssertTrue(decoded.splitPanes?[0].isFocused ?? false)
        XCTAssertEqual(decoded.splitPanes?[1].filePath, "/Users/test/project/README.md")
        XCTAssertFalse(decoded.splitPanes?[1].isFocused ?? true)

        // ISO 8601 encoding drops sub-second precision, so compare to the nearest second
        XCTAssertEqual(
            decoded.lastSaved.timeIntervalSince1970,
            referenceDate.timeIntervalSince1970,
            accuracy: 1.0
        )
    }

    // MARK: - Save + Load round-trip

    func testSaveAndLoadRoundTrip() throws {
        let manager = WorkspaceStateManager.shared

        // Use a unique fake project path that won't collide with real data
        let projectRoot = "/tmp/burin-test-\(UUID().uuidString)"
        let workspace = Workspace(primaryPath: projectRoot)
        defer { manager.clear(for: workspace) }

        // Create a file so the load validation pass keeps it in openTabPaths
        let tempFile = projectRoot + "/test.swift"
        try FileManager.default.createDirectory(
            atPath: projectRoot,
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: tempFile, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let original = WorkspaceState(
            openTabPaths: [tempFile],
            selectedFilePath: tempFile,
            expandedDirectoryPaths: [projectRoot + "/Sources"],
            fileTreeWidth: 280,
            llmPanelWidth: 400,
            terminalHeight: 150,
            showTerminal: true,
            showLLMPanel: false,
            showMinimap: true,
            splitPanes: [
                .init(filePath: tempFile, isFocused: true)
            ],
            lastSaved: Date()
        )

        // saveImmediately bypasses debounce
        manager.saveImmediately(state: original, for: workspace)

        let loaded = manager.load(for: workspace)
        XCTAssertNotNil(loaded, "State should load successfully after saving")

        guard let loaded = loaded else { return }

        XCTAssertEqual(loaded.workspaceID, workspace.id)
        XCTAssertEqual(loaded.primaryPath, projectRoot)
        XCTAssertEqual(loaded.openTabPaths, original.openTabPaths)
        XCTAssertEqual(loaded.selectedFilePath, original.selectedFilePath)
        XCTAssertEqual(loaded.expandedDirectoryPaths ?? [], original.expandedDirectoryPaths ?? [])
        XCTAssertEqual(loaded.fileTreeWidth, original.fileTreeWidth)
        XCTAssertEqual(loaded.llmPanelWidth, original.llmPanelWidth)
        XCTAssertEqual(loaded.terminalHeight, original.terminalHeight)
        XCTAssertEqual(loaded.showTerminal, original.showTerminal)
        XCTAssertEqual(loaded.showLLMPanel, original.showLLMPanel)
        XCTAssertEqual(loaded.showMinimap, original.showMinimap)
        XCTAssertEqual(loaded.splitPanes?.count, 1)
        XCTAssertEqual(loaded.splitPanes?[0].filePath, tempFile)
    }

    func testClearRemovesState() {
        let manager = WorkspaceStateManager.shared
        let projectRoot = "/tmp/burin-test-clear-\(UUID().uuidString)"
        let workspace = Workspace(primaryPath: projectRoot)
        defer { manager.clear(for: workspace) }

        manager.saveImmediately(state: .empty, for: workspace)
        manager.clear(for: workspace)

        let loaded = manager.load(for: workspace)
        XCTAssertNil(loaded, "State should be nil after clearing")
    }

    func testLoadReturnsNilForUnknownProject() {
        let manager = WorkspaceStateManager.shared
        let loaded = manager.load(for: Workspace(primaryPath: "/nonexistent/project/\(UUID().uuidString)"))
        XCTAssertNil(loaded)
    }

    func testRecentProjectsIncludesSavedWorkspace() throws {
        let manager = WorkspaceStateManager.shared
        let projectRoot = "/tmp/burin-test-recents-\(UUID().uuidString)"
        let workspace = Workspace(primaryPath: projectRoot)
        defer { manager.clear(for: workspace) }

        try FileManager.default.createDirectory(atPath: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        manager.saveImmediately(state: .empty, for: workspace)

        let recentProjects = manager.recentProjects()
        XCTAssertTrue(recentProjects.contains { $0.path == projectRoot })
    }
}
