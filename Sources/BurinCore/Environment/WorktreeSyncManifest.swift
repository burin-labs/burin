//
//  WorktreeSyncManifest.swift
//  BurinCore
//
//  User-editable worktree sync plan for project state that should be seeded
//  into linked worktrees.
//

import Foundation
import TOMLDecoder

public struct WorktreeSyncManifest: Codable, Equatable, Sendable {
    public static let fileName = ".worktreesync.toml"
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var enabled: Bool
    public var paths: [WorktreeSyncPath]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        enabled: Bool = true,
        paths: [WorktreeSyncPath]
    ) {
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.paths = paths
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case schemaVersion, enabled, paths }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        paths = try container.decodeIfPresent([WorktreeSyncPath].self, forKey: .paths) ?? []
    }
}

public struct WorktreeSyncPath: Codable, Equatable, Identifiable, Sendable {
    public var id: String { path }

    public var path: String
    public var label: String?
    public var enabled: Bool
    public var strategy: WorktreeSyncStrategy
    public var macos: WorktreeSyncStrategy?
    public var linux: WorktreeSyncStrategy?
    public var windows: WorktreeSyncStrategy?
    public var deleteExtraneous: Bool
    public var reason: String?

    public init(
        path: String,
        label: String? = nil,
        enabled: Bool = true,
        strategy: WorktreeSyncStrategy = .copy,
        macos: WorktreeSyncStrategy? = nil,
        linux: WorktreeSyncStrategy? = nil,
        windows: WorktreeSyncStrategy? = nil,
        deleteExtraneous: Bool = false,
        reason: String? = nil
    ) {
        self.path = path
        self.label = label
        self.enabled = enabled
        self.strategy = strategy
        self.macos = macos
        self.linux = linux
        self.windows = windows
        self.deleteExtraneous = deleteExtraneous
        self.reason = reason
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case path, label, enabled, strategy, macos, linux, windows, deleteExtraneous, reason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        strategy = try container.decodeIfPresent(WorktreeSyncStrategy.self, forKey: .strategy) ?? .copy
        macos = try container.decodeIfPresent(WorktreeSyncStrategy.self, forKey: .macos)
        linux = try container.decodeIfPresent(WorktreeSyncStrategy.self, forKey: .linux)
        windows = try container.decodeIfPresent(WorktreeSyncStrategy.self, forKey: .windows)
        deleteExtraneous = try container.decodeIfPresent(Bool.self, forKey: .deleteExtraneous) ?? false
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }
}

public enum WorktreeSyncStrategy: String, Codable, Equatable, Sendable {
    case copy
    case auto
    case clone
    case rsync
    case skip
    case installFromLockfile = "install_from_lockfile"
    case isolatePerWorktree = "isolate_per_worktree"
}

public struct WorktreeSyncManifestDoctorReport: Codable, Equatable, Sendable {
    public var manifestPath: String
    public var manifestExists: Bool
    public var source: String
    public var valid: Bool
    public var schemaVersion: Int?
    public var enabled: Bool
    public var totalPaths: Int
    public var enabledPaths: Int
    public var skippedPaths: Int
    public var issues: [String]

    public init(
        manifestPath: String,
        manifestExists: Bool,
        source: String,
        schemaVersion: Int?,
        enabled: Bool,
        totalPaths: Int,
        enabledPaths: Int,
        skippedPaths: Int,
        issues: [String] = []
    ) {
        self.manifestPath = manifestPath
        self.manifestExists = manifestExists
        self.source = source
        self.valid = issues.isEmpty
        self.schemaVersion = schemaVersion
        self.enabled = enabled
        self.totalPaths = totalPaths
        self.enabledPaths = enabledPaths
        self.skippedPaths = skippedPaths
        self.issues = issues
    }
}

public struct WorktreeSyncManifestDoctorInspection: Equatable, Sendable {
    public var manifest: WorktreeSyncManifest
    public var report: WorktreeSyncManifestDoctorReport
    public var usingDefaultFallback: Bool

    public init(
        manifest: WorktreeSyncManifest,
        report: WorktreeSyncManifestDoctorReport,
        usingDefaultFallback: Bool
    ) {
        self.manifest = manifest
        self.report = report
        self.usingDefaultFallback = usingDefaultFallback
    }
}

public enum WorktreeSyncManifestDoctor {
    public static let savedManifestSource = ".worktreesync.toml"
    public static let defaultManifestSource = "detected project state"

