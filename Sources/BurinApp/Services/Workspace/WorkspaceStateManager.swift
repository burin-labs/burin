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

struct CapturedState: Sendable {
    let number: Int
    let project: UUID
    let state: WorkspaceState
    let file: URL
}

/// Writes states off the main thread, one after another. A state taken before
/// the one on disk is dropped, however late it arrives.
final class WorkspaceStateWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.burin.workspace-state", qos: .utility)
    /// Used on `queue` only.
    private var written: [UUID: Int] = [:]

    func write(_ captured: CapturedState) {
        queue.async { [self] in
            guard captured.number > written[captured.project, default: 0] else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = .prettyPrinted
            do {
                try encoder.encode(captured.state).write(to: captured.file, options: .atomic)
                written[captured.project] = captured.number
            } catch {
                workspaceStateLog.error("Failed to save workspace state to \(captured.file.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
        }
    }

    /// Returns when everything handed over so far is written.
    func finish() { queue.sync {} }
}

// MARK: - Workspace State Manager

@MainActor
class WorkspaceStateManager {
    static let shared = WorkspaceStateManager()

    private let baseDirectory: URL
    private var waiting: [UUID: (timer: Timer, state: CapturedState)] = [:]
    private var captures = 0
    private let writer = WorkspaceStateWriter()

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
        waiting[workspace.id]?.timer.invalidate()
        let captured = capture(state, of: workspace)
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.waiting[workspace.id]?.state.number == captured.number else { return }
                self.waiting[workspace.id] = nil
                self.writer.write(captured)
            }
        }
        waiting[workspace.id] = (timer, captured)
    }

    func saveImmediately(state: WorkspaceState, for workspace: Workspace) {
        waiting.removeValue(forKey: workspace.id)?.timer.invalidate()
        writer.write(capture(state, of: workspace))
        writer.finish()
    }

    /// For quitting: what is still waiting is on disk when this returns.
    func finishSaving() {
        for (timer, state) in waiting.values {
            timer.invalidate()
            writer.write(state)
        }
        waiting = [:]
        writer.finish()
    }

    /// Numbered in the order the states were taken, so that the newest one wins
    /// whenever each is written.
    func capture(_ state: WorkspaceState, of workspace: Workspace) -> CapturedState {
        captures += 1
        var state = state
        state.workspaceID = workspace.id
        state.primaryPath = workspace.primary.path
        state.lastSaved = Date()
        return CapturedState(number: captures, project: workspace.id, state: state, file: stateFileURL(for: workspace))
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
        waiting.removeValue(forKey: workspace.id)?.timer.invalidate()
        writer.finish()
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
