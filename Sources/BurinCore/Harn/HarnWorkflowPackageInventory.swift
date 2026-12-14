//
//  HarnWorkflowPackageInventory.swift
//  BurinCore
//
//  Discovers reviewable Harn workflow artifacts in the project so the
//  host/TUI can list both portable workflow bundles and crystallization
//  candidate packages without each surface re-implementing the directory
//  walk. The discovery is filesystem-only and intentionally cheap so it
//  can run on every command invocation; deeper reads (manifest parsing,
//  preview, shadow replay) stay in the dedicated runners.
//

import Foundation

public enum HarnWorkflowPackageKind: String, Codable, Sendable, Equatable {
    /// Portable `*.bundle.json` workflow contract previewable via `harn workflow preview`.
    case bundle
    /// `harn.crystallization.candidate.bundle` directory previewable via the
    /// crystallization importer and shadow-replayable via `harn crystallize shadow`.
    case candidate
    /// Burin-side proposal directory wrapping a Harn workflow patch JSON.
    /// Reviewable via `harn workflow patch validate|preview` and
    /// `BurinWorkflowProposalDriver`.
    case proposal
}

public struct HarnWorkflowPackageEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let kind: HarnWorkflowPackageKind
    /// Absolute path to the bundle JSON file (kind == .bundle) or candidate
    /// directory (kind == .candidate).
    public let path: String
    public let displayName: String
    public let summary: String?
    /// Where the entry was discovered. Useful when the same bundle name
    /// appears under multiple search roots.
    public let sourceRoot: String

    public init(
        kind: HarnWorkflowPackageKind,
        path: String,
        displayName: String,
        summary: String?,
        sourceRoot: String
    ) {
        self.kind = kind
        self.path = path
        self.displayName = displayName
        self.summary = summary
        self.sourceRoot = sourceRoot
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case kind, path, displayName, summary, sourceRoot }
}

public enum HarnWorkflowPackageInventory {

    /// Default discovery roots, relative to the project root.
    public static let defaultBundleRoots: [String] = [
        ".burin/workflows",
        ".burin/workflow-bundles"
    ]

    public static let defaultCandidateRoot: String = ".burin/crystallization"

