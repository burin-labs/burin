//
//  WorkspaceTrustStore.swift
//  BurinCore
//
//  Per-user trust decisions for project folders. Project-local capability
//  files under `.burin/` are ignored until the folder is explicitly trusted.
//

import Foundation
import BurinHostCoreBindings

public enum WorkspaceTrustLevel: String, Codable, Sendable, Equatable {
    case trusted
    case untrusted

    public var allowsProjectCapabilities: Bool {
        self == .trusted
    }
}

/// Where a self-granted trust record came from (bc#6598).
///
/// Burin grants trust to a linked worktree derived from an already trusted
/// checkout, either at creation or when the folder opens. Recording the origin
/// is what makes that grant auditable rather than
/// magic: a reader of the ledger can see which root it descended from and which
/// operation produced it, without consulting anything outside the file.
public struct DerivedTrustProvenance: Codable, Sendable, Equatable {
    public let path: String
    public let id: String
    public let operation: String

    public init(path: String, id: String, operation: String) {
        self.path = path
        self.id = id
        self.operation = operation
    }
}

public struct WorkspaceTrustRecord: Codable, Sendable, Equatable {
    public let id: String
    public let path: String
    public let trustLevel: WorkspaceTrustLevel
    public let createdAt: String
    public let updatedAt: String
    /// Absent on a record the user set themselves, which is the common case.
    ///
    /// The Rust ledger owner preserves this provenance when a decision changes;
    /// the native record is a read-only projection.
    public let derivedFrom: DerivedTrustProvenance?

    public init(
        id: String,
        path: String,
        trustLevel: WorkspaceTrustLevel,
        createdAt: String,
        updatedAt: String,
        derivedFrom: DerivedTrustProvenance? = nil
    ) {
        self.id = id
        self.path = path
        self.trustLevel = trustLevel
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.derivedFrom = derivedFrom
    }
}

private struct WorkspaceTrustFile: Decodable {
    let entries: [WorkspaceTrustRecord]
}

private struct WorkspaceTrustMutation: Decodable {
    let entry: WorkspaceTrustRecord?
    let granted: Bool?
    let removed: Bool?
}

public final class WorkspaceTrustStore: @unchecked Sendable {
    public static let shared = WorkspaceTrustStore()

    public static func defaultFilePath() -> String {
        BurinPlatformPaths.burinFile("workspace-trust.json")
    }

    public static func normalizedProjectRoot(_ projectRoot: String) -> String {
        BurinHostCoreBindings.workspaceTrustIdentity(
            projectRoot: BurinPlatformPaths.expandHome(in: projectRoot)
        ).path
    }

    public static func workspaceID(for projectRoot: String) -> String {
        BurinHostCoreBindings.workspaceTrustIdentity(
            projectRoot: BurinPlatformPaths.expandHome(in: projectRoot)
        ).id
    }

    public static func effectiveTrustLevel(
        projectRoot: String,
        explicitTrust: WorkspaceTrustLevel? = nil,
        store: WorkspaceTrustStore = .shared
    ) -> WorkspaceTrustLevel {
        explicitTrust ?? store.trustLevel(forProjectRoot: projectRoot) ?? .untrusted
    }

    private let filePath: String
    private let logger: BurinLogger
    private let boundaries: @Sendable () -> [String]

    public init(
        filePath: String? = nil, logger: BurinLogger? = nil,
        boundaries: @escaping @Sendable () -> [String] = { BurinPlatformPaths.projectSearchBoundaries() }
    ) {
        self.boundaries = boundaries
        let resolved = filePath ?? Self.defaultFilePath()
        self.filePath = resolved
        self.logger = logger ?? BurinLogger(subsystem: "burincode", category: "workspace-trust")
    }

    public var path: String {
        filePath
    }

    public func trustLevel(forProjectRoot projectRoot: String) -> WorkspaceTrustLevel? {
        record(forProjectRoot: projectRoot)?.trustLevel
    }

    public func isTrusted(projectRoot: String) -> Bool {
        trustLevel(forProjectRoot: projectRoot) == .trusted
    }

    /// Whether programs the project names may run in `directory`: a trusted
    /// folder, or a worktree whose repository belongs to one.
    public func allowsProjectPrograms(in directory: String) -> Bool {
        if let recorded = trustLevel(forProjectRoot: directory) { return recorded == .trusted }
        return Self.linkedWorktreeParent(for: directory).map {
            isTrusted(projectRoot: $0) && !boundaries().contains(Self.normalizedProjectRoot($0))
        } == true
    }

    /// Refuses to run a program for a folder that is not trusted.
    public func requireProjectPrograms(in directory: String) throws {
        guard allowsProjectPrograms(in: directory) else { throw FolderNotTrusted() }
    }

    /// The trusted project `directory` belongs to, if there is one. It can be a
    /// folder inside the project, as for an edit in a single file.
    public func trustedProject(containing directory: String) -> String? {
        var folder = (directory as NSString).standardizingPath
        // An answer for home or a folder above it covers only that folder.
        let (opened, ends) = (folder, Set(boundaries()))
        while !folder.isEmpty, folder == opened || !ends.contains(Self.normalizedProjectRoot(folder)) {
            if let recorded = trustLevel(forProjectRoot: folder) {
                if recorded == .trusted { return folder }
                break
            }
            let parent = (folder as NSString).deletingLastPathComponent
            if parent == folder { break }
            folder = parent
        }
        return allowsProjectPrograms(in: directory) ? directory : nil
    }

