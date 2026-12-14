//
//  ProjectSecurityScopeManager.swift
//  BurinApp
//
//  Keeps macOS sandbox access alive for user-selected project roots.
//

import Foundation
import os

private let projectSecurityScopeLogger = Logger(
    subsystem: "com.burin.code",
    category: "ProjectSecurityScope"
)

struct ProjectSecurityScopeGrant: Equatable {
    let url: URL
    let bookmarkData: Data?
    let startedAccess: Bool
}

@MainActor
final class ProjectSecurityScopeManager {
    static let shared = ProjectSecurityScopeManager()

    private var activeAccessURLs: [String: URL] = [:]
    private var bookmarkDataByPath: [String: Data] = [:]

    private init() {}

    func prepareProjectURL(_ url: URL, bookmarkData: Data? = nil) -> ProjectSecurityScopeGrant {
        let resolvedURL = resolveBookmark(bookmarkData)?.url ?? url
        let standardizedURL = resolvedURL.standardizedFileURL
        let path = standardizedURL.path

        let startedAccess: Bool
        if activeAccessURLs[path] == nil {
            startedAccess = resolvedURL.startAccessingSecurityScopedResource()
            if startedAccess {
                activeAccessURLs[path] = resolvedURL
            }
        } else {
            startedAccess = false
        }

        let refreshedBookmarkData = makeBookmarkData(for: resolvedURL) ?? bookmarkData
        if let refreshedBookmarkData {
            bookmarkDataByPath[path] = refreshedBookmarkData
        }

        return ProjectSecurityScopeGrant(
            url: standardizedURL,
            bookmarkData: refreshedBookmarkData,
            startedAccess: startedAccess
        )
    }

    func bookmarkData(for path: String) -> Data? {
        bookmarkDataByPath[Self.standardizedPath(path)]
    }

    func stopAccessingProject(at path: String) {
        let standardizedPath = Self.standardizedPath(path)
        guard let url = activeAccessURLs.removeValue(forKey: standardizedPath) else { return }
        url.stopAccessingSecurityScopedResource()
    }

    private func resolveBookmark(_ bookmarkData: Data?) -> (url: URL, isStale: Bool)? {
        guard let bookmarkData else { return nil }
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                projectSecurityScopeLogger.info(
                    "Resolved stale project bookmark for \(url.path, privacy: .private(mask: .hash))"
                )
            }
            return (url, isStale)
        } catch {
            projectSecurityScopeLogger.error(
                "Failed to resolve project bookmark: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private func makeBookmarkData(for url: URL) -> Data? {
        do {
            return try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            projectSecurityScopeLogger.error(
                "Failed to create project bookmark for \(url.path, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    private static func standardizedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