    public static func inspect(
        projectRoot: String,
        fileManager: FileManager = .default
    ) -> WorktreeSyncManifestDoctorInspection {
        let path = WorktreeSyncManifestStore.path(projectRoot: projectRoot)
        if fileManager.fileExists(atPath: path) {
            do {
                let manifest = try WorktreeSyncManifestStore.load(
                    projectRoot: projectRoot,
                    fileManager: fileManager
                )
                return WorktreeSyncManifestDoctorInspection(
                    manifest: manifest,
                    report: report(
                        manifest: manifest,
                        projectRoot: projectRoot,
                        source: savedManifestSource,
                        manifestExists: true
                    ),
                    usingDefaultFallback: false
                )
            } catch {
                let fallback = WorktreeSyncManifestStore.defaultManifest(
                    projectRoot: projectRoot,
                    fileManager: fileManager
                )
                return WorktreeSyncManifestDoctorInspection(
                    manifest: fallback,
                    report: WorktreeSyncManifestDoctorReport(
                        manifestPath: path,
                        manifestExists: true,
                        source: savedManifestSource,
                        schemaVersion: nil,
                        enabled: false,
                        totalPaths: 0,
                        enabledPaths: 0,
                        skippedPaths: 0,
                        issues: ["failed to load \(path): \(error.localizedDescription)"]
                    ),
                    usingDefaultFallback: true
                )
            }
        }

        let manifest = WorktreeSyncManifestStore.defaultManifest(
            projectRoot: projectRoot,
            fileManager: fileManager
        )
        return WorktreeSyncManifestDoctorInspection(
            manifest: manifest,
            report: report(
                manifest: manifest,
                projectRoot: projectRoot,
                source: defaultManifestSource,
                manifestExists: false
            ),
            usingDefaultFallback: false
        )
    }

    public static func report(
        manifest: WorktreeSyncManifest,
        projectRoot: String,
        source: String,
        manifestExists: Bool
    ) -> WorktreeSyncManifestDoctorReport {
        let issues = validate(manifest)
        return WorktreeSyncManifestDoctorReport(
            manifestPath: WorktreeSyncManifestStore.path(projectRoot: projectRoot),
            manifestExists: manifestExists,
            source: source,
            schemaVersion: manifest.schemaVersion,
            enabled: manifest.enabled,
            totalPaths: manifest.paths.count,
            enabledPaths: manifest.paths.filter(\.enabled).count,
            skippedPaths: manifest.paths.filter { !$0.enabled || $0.strategy == .skip }.count,
            issues: issues
        )
    }

    public static func validate(_ manifest: WorktreeSyncManifest) -> [String] {
        var issues: [String] = []
        if manifest.schemaVersion != WorktreeSyncManifest.currentSchemaVersion {
            issues.append(
                "schema_version must be \(WorktreeSyncManifest.currentSchemaVersion), got \(manifest.schemaVersion)."
            )
        }

        var seenPaths: Set<String> = []
        for (index, path) in manifest.paths.enumerated() {
            let key = "paths[\(index)]"
            let trimmedPath = path.path.trimmingCharacters(in: .whitespacesAndNewlines)
            if !WorktreeSyncManifestStore.isSafeRelativePath(trimmedPath) {
                issues.append("\(key).path must be a safe relative path.")
            }
            if !seenPaths.insert(trimmedPath).inserted {
                issues.append("\(key).path duplicates another sync path.")
            }
            if let label = path.label, label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("\(key).label must not be empty when present.")
            }
            if let reason = path.reason, reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("\(key).reason must not be empty when present.")
            }
        }
        return issues
    }
}

public enum WorktreeSyncManifestStore {
    /// Gitignored workspace caches that, when present in the main checkout, are
    /// surfaced as detected sync/cleanup candidates. Shared so the sync manifest
    /// and the worktree lifecycle plan never drift on which caches they know.
    public static let knownWorkspaceCacheRelativePaths = [
        "node_modules", "Pods", "target", ".build", ".venv"
    ]

    public static func path(projectRoot: String) -> String {
        (projectRoot as NSString).appendingPathComponent(WorktreeSyncManifest.fileName)
    }