    /// Whether the folder a trust hold names is trusted and is still the one
    /// the session works in. An answer for another folder, or for a folder the
    /// session has since left, is "not trusted", so that hold is asked again.
    public func isTrusted(heldRoot: String?, activeRoot: String) -> Bool {
        guard let heldRoot, !heldRoot.isEmpty, !activeRoot.isEmpty else { return false }
        let held = Self.normalizedProjectRoot(heldRoot)
        guard held == Self.normalizedProjectRoot(activeRoot) else { return false }
        return isTrusted(projectRoot: held)
    }

    public func record(forProjectRoot projectRoot: String) -> WorkspaceTrustRecord? {
        guard let json = BurinHostCoreBindings.workspaceTrustRecord(
            ledgerPath: filePath,
            projectRoot: BurinPlatformPaths.expandHome(in: projectRoot)
        ) else { return nil }
        do {
            return try JSONDecoder().decode(WorkspaceTrustRecord.self, from: Data(json.utf8))
        } catch {
            logger.error("Failed to decode workspace trust record at \(self.filePath); treating as unavailable")
            return nil
        }
    }

    public func listAll() -> [WorkspaceTrustRecord] {
        return loadAll().entries.sorted { $0.path < $1.path }
    }

    public func inheritedPolicyParent(forProjectRoot projectRoot: String) -> String? {
        BurinHostCoreBindings.inheritedWorkspacePolicyParent(
            ledgerPath: filePath,
            projectRoot: BurinPlatformPaths.expandHome(in: projectRoot)
        )
    }

    /// Record a linked worktree discovered when a folder is opened. This is
    /// deliberately a write, not a computed effective-trust fallback: the
    /// decision is visible and a later explicit distrust remains authoritative.
    @discardableResult
    public func recordDiscoveredWorktreeTrust(
        forProjectRoot projectRoot: String,
        enabled: Bool = true
    ) -> WorkspaceTrustRecord? {
        guard enabled, record(forProjectRoot: projectRoot) == nil,
              let parent = Self.linkedWorktreeParent(for: projectRoot),
              trustLevel(forProjectRoot: parent) == .trusted else {
            return nil
        }
        do {
            let json = try BurinHostCoreBindings.recordDerivedWorkspaceTrust(
                ledgerPath: filePath,
                projectRoot: BurinPlatformPaths.expandHome(in: projectRoot),
                parentRoot: parent,
                operation: "git-worktree-open",
                nowIso: isoNow()
            )
            let outcome = try JSONDecoder().decode(WorkspaceTrustMutation.self, from: Data(json.utf8))
            return outcome.granted == true ? outcome.entry : nil
        } catch {
            logger.error("Failed to record derived workspace trust at \(self.filePath): \(error.localizedDescription)")
            return nil
        }
    }

    /// The repository `directory` is a linked worktree of, when both say so:
    /// the folder's `.git` file names an entry in the repository, and that entry
    /// names this folder. A folder's own word is not enough. Reads files only.
    private static func linkedWorktreeParent(for directory: String) -> String? {
        let folder = URL(fileURLWithPath: BurinPlatformPaths.expandHome(in: directory), isDirectory: true)
        guard let named = line(in: folder.appendingPathComponent(".git")), named.hasPrefix("gitdir: ") else { return nil }
        let entry = URL(
            fileURLWithPath: String(named.dropFirst("gitdir: ".count)), relativeTo: folder
        ).standardizedFileURL.resolvingSymlinksInPath()
        let parts = entry.pathComponents
        guard parts.count > 4, parts.suffix(3).dropLast().elementsEqual([".git", "worktrees"]),
              let answer = line(in: entry.appendingPathComponent("gitdir")) else { return nil }
        let pointer = URL(
            fileURLWithPath: answer, relativeTo: URL(fileURLWithPath: entry.path, isDirectory: true)
        ).standardizedFileURL
        guard pointer.lastPathComponent == ".git",
              pointer.deletingLastPathComponent().resolvingSymlinksInPath().path
                == folder.standardizedFileURL.resolvingSymlinksInPath().path else { return nil }
        return normalizedProjectRoot(NSString.path(withComponents: Array(parts.dropLast(3))))
    }

    private static func line(in file: URL) -> String? {
        (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .newlines)
    }

    @discardableResult
    public func setTrustLevel(_ trustLevel: WorkspaceTrustLevel, forProjectRoot projectRoot: String) -> WorkspaceTrustRecord? {
        update(projectRoot: projectRoot, decision: trustLevel == .trusted ? .trust : .distrust)?.entry
    }

    @discardableResult
    public func forget(projectRoot: String) -> Bool {
        update(projectRoot: projectRoot, decision: .forget)?.removed == true
    }

    private func loadAll() -> WorkspaceTrustFile {
        let json = BurinHostCoreBindings.workspaceTrustRecords(ledgerPath: filePath)
        do {
            return try JSONDecoder().decode(WorkspaceTrustFile.self, from: Data(json.utf8))
        } catch {
            logger.error("Failed to decode workspace trust file at \(self.filePath); treating as empty")
            return WorkspaceTrustFile(entries: [])
        }
    }

    private func update(
        projectRoot: String,
        decision: BurinHostCoreBindings.TrustDecision
    ) -> WorkspaceTrustMutation? {
        do {
            let json = try BurinHostCoreBindings.recordWorkspaceTrust(
                ledgerPath: filePath,
                projectRoot: BurinPlatformPaths.expandHome(in: projectRoot),
                decision: decision,
                nowIso: isoNow()
            )
            return try JSONDecoder().decode(WorkspaceTrustMutation.self, from: Data(json.utf8))
        } catch {
            logger.error("Failed to write workspace trust file at \(self.filePath): \(error.localizedDescription)")
            return nil
        }
    }

    private func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

public struct FolderNotTrusted: LocalizedError, Equatable {
    public var errorDescription: String? { "Trust this folder to run its code." }
}
