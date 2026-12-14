//
//  ExtensionStore.swift
//  burin
//
//  Cross-platform model + on-disk store for installed extensions. An installed
//  extension lives under `~/.burin/extensions/<id>/`:
//    - `manifest.json` — the signed bundle's `metadata` object
//      (`{ "extension": {...}, "contributes": [...] }`), cached at install time
//      from the harn workflow-preview so launch does not shell out per pack.
//    - bundle assets (the unpacked `.harnpack`) used as the web `bundleRoot`.
//  Enabled-state + project recommendations live in `~/.burin/extensions.json`.
//
//  This type is UI-free and cross-platform; the Combine-backed observable
//  `ExtensionRegistry` (macOS) wraps it for SwiftUI.
//

import Foundation

// MARK: - Installed extension model

public struct InstalledExtension: Sendable, Identifiable, Equatable {
    /// Pack id — also the `extension_id` used for permission scoping.
    public let id: String
    public let identity: ExtensionIdentity?
    public let contributions: [Contribution]
    /// Absolute path to the unpacked pack directory (the web `bundleRoot`).
    public let basePath: String
    /// Trusted first-party publisher key vs third-party (drives the install
    /// warning-triangle treatment). Resolved against the trust registry.
    public let isFirstParty: Bool
    public var isEnabled: Bool

    public init(
        id: String,
        identity: ExtensionIdentity?,
        contributions: [Contribution],
        basePath: String,
        isFirstParty: Bool,
        isEnabled: Bool
    ) {
        self.id = id
        self.identity = identity
        self.contributions = contributions
        self.basePath = basePath
        self.isFirstParty = isFirstParty
        self.isEnabled = isEnabled
    }

    /// Display name, preferring publisher identity then id.
    public var displayName: String { identity?.name ?? id }

    /// Contributions of a given kind (only when enabled).
    public func contributions(ofKind kind: String) -> [Contribution] {
        guard isEnabled else { return [] }
        return contributions.filter { $0.kind == kind }
    }
}

// MARK: - extensions.json (enabled-state + recommendations)

/// `~/.burin/extensions.json` — account-syncable enabled-state plus the
/// checked-in project recommendation surface mirrors. The `recommendations`
/// here are the resolved/affirmed set; the *checked-in* source of truth is
/// `<project>/.burin/extensions.json` (VS Code analog).
public struct ExtensionsState: Codable, Sendable, Equatable {
    /// Ids the user has explicitly disabled. Absent = enabled by default.
    public var disabled: [String]
    /// Recommended extension ids for the active project (advisory).
    public var recommendations: [String]
    /// Recommendation ids the user dismissed ("don't suggest again").
    public var unwantedRecommendations: [String]

    public init(
        disabled: [String] = [],
        recommendations: [String] = [],
        unwantedRecommendations: [String] = []
    ) {
        self.disabled = disabled
        self.recommendations = recommendations
        self.unwantedRecommendations = unwantedRecommendations
    }
}

// MARK: - Project recommendations (checked-in)

/// `<projectRoot>/.burin/extensions.json` — the checked-in, VS-Code-analog
/// recommendation surface a repo commits to suggest extensions to anyone who
/// opens it. Tracked via `BurinArtifactCatalog` (sharedContext).
public struct ProjectExtensionRecommendations: Codable, Sendable, Equatable {
    public var recommendations: [String]
    public var unwantedRecommendations: [String]

    public init(recommendations: [String] = [], unwantedRecommendations: [String] = []) {
        self.recommendations = recommendations
        self.unwantedRecommendations = unwantedRecommendations
    }

    /// Load from a project root; returns empty when absent or malformed.
    public static func load(projectRoot: String) -> ProjectExtensionRecommendations {
        let path = (projectRoot as NSString)
            .appendingPathComponent(".burin")
            .appending("/extensions.json")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            let decoded = try? JSONDecoder().decode(ProjectExtensionRecommendations.self, from: data)
        else {
            return ProjectExtensionRecommendations()
        }
        return decoded
    }
}

// MARK: - Store

/// Pure, cross-platform reader/writer for installed extensions and their
/// enabled-state. No Combine, no UI — safe in BurinCore on every platform.
public struct ExtensionStore: Sendable {
    public let extensionsRoot: String
    public let stateFile: String

    /// Default store rooted at the shared Burin user state directory.
    public init(burinDirectory: String = BurinPlatformPaths.burinDirectory) {
        let burin = burinDirectory
        self.extensionsRoot = (burin as NSString).appendingPathComponent("extensions")
        self.stateFile = (burin as NSString).appendingPathComponent("extensions.json")
    }

    public init(extensionsRoot: String, stateFile: String) {
        self.extensionsRoot = extensionsRoot
        self.stateFile = stateFile
    }

    // MARK: Enabled-state

    public func loadState() -> ExtensionsState {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: stateFile)),
            let state = try? JSONDecoder().decode(ExtensionsState.self, from: data)
        else {
            return ExtensionsState()
        }
        return state
    }

    public func saveState(_ state: ExtensionsState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        let dir = (stateFile as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: stateFile))
    }

    // MARK: Install

    /// Cache an installed extension's contribution metadata under
    /// `<extensionsRoot>/<extensionId>/manifest.json` so the registry can load
    /// it at launch without re-running a preview. `metadata` is the bundle's
    /// `{ "extension": …, "contributes": [...] }` map (HarnWorkflowPreview.metadata).
    /// Returns the install directory (the web `bundleRoot`). Asset extraction
    /// from the `.harnpack` archive is layered on separately.
    @discardableResult
    public func installManifest(
        extensionId: String, metadata: [String: JSONValue]
    ) throws -> String {
        let dir = (extensionsRoot as NSString).appendingPathComponent(extensionId)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(metadata)
        try data.write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent("manifest.json")))
        return dir
    }

    // MARK: Discovery

    /// Load every installed extension from `extensionsRoot`, resolving
    /// first-party trust via `isFirstParty` and enabled-state from
    /// `extensions.json`. `trustGate` lets a caller drop packs from an
    /// untrusted workspace; first-party-ness is supplied by `firstPartyCheck`.
    public func loadInstalled(
        firstPartyCheck: (String) -> Bool = { _ in false }
    ) -> [InstalledExtension] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: extensionsRoot) else {
            return []
        }
        let disabled = Set(loadState().disabled)
        var result: [InstalledExtension] = []
        for entry in entries.sorted() {
            let dir = (extensionsRoot as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let manifestPath = (dir as NSString).appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
                let metadata = try? JSONDecoder().decode([String: JSONValue].self, from: data)
            else {
                continue
            }
            let contributions = (metadata["contributes"]?.arrayValue ?? [])
                .compactMap(Contribution.init(json:))
            let identity = metadata["extension"].flatMap(ExtensionIdentity.init(json:))
            let id = identity?.name ?? entry
            result.append(
                InstalledExtension(
                    id: id,
                    identity: identity,
                    contributions: contributions,
                    basePath: dir,
                    isFirstParty: firstPartyCheck(id),
                    isEnabled: !disabled.contains(id)
                ))
        }
        return result
    }
}