    /// Discover all workflow-related packages under `projectRoot`. Honours
    /// `extraBundleRoots` (project-relative or absolute) so callers can
    /// surface ad-hoc fixture trees without rewriting the discovery logic.
    public static func discover(
        projectRoot: String,
        extraBundleRoots: [String] = [],
        fileManager: FileManager = .default
    ) -> [HarnWorkflowPackageEntry] {
        var entries: [HarnWorkflowPackageEntry] = []

        let bundleRoots = (defaultBundleRoots + extraBundleRoots).map {
            resolve(path: $0, relativeTo: projectRoot)
        }
        var seenBundlePaths: Set<String> = []
        for root in bundleRoots {
            for entry in discoverBundles(under: root, fileManager: fileManager)
                where seenBundlePaths.insert(entry.path).inserted {
                entries.append(entry)
            }
        }

        let candidateRoot = resolve(path: defaultCandidateRoot, relativeTo: projectRoot)
        for entry in discoverCandidates(under: candidateRoot, fileManager: fileManager) {
            entries.append(entry)
        }

        for proposalDirectory in BurinWorkflowProposalImporter.discover(
            projectRoot: projectRoot,
            fileManager: fileManager
        ) {
            if let entry = proposalEntry(directory: proposalDirectory, fileManager: fileManager) {
                entries.append(entry)
            }
        }

        return entries.sorted { lhs, rhs in
            if lhs.kind == rhs.kind {
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            return lhs.kind.rawValue < rhs.kind.rawValue
        }
    }

    private static func proposalEntry(
        directory: String,
        fileManager: FileManager
    ) -> HarnWorkflowPackageEntry? {
        let manifestPath = (directory as NSString).appendingPathComponent(
            BurinWorkflowProposalManifest.manifestFile
        )
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
              let manifest = try? JSONDecoder().decode(BurinWorkflowProposalManifest.self, from: data)
        else {
            return nil
        }
        var summaryParts = ["proposal \(manifest.id)"]
        if !manifest.baseBundlePath.isEmpty {
            summaryParts.append("bundle \(manifest.baseBundlePath)")
        }
        if let summary = manifest.summary, !summary.isEmpty {
            summaryParts.append(summary)
        }
        let parentDirectory = URL(fileURLWithPath: directory).deletingLastPathComponent().path
        return HarnWorkflowPackageEntry(
            kind: .proposal,
            path: (directory as NSString).standardizingPath,
            displayName: manifest.title.isEmpty ? manifest.id : manifest.title,
            summary: summaryParts.metadataJoined(),
            sourceRoot: parentDirectory
        )
    }

    private static func discoverBundles(
        under root: String,
        fileManager: FileManager
    ) -> [HarnWorkflowPackageEntry] {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        guard let enumerator = fileManager.enumerator(
            at: URL(fileURLWithPath: root, isDirectory: true),
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var hits: [HarnWorkflowPackageEntry] = []
        for case let url as URL in enumerator {
            guard url.path.hasSuffix(".bundle.json") else { continue }
            // Bundles persisted by `workflow patch apply` live under the
            // proposal directory's `applied/` subdir. They're receipts,
            // not standalone bundles — the proposal entry already
            // surfaces them, so skip to avoid double-listing.
            if url.path.contains("/proposals/") { continue }
            let summary = bundleSummary(at: url.path)
            hits.append(
                HarnWorkflowPackageEntry(
                    kind: .bundle,
                    path: url.standardizedFileURL.path,
                    displayName: bundleDisplayName(url: url, summary: summary),
                    summary: summary?.summaryText,
                    sourceRoot: root
                )
            )
        }
        return hits
    }

    private static func discoverCandidates(
        under root: String,
        fileManager: FileManager
    ) -> [HarnWorkflowPackageEntry] {
        let directories = CrystallizationBundleImporter.discoverBundles(
            under: root,
            fileManager: fileManager
        )
        return directories.map { directory in
            let summary = candidateSummary(at: directory)
            return HarnWorkflowPackageEntry(
                kind: .candidate,
                path: directory,
                displayName: summary?.displayName ?? URL(fileURLWithPath: directory).lastPathComponent,
                summary: summary?.summaryText,
                sourceRoot: root
            )
        }
    }

    // MARK: - Lightweight manifest peeks
    //
    // These intentionally only decode the handful of fields needed to
    // render a list. Full manifest parsing happens lazily in the inspect
    // path so a workspace with hundreds of bundles doesn't pay the cost
    // of decoding every node graph just to render `workflow list`.

    private struct BundleSummary {
        let bundleId: String?
        let bundleVersion: String?
        let workflowId: String?

        var summaryText: String? {
            var parts: [String] = []
            if let workflowId, !workflowId.isEmpty {
                parts.append("workflow \(workflowId)")
            }
            if let bundleId, let bundleVersion, !bundleId.isEmpty, !bundleVersion.isEmpty {
                parts.append("bundle \(bundleId) v\(bundleVersion)")
            } else if let bundleId, !bundleId.isEmpty {
                parts.append("bundle \(bundleId)")
            }
            return parts.isEmpty ? nil : parts.metadataJoined()
        }
    }

    private struct CandidateSummary {
        let displayName: String
        let candidateId: String
        let title: String
        let riskLevel: String
        let kind: String
        let confidence: Double
        let shadowPass: Bool
        let isCompositionDerived: Bool

        var summaryText: String {
            var parts = ["kind \(kind)", "risk \(riskLevel)"]
            parts.append(String(format: "confidence %.2f", confidence))
            parts.append(shadowPass ? "shadow pass" : "shadow fail")
            if isCompositionDerived {
                parts.append("origin composition_run")
            }
            parts.append("id \(candidateId)")
            return parts.metadataJoined()
        }
    }

    private static func bundleSummary(at path: String) -> BundleSummary? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return BundleSummary(
            bundleId: object["id"] as? String,
            bundleVersion: object["version"] as? String,
            workflowId: (object["workflow"] as? [String: Any])?["id"] as? String
        )
    }

    private static func bundleDisplayName(url: URL, summary: BundleSummary?) -> String {
        if let id = summary?.bundleId, !id.isEmpty {
            return id
        }
        let last = url.lastPathComponent
        return last.hasSuffix(".bundle.json")
            ? String(last.dropLast(".bundle.json".count))
            : last
    }

    private static func candidateSummary(at directory: String) -> CandidateSummary? {
        let manifestPath = (directory as NSString).appendingPathComponent(CrystallizationBundle.manifestFile)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)) else { return nil }
        guard let manifest = try? JSONDecoder().decode(CrystallizationBundleManifest.self, from: data) else {
            return nil
        }
        let display = manifest.title.isEmpty ? manifest.workflow.name : manifest.title
        let displayName = display.isEmpty
            ? URL(fileURLWithPath: directory).lastPathComponent
            : display
        return CandidateSummary(
            displayName: displayName,
            candidateId: manifest.candidateId,
            title: manifest.title,
            riskLevel: manifest.riskLevel,
            kind: manifest.kind.rawValue,
            confidence: manifest.confidence,
            shadowPass: manifest.shadow.pass,
            isCompositionDerived: CrystallizationCompositionOrigin.isCompositionDerived(manifest: manifest)
        )
    }

    private static func resolve(path: String, relativeTo projectRoot: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return (expanded as NSString).standardizingPath
        }
        let joined = (projectRoot as NSString).appendingPathComponent(expanded)
        return (joined as NSString).standardizingPath
    }
}
