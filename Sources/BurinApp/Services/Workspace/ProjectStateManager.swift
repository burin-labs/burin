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

    func configure(projectRoot: String) {
        self.projectRoot = projectRoot
        load()
    }

    func configure(workspace: Workspace) {
        configure(projectRoot: workspace.primary.path)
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
        guard let root = projectRoot, let url = stateFileURL else { return }
        let state = ProjectState(languageOverrides: languageOverrides)
        do {
            let data = try JSONEncoder().encode(state)
            try ProjectHousekeeping.write(data, to: ".burin/\(url.lastPathComponent)", in: root)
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
