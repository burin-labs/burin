//
//  PersonaCatalog.swift
//  BurinCore
//
//  Loads PersonaManifests from the local sources the manager UI surfaces:
//  - Harn persona packages discovered via `harn persona list/inspect --json`
//  - Repo-local manifests in <projectRoot>/.burin/personas/*.json
//  - Workspace-local manifests in ~/.burin/personas/*.json
//
//  When the same id appears in multiple sources, repo-local wins over
//  workspace-local, which wins over package — the closer the source is to the
//  project, the more authoritative.
//

import Foundation

public struct PersonaCatalogSnapshot: Sendable, Equatable {
    public let personas: [PersonaManifest]

    public init(personas: [PersonaManifest]) {
        self.personas = personas
    }

    public func bySource(_ source: PersonaSource) -> [PersonaManifest] {
        personas.filter { $0.source == source }
    }
}

public final class PersonaCatalog: @unchecked Sendable {
    private let projectRoot: () -> String?
    private let workspaceRoot: () -> String
    private let packageLoader: PersonaPackageLoading
    private let fileManager: FileManager
    private let logger = BurinLogger(subsystem: "BurinCore", category: "PersonaCatalog")

    public init(
        projectRoot: @escaping () -> String?,
        workspaceRoot: @escaping () -> String = { BurinPlatformPaths.burinDirectory },
        packageLoader: PersonaPackageLoading = HarnPersonaCatalogLoader(),
        fileManager: FileManager = .default
    ) {
        self.projectRoot = projectRoot
        self.workspaceRoot = workspaceRoot
        self.packageLoader = packageLoader
        self.fileManager = fileManager
    }

    public func loadLocalSnapshot(workspaceTrust: WorkspaceTrustLevel? = nil) -> PersonaCatalogSnapshot {
        let merged = mergeSources([
            loadFromPackage(workspaceTrust: workspaceTrust),
            loadFromWorkspace(),
            loadFromRepo(workspaceTrust: workspaceTrust)
        ])
        return PersonaCatalogSnapshot(personas: merged)
    }

    // MARK: - Sources

    public func loadFromPackage(workspaceTrust: WorkspaceTrustLevel? = nil) -> [PersonaManifest] {
        let root = trustedProjectRoot(workspaceTrust: workspaceTrust)
        return packageLoader.loadPackagePersonas(projectRoot: root)
    }

    public func loadFromRepo(workspaceTrust: WorkspaceTrustLevel? = nil) -> [PersonaManifest] {
        guard let root = trustedProjectRoot(workspaceTrust: workspaceTrust), !root.isEmpty else { return [] }
        let url = URL(fileURLWithPath: root).appendingPathComponent(".burin/personas")
        return loadDirectory(url, source: .repo)
    }

    public func loadFromWorkspace() -> [PersonaManifest] {
        let url = URL(fileURLWithPath: workspaceRoot()).appendingPathComponent("personas")
        return loadDirectory(url, source: .workspace)
    }

    private func trustedProjectRoot(workspaceTrust: WorkspaceTrustLevel?) -> String? {
        guard let root = projectRoot(), !root.isEmpty else { return nil }
        let trustLevel = WorkspaceTrustStore.effectiveTrustLevel(projectRoot: root, explicitTrust: workspaceTrust)
        return trustLevel.allowsProjectCapabilities ? root : nil
    }

    // MARK: - Helpers

    private func loadDirectory(_ url: URL, source: PersonaSource) -> [PersonaManifest] {
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        guard let contents = try? fileManager.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil
        ) else { return [] }

        var loaded: [PersonaManifest] = []
        for fileURL in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard fileURL.pathExtension.lowercased() == "json" else { continue }
            do {
                let data = try Data(contentsOf: fileURL)
                var manifest = try Self.decoder.decode(PersonaManifest.self, from: data)
                manifest.source = source
                loaded.append(manifest)
            } catch {
                logger.warning("Failed to decode persona manifest at \(fileURL.path): \(String(describing: error))")
            }
        }
        return loaded
    }

    /// Later sources override earlier ones for the same id. We pass the
    /// least-authoritative source first so repo-local wins overall.
    private func mergeSources(_ groups: [[PersonaManifest]]) -> [PersonaManifest] {
        var byId: [String: PersonaManifest] = [:]
        var order: [String] = []
        for group in groups {
            for manifest in group {
                if byId[manifest.id] == nil {
                    order.append(manifest.id)
                }
                byId[manifest.id] = manifest
            }
        }
        return order.compactMap { byId[$0] }
    }

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        return d
    }()

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
}
