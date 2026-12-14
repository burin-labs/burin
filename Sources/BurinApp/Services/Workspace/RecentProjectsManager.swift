//
//  RecentProjectsManager.swift
//  burin
//
//  Tracks recently opened projects for quick reopening.
//

import Foundation
import os
import BurinCore

private let recentProjectsLogger = Logger(subsystem: "com.burin.code", category: "RecentProjects")

@MainActor
class RecentProjectsManager: ObservableObject {
    static let shared = RecentProjectsManager()

    @Published var recentProjects: [RecentProject] = []

    struct RecentProject: Codable, Identifiable {
        var id: String { path }
        let path: String
        let name: String
        var lastOpened: Date
        var bookmarkData: Data?
    }

    private let maxRecents = 20
    private let storageURL: URL

    private convenience init() {
        let burinDir = URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true)
        self.init(storageURL: burinDir.appendingPathComponent("recent-projects.json"))
    }

    init(storageURL: URL) {
        self.storageURL = storageURL
        let burinDir = storageURL.deletingLastPathComponent()

        do {
            try FileManager.default.createDirectory(
                at: burinDir,
                withIntermediateDirectories: true
            )
        } catch {
            recentProjectsLogger.error("Failed to create recent projects directory \(burinDir.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }

        load()
    }

    // MARK: - Public API

    func recordProject(path: String, name: String, bookmarkData: Data? = nil, replacingPath: String? = nil) {
        let normalizedPath = (path as NSString).standardizingPath
        let replacedPath = replacingPath.map { ($0 as NSString).standardizingPath }
        let persistedBookmarkData = bookmarkData ?? ProjectSecurityScopeManager.shared.bookmarkData(for: normalizedPath)
        // Remove existing entry for this path (will re-add at top)
        recentProjects.removeAll { $0.path == normalizedPath || $0.path == replacedPath }
        if let replacedPath, replacedPath != normalizedPath {
            SpotlightIndexingService.shared.deleteProject(path: replacedPath)
        }

        let project = RecentProject(
            path: normalizedPath,
            name: name,
            lastOpened: Date(),
            bookmarkData: persistedBookmarkData
        )
        recentProjects.insert(project, at: 0)

        // Trim to max
        if recentProjects.count > maxRecents {
            recentProjects = Array(recentProjects.prefix(maxRecents))
        }

        save()
        SpotlightIndexingService.shared.indexProject(
            path: project.path,
            name: project.name,
            lastOpened: project.lastOpened
        )
    }

    func removeProject(path: String) {
        let normalizedPath = (path as NSString).standardizingPath
        recentProjects.removeAll { $0.path == normalizedPath }
        save()
        SpotlightIndexingService.shared.deleteProject(path: normalizedPath)
    }

    func clearAll() {
        recentProjects = []
        save()
        SpotlightIndexingService.shared.deleteAllProjects()
    }

    func bookmarkData(for path: String) -> Data? {
        let normalizedPath = (path as NSString).standardizingPath
        return recentProjects.first { $0.path == normalizedPath }?.bookmarkData
    }

    // MARK: - Persistence

    private func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: storageURL)
        } catch {
            recentProjectsLogger.error("Failed to read recent projects file \(self.storageURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: [RecentProject]
        do {
            decoded = try decoder.decode([RecentProject].self, from: data)
        } catch {
            recentProjectsLogger.error("Failed to decode recent projects file \(self.storageURL.lastPathComponent, privacy: .public): \(error.localizedDescription)")
            return
        }

        // Availability and bookmark access are resolved only when reopening.
        // A disconnected volume or a denied permission must not erase history.
        recentProjects = decoded.map { project in
            return RecentProject(
                path: (project.path as NSString).standardizingPath,
                name: project.name,
                lastOpened: project.lastOpened,
                bookmarkData: project.bookmarkData
            )
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(recentProjects)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            recentProjectsLogger.error("Failed to save recent projects file \(self.storageURL.path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    /// Returns a human-readable relative time string (e.g. "2 hours ago")
    static func relativeTime(from date: Date, now: Date = Date()) -> String {
        let interval = now.timeIntervalSince(date)
        let seconds = Int(interval)

        if seconds < 60 { return "Just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        if days < 7 { return "\(days)d ago" }
        let weeks = days / 7
        if weeks < 4 { return "\(weeks)w ago" }

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    /// Truncates a path for display, e.g. ~/projects/my-app
    static func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