    public static func isSafeRelativePath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return false }
        return trimmed.split(separator: "/").allSatisfy { component in
            component != "." && component != ".."
        }
    }

    public static func loadOrCreateDefault(
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws -> WorktreeSyncManifest {
        let manifestPath = path(projectRoot: projectRoot)
        if fileManager.fileExists(atPath: manifestPath) {
            return try load(projectRoot: projectRoot, fileManager: fileManager)
        }

        let manifest = defaultManifest(projectRoot: projectRoot, fileManager: fileManager)
        try write(manifest, projectRoot: projectRoot, fileManager: fileManager)
        return manifest
    }

    public static func load(
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws -> WorktreeSyncManifest {
        let manifestPath = path(projectRoot: projectRoot)
        guard let data = fileManager.contents(atPath: manifestPath) else {
            throw CocoaError(
                .fileReadNoSuchFile,
                userInfo: [NSFilePathErrorKey: manifestPath]
            )
        }
        return try TOMLDecoder().decode(WorktreeSyncManifest.self, from: data)
    }

    public static func write(
        _ manifest: WorktreeSyncManifest,
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws {
        let manifestPath = path(projectRoot: projectRoot)
        let parent = (manifestPath as NSString).deletingLastPathComponent
        if !fileManager.fileExists(atPath: parent) {
            try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        try serialize(manifest).write(
            to: URL(fileURLWithPath: manifestPath),
            atomically: true,
            encoding: .utf8
        )
    }

    public static func defaultManifest(
        projectRoot: String,
        fileManager: FileManager = .default
    ) -> WorktreeSyncManifest {
        let profile = (try? RepoEnvironmentProfile.load(projectRoot: projectRoot, fileManager: fileManager))
            ?? EnvironmentPipeline.deriveProfile(projectRoot: projectRoot)
            ?? RepoEnvironmentProfile()
        var paths = durableStatePaths()

        appendUnique(profile.artifactPolicies.map(path(from:)), to: &paths)
        if let mcpPolicy = profile.mcpConfigPolicy {
            appendUnique([path(from: mcpPolicy)], to: &paths)
        }
        appendUnique(detectedCachePaths(projectRoot: projectRoot, fileManager: fileManager), to: &paths)

        return WorktreeSyncManifest(paths: paths)
    }

    private static func durableStatePaths() -> [WorktreeSyncPath] {
        [
            WorktreeSyncPath(path: ".burin/settings.json", label: "settings"),
            WorktreeSyncPath(path: ".burin/mcp.json", label: "MCP config"),
            WorktreeSyncPath(path: ".burin/environment-profile.json", label: "environment profile"),
            WorktreeSyncPath(path: ".burin/worktree-lifecycle.toml", label: "worktree lifecycle"),
            WorktreeSyncPath(path: ".burin/lessons.md", label: "lessons"),
            WorktreeSyncPath(path: ".burin/onboarding", label: "onboarding"),
            WorktreeSyncPath(path: ".burin/commands", label: "commands"),
            WorktreeSyncPath(path: ".burin/index", label: "index"),
            WorktreeSyncPath(path: ".burin/fingerprint.md", label: "fingerprint"),
            WorktreeSyncPath(path: ".burin/context-digests", label: "context digests"),
            WorktreeSyncPath(path: ".burin/templates", label: "templates"),
            WorktreeSyncPath(path: ".harn/metadata", label: "Harn metadata")
        ]
    }

    private static func path(from policy: RepoArtifactPolicy) -> WorktreeSyncPath {
        switch policy.strategy {
        case .syncFromMain:
            return WorktreeSyncPath(path: policy.path, label: policy.path, reason: policy.reason)
        case .linkOrInstallFromLockfile:
            return WorktreeSyncPath(
                path: policy.path,
                label: policy.path,
                enabled: false,
                strategy: .installFromLockfile,
                macos: .clone,
                linux: .rsync,
                windows: .rsync,
                deleteExtraneous: true,
                reason: policy.reason
            )
        case .exclude:
            return WorktreeSyncPath(
                path: policy.path,
                label: policy.path,
                enabled: false,
                strategy: .skip,
                reason: policy.reason
            )
        case .isolatePerWorktree:
            return WorktreeSyncPath(
                path: policy.path,
                label: policy.path,
                enabled: false,
                strategy: .isolatePerWorktree,
                reason: policy.reason
            )
        }
    }

    private static func detectedCachePaths(
        projectRoot: String,
        fileManager: FileManager
    ) -> [WorktreeSyncPath] {
        knownWorkspaceCacheRelativePaths.compactMap { relativePath in
            let absolutePath = (projectRoot as NSString).appendingPathComponent(relativePath)
            guard fileManager.fileExists(atPath: absolutePath) else { return nil }
            return WorktreeSyncPath(
                path: relativePath,
                label: relativePath,
                enabled: false,
                strategy: .skip,
                macos: .clone,
                linux: .rsync,
                windows: .rsync,
                deleteExtraneous: true,
                reason: "Existing gitignored workspace cache detected in the main checkout."
            )
        }
    }

    private static func appendUnique(_ candidates: [WorktreeSyncPath], to paths: inout [WorktreeSyncPath]) {
        for candidate in candidates where isSafeRelativePath(candidate.path) {
            guard !paths.contains(where: { $0.path == candidate.path }) else { continue }
            paths.append(candidate)
        }
    }

    private static func serialize(_ manifest: WorktreeSyncManifest) -> String {
        var lines = [
            "# Burin worktree sync plan. Edit this file to choose which project state",
            "# can be seeded into linked worktrees.",
            "schema_version = \(manifest.schemaVersion)",
            "enabled = \(manifest.enabled ? "true" : "false")",
            ""
        ]
        for path in manifest.paths {
            lines.append("[[paths]]")
            lines.append("path = \(tomlString(path.path))")
            if let label = path.label {
                lines.append("label = \(tomlString(label))")
            }
            lines.append("enabled = \(path.enabled ? "true" : "false")")
            lines.append("strategy = \(tomlString(path.strategy.rawValue))")
            if let macos = path.macos {
                lines.append("macos = \(tomlString(macos.rawValue))")
            }
            if let linux = path.linux {
                lines.append("linux = \(tomlString(linux.rawValue))")
            }
            if let windows = path.windows {
                lines.append("windows = \(tomlString(windows.rawValue))")
            }
            lines.append("delete_extraneous = \(path.deleteExtraneous ? "true" : "false")")
            if let reason = path.reason {
                lines.append("reason = \(tomlString(reason))")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func tomlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
