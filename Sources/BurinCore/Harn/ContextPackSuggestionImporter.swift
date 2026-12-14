//
//  ContextPackSuggestionImporter.swift
//  BurinCore
//
//  Reads `context_pack_suggestion` JSON artifacts from disk and validates
//  them before exposing them to the Burin review UI. Mirrors the same
//  redaction-and-secrets guards the workflow bundle importer applies, so
//  the two surfaces stay consistent.
//
//  Default scan path:
//    `<projectRoot>/.burin/crystallization/context-packs/<id>.json`
//
//  Each file is one suggestion. The reviewer can also import an external
//  JSON file ad hoc; we treat every JSON file in the directory whose
//  top-level `_type` is `context_pack_suggestion` as a candidate.
//

import Foundation

public struct ContextPackSuggestionRecord: Sendable, Equatable, Identifiable {
    public var id: String { suggestion.suggestionId }
    public let path: String
    public let suggestion: ContextPackSuggestion
}

public enum ContextPackSuggestionImportError: Error, LocalizedError, Equatable {
    case fileUnreadable(String)
    case decodeFailed(String)
    case wrongType(String)
    case unsupportedManifestVersion(found: Int, supported: Int)
    case missingRequiredField(String)
    case secretShapedSecretRef(String)

    public var errorDescription: String? {
        switch self {
        case .fileUnreadable(let path):
            return "Context pack file is not readable: \(path)"
        case .decodeFailed(let detail):
            return "Context pack file could not be decoded: \(detail)"
        case .wrongType(let value):
            return "Context pack file has _type=\(value); expected \(ContextPackSuggestionConstants.typeMarker)"
        case .unsupportedManifestVersion(let found, let supported):
            return "Context pack manifest version \(found) is below the supported floor \(supported)"
        case .missingRequiredField(let field):
            return "Context pack manifest is missing required field: \(field)"
        case .secretShapedSecretRef(let value):
            return "secrets entry looks like a raw secret value, not a logical id: \(value)"
        }
    }
}

public enum ContextPackSuggestionImporter {

    public static let directorySubpath = ".burin/crystallization/context-packs"

    public static func read(
        path: String,
        fileManager: FileManager = .default
    ) throws -> ContextPackSuggestionRecord {
        guard fileManager.fileExists(atPath: path) else {
            throw ContextPackSuggestionImportError.fileUnreadable(path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ContextPackSuggestionImportError.fileUnreadable(path)
        }

        let suggestion: ContextPackSuggestion
        do {
            suggestion = try JSONDecoder().decode(ContextPackSuggestion.self, from: data)
        } catch {
            throw ContextPackSuggestionImportError.decodeFailed(String(describing: error))
        }

        try validate(suggestion: suggestion)
        return ContextPackSuggestionRecord(path: path, suggestion: suggestion)
    }

    /// Discover suggestion files under a root (e.g.
    /// `<projectRoot>/.burin/crystallization/context-packs`). Returns
    /// absolute paths in stable, alphabetical order.
    public static func discover(
        under root: String,
        fileManager: FileManager = .default
    ) -> [String] {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        guard let entries = try? fileManager.contentsOfDirectory(atPath: root) else {
            return []
        }
        return entries
            .filter { $0.hasSuffix(".json") }
            .sorted()
            .map { (root as NSString).appendingPathComponent($0) }
    }

    static func validate(suggestion: ContextPackSuggestion) throws {
        guard suggestion.typeName == ContextPackSuggestionConstants.typeMarker else {
            throw ContextPackSuggestionImportError.wrongType(suggestion.typeName)
        }
        let manifest = suggestion.candidateManifest
        guard manifest.version >= ContextPackSuggestionConstants.manifestSchemaVersionFloor else {
            throw ContextPackSuggestionImportError.unsupportedManifestVersion(
                found: manifest.version,
                supported: ContextPackSuggestionConstants.manifestSchemaVersionFloor
            )
        }
        if manifest.name.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ContextPackSuggestionImportError.missingRequiredField("candidate_manifest.name")
        }
        if manifest.owner.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ContextPackSuggestionImportError.missingRequiredField("candidate_manifest.owner")
        }
        for secret in manifest.secrets where CredentialSecretValueRedactor.looksLikeRawSecretValue(secret.name) {
            throw ContextPackSuggestionImportError.secretShapedSecretRef(secret.name)
        }
    }
}
