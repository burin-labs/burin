//
//  UserProfileStore.swift
//  BurinCore
//
//  Scope-aware USER_PROFILE.md persistence for planner preferences.
//

import Foundation

public enum UserProfileScope: String, CaseIterable, Codable, Sendable {
    case user
    case project
    case cwd
}

public struct UserProfileLayer: Equatable, Identifiable, Sendable {
    public let scope: UserProfileScope
    public let path: String
    public let body: String
    public let bullets: [UserProfileBullet]

    public var id: String { "\(scope.rawValue):\(path)" }

    public init(scope: UserProfileScope, path: String, body: String) {
        self.scope = scope
        self.path = path
        self.body = body
        self.bullets = UserProfileFormat.bullets(in: body)
    }
}

public struct UserProfileWriteResult: Equatable, Sendable {
    public let written: Bool
    public let path: String
    public let deduplicated: Bool
}

public enum UserProfileStoreError: LocalizedError, Equatable {
    case invalidScope(String)
    case emptyBullet
    case emptyWorkspaceRoot
    case cwdOutsideWorkspace(cwd: String, workspaceRoot: String)
    case projectPathOutsideWorkspace(path: String, workspaceRoot: String)
    case userPathOutsideHome(path: String, home: String)

    public var errorDescription: String? {
        switch self {
        case .invalidScope(let scope):
            return "Scope must be user, project, or cwd. Got '\(scope)'."
        case .emptyBullet:
            return "Preference bullet was empty."
        case .emptyWorkspaceRoot:
            return "Workspace root was empty."
        case .cwdOutsideWorkspace(let cwd, let workspaceRoot):
            return "cwd '\(cwd)' is outside workspace root '\(workspaceRoot)'."
        case .projectPathOutsideWorkspace(let path, let workspaceRoot):
            return "Project profile path '\(path)' is outside workspace root '\(workspaceRoot)'."
        case .userPathOutsideHome(let path, let home):
            return "User profile path '\(path)' is outside home directory '\(home)'."
        }
    }
}

public final class UserProfileStore {
    private let fileManager: FileManager
    private let homeDirectory: URL

    public init(
        fileManager: FileManager = .default,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
    }

    public func loadLayers(workspaceRoot: String, cwd: String? = nil) throws -> [UserProfileLayer] {
        let paths = try paths(workspaceRoot: workspaceRoot, cwd: cwd)
        var seenPaths: Set<String> = []
        var layers: [UserProfileLayer] = []

        for scope in [UserProfileScope.user, .project, .cwd] {
            guard let path = paths[scope], seenPaths.insert(path).inserted else {
                continue
            }
            guard fileManager.fileExists(atPath: path),
                  let body = try? String(contentsOfFile: path, encoding: .utf8) else {
                continue
            }
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            layers.append(UserProfileLayer(scope: scope, path: path, body: trimmed))
        }

        return layers
    }

    public func appendBullet(
        scope rawScope: String,
        bullet: String,
        workspaceRoot: String,
        cwd: String? = nil,
        date: Date = Date()
    ) throws -> UserProfileWriteResult {
        let trimmed = bullet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw UserProfileStoreError.emptyBullet }
        let normalizedScope = rawScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let scope = UserProfileScope(rawValue: normalizedScope) else {
            throw UserProfileStoreError.invalidScope(rawScope)
        }

        let paths = try paths(workspaceRoot: workspaceRoot, cwd: cwd)
        guard let path = paths[scope] else { throw UserProfileStoreError.invalidScope(rawScope) }
        let prior = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let formatted = UserProfileFormat.appendBullet(trimmed, to: prior, date: date)

        guard !formatted.deduplicated else {
            return UserProfileWriteResult(written: false, path: path, deduplicated: true)
        }

        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        try formatted.body.write(toFile: path, atomically: true, encoding: .utf8)
        return UserProfileWriteResult(written: true, path: path, deduplicated: false)
    }

    public func forgetBullet(
        scope: UserProfileScope,
        bullet: String,
        workspaceRoot: String,
        cwd: String? = nil
    ) throws {
        let paths = try paths(workspaceRoot: workspaceRoot, cwd: cwd)
        guard let path = paths[scope],
              fileManager.fileExists(atPath: path) else {
            return
        }

        let prior = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        let updated = UserProfileFormat.removingBullet(bullet, from: prior)
        if updated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? fileManager.removeItem(atPath: path)
        } else {
            try updated.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    public func paths(workspaceRoot: String, cwd: String? = nil) throws -> [UserProfileScope: String] {
        let workspaceURL = normalizedURL(for: workspaceRoot)
        guard !workspaceURL.path.isEmpty && workspaceURL.path != "." else {
            throw UserProfileStoreError.emptyWorkspaceRoot
        }

        let homeURL = normalizedURL(for: homeDirectory.path)
        let userURL = homeURL.appendingPathComponent(".harn/USER_PROFILE.md")
        guard PathScope.contains(path: userURL.path, in: homeURL.path) else {
            throw UserProfileStoreError.userPathOutsideHome(path: userURL.path, home: homeURL.path)
        }

        let projectURL = workspaceURL.appendingPathComponent(".harn/USER_PROFILE.md")
        guard PathScope.contains(path: projectURL.path, in: workspaceURL.path) else {
            throw UserProfileStoreError.projectPathOutsideWorkspace(path: projectURL.path, workspaceRoot: workspaceURL.path)
        }

        let rawCWD = cwd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cwdURL = normalizedURL(for: rawCWD.isEmpty ? workspaceURL.path : rawCWD)
        guard PathScope.contains(path: cwdURL.path, in: workspaceURL.path) else {
            throw UserProfileStoreError.cwdOutsideWorkspace(cwd: cwdURL.path, workspaceRoot: workspaceURL.path)
        }

        let cwdProfileURL = cwdURL.appendingPathComponent(".harn/USER_PROFILE.md")
        guard PathScope.contains(path: cwdProfileURL.path, in: workspaceURL.path) else {
            throw UserProfileStoreError.cwdOutsideWorkspace(cwd: cwdProfileURL.path, workspaceRoot: workspaceURL.path)
        }

        return [
            .user: userURL.path,
            .project: projectURL.path,
            .cwd: cwdProfileURL.path
        ]
    }

    private func normalizedURL(for path: String) -> URL {
        URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL
    }

}
