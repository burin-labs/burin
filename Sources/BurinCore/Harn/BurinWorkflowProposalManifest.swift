//
//  BurinWorkflowProposalManifest.swift
//  BurinCore
//
//  A Burin-side wrapper around a Harn workflow patch artifact. The
//  manifest itself is host metadata (who proposed it, when, why,
//  pointers to bundle/patch/parent-ceiling files); the actual bundle
//  patch is plain Harn-owned JSON consumed verbatim by
//  `harn workflow patch ...`. This split keeps Harn the source of
//  truth for the patch contract while letting Burin track local
//  review state without polluting the patch JSON.
//
//  On-disk layout (under `<projectRoot>/.burin/workflows/proposals/`):
//
//    <proposal-id>/
//      proposal.json         <- this manifest
//      patch.json            <- Harn workflow patch
//      parent-ceiling.json   <- optional CapabilityPolicy (passed to
//                               `harn workflow patch validate
//                                --parent-ceiling`)
//      applied/<timestamp>.json  <- receipt persisted by `apply`
//      rejected/<timestamp>.json <- receipt persisted by `reject`
//

import Foundation

public struct BurinWorkflowProposalManifest: Codable, Sendable, Equatable, Identifiable {
    public static let schemaVersion: Int = 1
    public static let manifestFile: String = "proposal.json"
    public static let patchFile: String = "patch.json"
    public static let parentCeilingFile: String = "parent-ceiling.json"
    public static let appliedDir: String = "applied"
    public static let rejectedDir: String = "rejected"

    public let schemaVersion: Int
    public let id: String
    public let title: String
    public let summary: String?
    /// Path to the base bundle the patch targets. Project-relative or
    /// absolute. Resolved against the project root by callers.
    public let baseBundlePath: String
    /// Path to the patch JSON. Defaults to `patch.json` next to the
    /// manifest; may be absolute when the patch lives outside the
    /// proposal directory.
    public let patchPath: String
    /// Optional path to a `CapabilityPolicy` JSON blob acting as the
    /// parent ceiling for the patch validation. Hosts can omit this
    /// when the bundle's own `capability_policy` is the only ceiling.
    public let parentCeilingPath: String?
    /// Suggested commands to run after applying the patch (e.g.
    /// `make test`, `harn workflow run`). Free-form strings — the
    /// host UI surfaces them but does not auto-execute.
    public let verificationCommands: [String]
    public let author: BurinWorkflowProposalAuthor?
    public let createdAt: String?

    public init(
        id: String,
        title: String,
        summary: String?,
        baseBundlePath: String,
        patchPath: String = BurinWorkflowProposalManifest.patchFile,
        parentCeilingPath: String? = nil,
        verificationCommands: [String] = [],
        author: BurinWorkflowProposalAuthor? = nil,
        createdAt: String? = nil
    ) {
        self.schemaVersion = Self.schemaVersion
        self.id = id
        self.title = title
        self.summary = summary
        self.baseBundlePath = baseBundlePath
        self.patchPath = patchPath
        self.parentCeilingPath = parentCeilingPath
        self.verificationCommands = verificationCommands
        self.author = author
        self.createdAt = createdAt
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, id, title, summary, baseBundlePath, patchPath, parentCeilingPath,
            verificationCommands, author, createdAt
    }
}

public struct BurinWorkflowProposalAuthor: Codable, Sendable, Equatable {
    public let agent: String?
    public let sessionId: String?
    public let model: String?

    public init(agent: String?, sessionId: String?, model: String?) {
        self.agent = agent
        self.sessionId = sessionId
        self.model = model
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case agent, sessionId, model }
}

/// Parsed proposal directory: manifest plus resolved absolute paths
/// for the bundle/patch/parent-ceiling files. Convenience for callers
/// that need to drive the patch CLI from the manifest.
public struct BurinWorkflowProposalRecord: Sendable, Equatable {
    public let directory: String
    public let manifest: BurinWorkflowProposalManifest
    public let resolvedBundlePath: String
    public let resolvedPatchPath: String
    public let resolvedParentCeilingPath: String?

    public init(
        directory: String,
        manifest: BurinWorkflowProposalManifest,
        resolvedBundlePath: String,
        resolvedPatchPath: String,
        resolvedParentCeilingPath: String?
    ) {
        self.directory = directory
        self.manifest = manifest
        self.resolvedBundlePath = resolvedBundlePath
        self.resolvedPatchPath = resolvedPatchPath
        self.resolvedParentCeilingPath = resolvedParentCeilingPath
    }
}

