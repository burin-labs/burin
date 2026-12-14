//
//  ProjectStateManager.swift
//  burin
//
//  Persists workspace-local state (language overrides, etc.) to disk.
//  State is scoped to the workspace primary root and saved as JSON.
//

import Foundation
import os
import BurinCore

@MainActor
class ProjectStateManager: ObservableObject {
    static let shared = ProjectStateManager()
    private let logger = Logger(subsystem: "com.burin.code", category: "ProjectState")

    /// filePath → language id override (e.g. "/path/to/file" → "python")
    @Published private(set) var languageOverrides: [String: String] = [:]

    private(set) var projectRoot: String?
    private let fileManager = FileManager.default

    private var stateFileURL: URL? {
        guard let root = projectRoot else { return nil }
        let burinDir = (root as NSString).appendingPathComponent(".burin")
        return URL(fileURLWithPath: burinDir).appendingPathComponent("project-state.json")
    }

    /// Paths the IDE is currently holding "dirty" markers on so a concurrent
    /// agent run can read them out of `.burin/dirty-buffers.json` and avoid
    /// stomping unsaved editor changes. Tracked here so we can publish a
    /// fresh file every time the editor adds or removes a marker.
    ///
    /// Cross-process synchronisation used to live inside the Swift CodeIndex
    /// agent registry; that module was deleted in #403 in favour of the
    /// `code_index` hostlib state, which is owned by each Harn agent VM. The
    /// IDE no longer shares an in-memory lock table with running agents, so
    /// the contract is now file-based: the IDE writes the dirty list, the
    /// agent pipeline reads it on each edit, and stale entries fall off
    /// when buffers are saved.
    private var dirtyPaths: Set<String> = []

    func configure(projectRoot: String) {
        self.projectRoot = projectRoot
        load()
        persistDirtyBuffers()
        // F5: keep the burin://assistive URL handler's project-scope cache
        // in sync so it can refuse open-file URLs that escape the project.
        AssistiveCommandRouterProjectRoot.shared.set(projectRoot)
    }

    func configure(workspace: Workspace) {
        configure(projectRoot: workspace.primary.path)
    }

    func tearDown() {
        guard projectRoot != nil else { return }
        dirtyPaths.removeAll()
        persistDirtyBuffers()
        // F5: clear assistive-router scope when the workspace closes.
        AssistiveCommandRouterProjectRoot.shared.set(nil)
    }

    // MARK: - IDE dirty buffer markers

    /// Mark a path as having unsaved IDE edits. Persists to
    /// `.burin/dirty-buffers.json` so other Burin processes can skip it.
    func lockDirtyPath(_ absolutePath: String) {
        dirtyPaths.insert(absolutePath)
        persistDirtyBuffers()
    }

    /// Drop the dirty marker for a path (buffer was saved or closed).
    func releaseDirtyPath(_ absolutePath: String) {
        dirtyPaths.remove(absolutePath)
        persistDirtyBuffers()
    }

    private var dirtyBuffersURL: URL? {
        guard let root = projectRoot else { return nil }
        return URL(fileURLWithPath: root)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("dirty-buffers.json", isDirectory: false)
    }

    private func persistDirtyBuffers() {
        guard let url = dirtyBuffersURL else { return }
        do {
            let dir = url.deletingLastPathComponent()
            if let root = projectRoot {
                try BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: root)
            }
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            let payload: [String: Any] = [
                "version": 1,
                "paths": dirtyPaths.sorted()
            ]
            let data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.sortedKeys, .prettyPrinted]
            )
            try data.write(to: url, options: .atomic)
        } catch {
            let path = url.path
            let message = error.localizedDescription
            logger.error("Failed to persist dirty buffers at \(path, privacy: .public): \(message, privacy: .public)")
        }
    }

    // MARK: - Language Overrides

    func setLanguageOverride(forFile path: String, languageId: String?) {
        if let langId = languageId {
            languageOverrides[path] = langId
        } else {
            languageOverrides.removeValue(forKey: path)
        }
        save()
    }

    func languageOverride(forFile path: String) -> String? {
        languageOverrides[path]
    }

    func clearAllOverrides() {
        languageOverrides.removeAll()
        save()
    }

    /// Effective language ID for a file, considering overrides
    func effectiveLanguageId(forPath path: String) -> String {
        if let override = languageOverrides[path] {
            return override
        }
        if let entry = LanguageRegistry.shared.language(forPath: path) {
            return entry.id
        }
        // Try content-based detection
        if let detected = LanguageInference.detect(filePath: path) {
            return detected
        }
        return "plaintext"
    }

    func effectiveDisplayName(forPath path: String) -> String {
        let langId = effectiveLanguageId(forPath: path)
        return LanguageRegistry.shared.language(forExtension: langId)?.displayName ?? langId.uppercased()
    }

    // MARK: - Persistence

    private struct ProjectState: Codable {
        var languageOverrides: [String: String]
    }

    private func save() {
        guard let url = stateFileURL else { return }
        let state = ProjectState(languageOverrides: languageOverrides)
        do {
            let dir = url.deletingLastPathComponent()
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.error("Failed to save project state at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func load() {
        guard let url = stateFileURL else {
            languageOverrides = [:]
            return
        }
        do {
            let data = try Data(contentsOf: url)
            let state = try JSONDecoder().decode(ProjectState.self, from: data)
            languageOverrides = state.languageOverrides
        } catch {
            if fileManager.fileExists(atPath: url.path) {
                logger.error("Failed to load project state at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            languageOverrides = [:]
        }
    }
}
