//
//  WorkspaceStateManager.swift
//  burin
//
//  Persists and restores workspace state: open files, tab order, selected file,
//  split pane layout, terminal sessions, panel widths, and window size.
//  State is saved per workspace id to a JSON file in ~/.burin/workspaces/.
//

import Foundation
import os
import BurinCore

private let workspaceStateLog = Logger(subsystem: "com.burin.code", category: "WorkspaceState")

// MARK: - Workspace State Model

struct WorkspaceState: Codable, Sendable {
    var workspaceID: UUID?
    var primaryPath: String?
    var openTabPaths: [String]
    var selectedFilePath: String?
    var expandedDirectoryPaths: [String]?
    var fileTreeWidth: Double
    var llmPanelWidth: Double
    var terminalHeight: Double
    var showTerminal: Bool
    var showLLMPanel: Bool
    var showMinimap: Bool
    var splitPanes: [SplitPaneState]?
    var pinnedTabPaths: [String]?
    var previewTabPath: String?
    var tabStates: [TabState]?
    var openCanvasIds: [String]?
    var activeCanvasId: String?
    var isHomeTabOpen: Bool?
    var isHomeTabActive: Bool?
    var lastSaved: Date

    struct SplitPaneState: Codable {
        let filePath: String?
        let isFocused: Bool
    }

    /// Per-tab state for cursor and scroll position restoration.
    struct TabState: Codable {
        let filePath: String
        let cursorPosition: Int?
        let scrollOffset: Double?
    }

    static let empty = WorkspaceState(
        workspaceID: nil,
        primaryPath: nil,
        openTabPaths: [],
        selectedFilePath: nil,
        expandedDirectoryPaths: nil,
        fileTreeWidth: 240,
        llmPanelWidth: 320,
        terminalHeight: 180,
        showTerminal: true,
        showLLMPanel: true,
        showMinimap: true,
        splitPanes: nil,
        pinnedTabPaths: nil,
        tabStates: nil,
        lastSaved: Date()
    )

    /// Look up the saved tab state for a given file path.
    func tabState(for path: String) -> TabState? {
        tabStates?.first { $0.filePath == path }
    }
}

// MARK: - Workspace State Manager

@MainActor
class WorkspaceStateManager {
    static let shared = WorkspaceStateManager()

    private let baseDirectory: URL
    private var saveDebounceTimers: [UUID: Timer] = [:]

    private init() {
        baseDirectory = URL(fileURLWithPath: BurinPlatformPaths.burinFile("workspaces"), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        } catch {
            workspaceStateLog.error("Failed to create workspace state directory \(self.baseDirectory.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    // MARK: - Save

    func save(state: WorkspaceState, for workspace: Workspace) {
        saveDebounceTimers[workspace.id]?.invalidate()
        saveDebounceTimers[workspace.id] = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.saveDebounceTimers[workspace.id] = nil
                self?.performSave(state: state, for: workspace)
            }
        }
    }

    func saveImmediately(state: WorkspaceState, for workspace: Workspace) {
        // An older state still waiting would otherwise be written over this one.
        saveDebounceTimers.removeValue(forKey: workspace.id)?.invalidate()
        performSave(state: state, for: workspace, async: false)
    }

    private func performSave(state: WorkspaceState, for workspace: Workspace, async: Bool = true) {
        var mutableState = state
        mutableState.workspaceID = workspace.id
        mutableState.primaryPath = workspace.primary.path
        mutableState.lastSaved = Date()
        // Immutable snapshot so the @Sendable write closure captures a `let`
        // (a captured mutable `var` cannot cross into concurrent execution).
        let stateToWrite = mutableState
        let fileURL = stateFileURL(for: workspace)
        let primaryPath = workspace.primary.path

        let writeBlock: @Sendable () -> Void = {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = .prettyPrinted
            do {
                let data = try encoder.encode(stateToWrite)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                workspaceStateLog.error("Failed to save workspace state for \(primaryPath, privacy: .private(mask: .hash)) to \(fileURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }

        if async {
            Task.detached(priority: .background) { writeBlock() }
        } else {
            writeBlock()
        }
    }

    // MARK: - Load

    func load(for workspace: Workspace) -> WorkspaceState? {
        let fileURL = stateFileURL(for: workspace)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let state = try decoder.decode(WorkspaceState.self, from: data)

            // Validate that files still exist
            let validPaths = state.openTabPaths.filter { FileManager.default.fileExists(atPath: $0) }
            let validPathSet = Set(validPaths)
            var validState = state
            validState.openTabPaths = validPaths
            if let selected = validState.selectedFilePath,
               !FileManager.default.fileExists(atPath: selected) {
                validState.selectedFilePath = validPaths.first
            }
            // Filter tab states to only include valid paths
            validState.tabStates = validState.tabStates?.filter { validPathSet.contains($0.filePath) }

            return validState
        } catch {
            workspaceStateLog.error("Failed to load workspace state for \(workspace.primary.path, privacy: .private(mask: .hash)) from \(fileURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Clear

    func clear(for workspace: Workspace) {
        saveDebounceTimers[workspace.id]?.invalidate()
        saveDebounceTimers[workspace.id] = nil
        let fileURL = stateFileURL(for: workspace)
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            if (error as NSError).code != NSFileNoSuchFileError {
                workspaceStateLog.error("Failed to clear workspace state for \(workspace.primary.path, privacy: .private(mask: .hash)) at \(fileURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Recent Projects

    func recentProjects() -> [(path: String, lastOpened: Date)] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: baseDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: .skipsHiddenFiles
            )
        } catch {
            workspaceStateLog.error("Failed to enumerate workspace states in \(self.baseDirectory.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }

        return files.compactMap { url -> (String, Date)? in
            guard url.pathExtension == "json" else { return nil }
            do {
                let data = try Data(contentsOf: url)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let state = try decoder.decode(WorkspaceState.self, from: data)

                guard let path = state.primaryPath else { return nil }
                guard FileManager.default.fileExists(atPath: path) else { return nil }

                return (path, state.lastSaved)
            } catch {
                workspaceStateLog.error("Failed to read recent workspace state at \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
                return nil
            }
        }
        .sorted { $0.1 > $1.1 }
    }

    // MARK: - Helpers

    private func stateFileURL(for workspace: Workspace) -> URL {
        baseDirectory.appendingPathComponent("\(workspace.id.uuidString).json")
    }
}