public enum BurinWorkflowProposalImporter {
    public enum ImportError: Error, Equatable, LocalizedError {
        case manifestMissing(String)
        case manifestUnreadable(String, String)
        case bundleMissing(String)
        case patchMissing(String)

        public var errorDescription: String? {
            switch self {
            case let .manifestMissing(directory):
                return "Proposal manifest missing at \(directory)/\(BurinWorkflowProposalManifest.manifestFile)"
            case let .manifestUnreadable(directory, message):
                return "Failed to decode \(directory)/\(BurinWorkflowProposalManifest.manifestFile): \(message)"
            case let .bundleMissing(path):
                return "Proposal references missing bundle at \(path)"
            case let .patchMissing(path):
                return "Proposal references missing patch at \(path)"
            }
        }
    }

    /// Read a proposal directory and resolve all referenced paths.
    /// Throws if the manifest is missing/unreadable or if the bundle
    /// or patch files referenced by the manifest do not exist on disk.
    public static func read(
        directory: String,
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws -> BurinWorkflowProposalRecord {
        let absoluteDirectory = resolveAbsolutePath(directory, relativeTo: projectRoot)
        let manifestPath = (absoluteDirectory as NSString).appendingPathComponent(
            BurinWorkflowProposalManifest.manifestFile
        )
        guard fileManager.fileExists(atPath: manifestPath) else {
            throw ImportError.manifestMissing(absoluteDirectory)
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        } catch {
            throw ImportError.manifestUnreadable(absoluteDirectory, error.localizedDescription)
        }
        let manifest: BurinWorkflowProposalManifest
        do {
            manifest = try JSONDecoder().decode(BurinWorkflowProposalManifest.self, from: data)
        } catch {
            throw ImportError.manifestUnreadable(absoluteDirectory, error.localizedDescription)
        }

        let bundlePath = resolveAbsolutePath(manifest.baseBundlePath, relativeTo: absoluteDirectory)
        guard fileManager.fileExists(atPath: bundlePath) else {
            throw ImportError.bundleMissing(bundlePath)
        }
        let patchPath = resolveAbsolutePath(manifest.patchPath, relativeTo: absoluteDirectory)
        guard fileManager.fileExists(atPath: patchPath) else {
            throw ImportError.patchMissing(patchPath)
        }
        let parentCeilingPath = manifest.parentCeilingPath.map {
            resolveAbsolutePath($0, relativeTo: absoluteDirectory)
        }

        return BurinWorkflowProposalRecord(
            directory: absoluteDirectory,
            manifest: manifest,
            resolvedBundlePath: bundlePath,
            resolvedPatchPath: patchPath,
            resolvedParentCeilingPath: parentCeilingPath
        )
    }

    /// Walk `<projectRoot>/.burin/workflows/proposals/` (and any extra
    /// roots) and return manifest paths for every directory containing
    /// `proposal.json`. Cheap filesystem scan, no decoding.
    public static func discover(
        projectRoot: String,
        extraRoots: [String] = [],
        fileManager: FileManager = .default
    ) -> [String] {
        let roots = (Self.defaultProposalRoots + extraRoots).map {
            resolveAbsolutePath($0, relativeTo: projectRoot)
        }
        var hits: [String] = []
        var seen: Set<String> = []
        for root in roots {
            for directory in scanProposalDirectories(under: root, fileManager: fileManager)
                where seen.insert(directory).inserted {
                hits.append(directory)
            }
        }
        return hits.sorted { lhs, rhs in
            URL(fileURLWithPath: lhs).lastPathComponent
                .localizedStandardCompare(URL(fileURLWithPath: rhs).lastPathComponent)
                == .orderedAscending
        }
    }

    public static let defaultProposalRoots: [String] = [
        ".burin/workflows/proposals"
    ]

    private static func scanProposalDirectories(
        under root: String,
        fileManager: FileManager
    ) -> [String] {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        guard let entries = try? fileManager.contentsOfDirectory(atPath: root) else {
            return []
        }
        var directories: [String] = []
        for entry in entries {
            let path = (root as NSString).appendingPathComponent(entry)
            var entryIsDir: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &entryIsDir),
                  entryIsDir.boolValue else { continue }
            let manifestPath = (path as NSString).appendingPathComponent(
                BurinWorkflowProposalManifest.manifestFile
            )
            if fileManager.fileExists(atPath: manifestPath) {
                directories.append((path as NSString).standardizingPath)
            }
        }
        return directories
    }

    private static func resolveAbsolutePath(_ path: String, relativeTo base: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return (expanded as NSString).standardizingPath
        }
        let joined = (base as NSString).appendingPathComponent(expanded)
        return (joined as NSString).standardizingPath
    }
}
