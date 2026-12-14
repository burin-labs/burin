//
//  CanonPackRegistry.swift
//  BurinCore
//
//  harn-canon owns language/stack pack routing. Burin consumes the manifest
//  directly so extension-to-pack routing is not re-authored in Swift.
//

import Foundation

public struct CanonPack: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let invariants: String
    public let fixtures: String
    public let extensions: [String]
    public let fileNames: [String]?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case id, title, invariants, fixtures, extensions, fileNames
    }
}

private struct CanonPackManifest: Codable {
    let schemaVersion: Int
    let packs: [CanonPack]

    enum CodingKeys: String, SnakeCaseCodingKey { case schemaVersion, packs }
}

public struct CanonPackRegistry: Sendable {

    public static let shared = CanonPackRegistry()

    public let packs: [CanonPack]

    private let extensionMap: [String: [CanonPack]]
    private let fileNameMap: [String: [CanonPack]]

    public init(packs: [CanonPack]? = nil) {
        let resolvedPacks = packs ?? Self.loadFromResources()
        self.packs = resolvedPacks

        var byExtension: [String: [CanonPack]] = [:]
        var byFileName: [String: [CanonPack]] = [:]
        for pack in resolvedPacks {
            for ext in pack.extensions {
                let normalized = Self.normalizedExtension(ext)
                guard !normalized.isEmpty else { continue }
                byExtension[normalized, default: []].append(pack)
            }
            for fileName in pack.fileNames ?? [] {
                let normalized = Self.normalizedFileName(fileName)
                guard !normalized.isEmpty else { continue }
                byFileName[normalized, default: []].append(pack)
            }
        }
        self.extensionMap = byExtension
        self.fileNameMap = byFileName
    }

    public static func loadFromResources(bundle: Bundle = BurinCoreResources.bundle) -> [CanonPack] {
        guard let pipelinesURL = bundle.url(forResource: "pipelines", withExtension: nil) else {
            preconditionFailure("Missing BurinCore resource directory: Resources/pipelines")
        }
        let manifestURL = pipelinesURL.appendingPathComponent("data/canon-packs.json")
        do {
            let data = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(CanonPackManifest.self, from: data)
            precondition(manifest.schemaVersion == 1, "Unsupported canon-packs schema_version \(manifest.schemaVersion)")
            precondition(!manifest.packs.isEmpty, "canon-packs.json must declare at least one pack")
            return manifest.packs
        } catch {
            preconditionFailure("Failed to load canon pack manifest \(manifestURL.path): \(error)")
        }
    }

    public func packs(forExtension ext: String) -> [CanonPack] {
        extensionMap[Self.normalizedExtension(ext)] ?? []
    }

    public func pack(forExtension ext: String) -> CanonPack? {
        packs(forExtension: ext).first
    }

    public func packs(forFileName fileName: String) -> [CanonPack] {
        fileNameMap[Self.normalizedFileName(fileName)] ?? []
    }

    public func pack(forFileName fileName: String) -> CanonPack? {
        packs(forFileName: fileName).first
    }

    public static func normalizedExtension(_ ext: String) -> String {
        let trimmed = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix(".") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    public static func normalizedFileName(_ fileName: String) -> String {
        let lastComponent = (fileName as NSString).lastPathComponent
        return lastComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
