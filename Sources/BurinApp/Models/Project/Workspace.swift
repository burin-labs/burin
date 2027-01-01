//
//  Workspace.swift
//  BurinApp
//
//  Multi-root workspace model.
//

import BurinCore
import Foundation
import CryptoKit

public struct Workspace: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var primary: WorkspaceRoot
    public var additionalRoots: [MountedRoot]
    public var worktrees: [Worktree]
    public var openFiles: [OpenFile]
    public var activeFileId: UUID?

    public init(
        id: UUID? = nil,
        primary: WorkspaceRoot,
        additionalRoots: [MountedRoot] = [],
        worktrees: [Worktree] = [],
        openFiles: [OpenFile] = [],
        activeFileId: UUID? = nil
    ) {
        self.id = id ?? Self.stableID(forPrimaryPath: primary.path)
        self.primary = primary
        self.additionalRoots = additionalRoots
        self.worktrees = worktrees
        self.openFiles = openFiles
        self.activeFileId = activeFileId
    }

    public init(
        id: UUID? = nil,
        primaryPath: String,
        additionalRoots: [MountedRoot] = [],
        worktrees: [Worktree] = [],
        openFiles: [OpenFile] = [],
        activeFileId: UUID? = nil
    ) {
        self.init(
            id: id,
            primary: WorkspaceRoot(path: primaryPath),
            additionalRoots: additionalRoots,
            worktrees: worktrees,
            openFiles: openFiles,
            activeFileId: activeFileId
        )
    }

    public var primaryPath: String { primary.path }
    /// The roots a warm agent runtime serves; open files, focus and worktree lists do not change it.
    public var runtimeScope: [String] {
        [primary.path] + additionalRoots.map { "\($0.mountMode.rawValue):\($0.path)" }
    }
    public var allRootPaths: [String] {
        Self.uniquePaths([primary.path] + additionalRoots.map(\.path))
    }
    public var toolAdditionalRootPaths: [String] {
        Self.uniquePaths(
            additionalRoots
                .filter { $0.mountMode != .readOnly }
                .map(\.path)
        )
        .filter { $0 != primary.path }
    }
    public var readOnlyAdditionalRootPaths: [String] {
        Self.uniquePaths(
            additionalRoots
                .filter { $0.mountMode == .readOnly }
                .map(\.path)
        )
        .filter { $0 != primary.path }
    }

    public static func stableID(forPrimaryPath path: String) -> UUID {
        let normalizedPath = (path as NSString).standardizingPath
        let digest = SHA256.hash(data: Data("burin.workspace:\(normalizedPath)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func uniquePaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    public mutating func openFile(at path: String) throws {
        let fileURL = URL(fileURLWithPath: path)
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let file = OpenFile(
            name: fileURL.lastPathComponent,
            path: (path as NSString).standardizingPath,
            content: content
        )
        openFiles.append(file)
        activeFileId = file.id
    }

    public mutating func closeFile(id: UUID) {
        openFiles.removeAll { $0.id == id }
        if activeFileId == id {
            activeFileId = openFiles.first?.id
        }
    }

    public mutating func saveActiveFile(content: String) throws {
        guard let fileId = activeFileId,
              let index = openFiles.firstIndex(where: { $0.id == fileId }) else {
            return
        }

        let path = openFiles[index].path
        try ProjectFile.write(content, to: path, by: .person())
        openFiles[index].content = content
        openFiles[index].hasUnsavedChanges = false
    }

    @discardableResult
    mutating func addOrUpdateAdditionalRoot(
        path: String,
        mountMode: MountMode,
        mountedAt: Date = Date()
    ) -> WorkspaceRootMountChange {
        let normalizedPath = (path as NSString).standardizingPath
        guard !normalizedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalidPath
        }
        guard normalizedPath != primary.path else {
            return .primaryRoot
        }
        if let index = additionalRoots.firstIndex(where: { $0.path == normalizedPath }) {
            guard additionalRoots[index].mountMode != mountMode else {
                return .alreadyMounted
            }
            additionalRoots[index] = MountedRoot(
                path: normalizedPath,
                mountMode: mountMode,
                mountedAt: mountedAt
            )
            return .updated
        }
        additionalRoots.append(MountedRoot(path: normalizedPath, mountMode: mountMode, mountedAt: mountedAt))
        return .added
    }

    @discardableResult
    mutating func reanchorPrimary(path: String) -> WorkspaceReanchorChange {
        let normalizedPath = (path as NSString).standardizingPath
        guard !normalizedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalidPath
        }
        guard normalizedPath != primary.path else {
            return .alreadyPrimary
        }
        primary = WorkspaceRoot(path: normalizedPath)
        additionalRoots = []
        worktrees = []
        return .reanchored
    }
}

enum WorkspaceRootMountChange: Equatable {
    case missingWorkspace
    case invalidPath
    case primaryRoot
    case alreadyMounted
    case added
    case updated

    var didChange: Bool {
        self == .added || self == .updated
    }
}

enum WorkspaceReanchorChange: Equatable {
    case missingWorkspace
    case invalidPath
    case alreadyPrimary
    /// The user kept the project that is open.
    case cancelled
    case reanchored

    var didChange: Bool {
        self == .reanchored
    }
}

public struct WorkspaceRoot: Codable, Equatable, Sendable {
    public let path: String
    public let displayName: String

    public init(path: String, displayName: String? = nil) {
        let normalizedPath = (path as NSString).standardizingPath
        self.path = normalizedPath
        self.displayName = displayName ?? WorkspaceRoot.defaultDisplayName(for: normalizedPath)
    }

    private static func defaultDisplayName(for path: String) -> String {
        let name = URL(fileURLWithPath: path, isDirectory: true).lastPathComponent
        return name.isEmpty ? path : name
    }
}

public struct MountedRoot: Codable, Equatable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let mountMode: MountMode
    public let mountedAt: Date

    public init(path: String, mountMode: MountMode, mountedAt: Date = Date()) {
        self.path = (path as NSString).standardizingPath
        self.mountMode = mountMode
        self.mountedAt = mountedAt
    }
}

public enum MountMode: String, Codable, Equatable, CaseIterable, Sendable {
    case readOnly = "read_only"
    case extend
    case sandboxed
}

public struct Worktree: Codable, Equatable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let branch: String
    public let isDetached: Bool
    public let isCurrent: Bool

    public init(path: String, branch: String, isDetached: Bool, isCurrent: Bool) {
        self.path = (path as NSString).standardizingPath
        self.branch = branch
        self.isDetached = isDetached
        self.isCurrent = isCurrent
    }
}

extension Worktree {
    init(info: WorktreeInfo) {
        self.init(
            path: info.path,
            branch: info.branch ?? info.head,
            isDetached: info.branch == nil,
            isCurrent: info.isCurrent
        )
    }
}

/// Represents an open file in the editor.
public struct OpenFile: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let path: String
    public var content: String
    public var hasUnsavedChanges: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        path: String,
        content: String,
        hasUnsavedChanges: Bool = false
    ) {
        self.id = id
        self.name = name
        self.path = (path as NSString).standardizingPath
        self.content = content
        self.hasUnsavedChanges = hasUnsavedChanges
    }
}
