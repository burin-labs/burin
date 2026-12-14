//
//  ContextPackAcceptanceWriter.swift
//  BurinCore
//
//  Persists an accepted context-pack manifest into repo-local configuration
//  so future agent sessions can load it before the model is invoked
//  (issue #276 acceptance criterion 6). The file written is the manifest
//  itself, not the surrounding suggestion: the suggestion's evidence is
//  audit-only, while the manifest is the operational artifact.
//

import Foundation

public struct ContextPackAcceptanceResult: Sendable, Equatable {
    public let manifestDestination: String
    public let provenanceDestination: String
}

public enum ContextPackAcceptanceError: Error, LocalizedError, Equatable {
    case writeFailed(String)
    case destinationConflict(String)

    public var errorDescription: String? {
        switch self {
        case .writeFailed(let detail):
            return "Could not write context pack manifest: \(detail)"
        case .destinationConflict(let path):
            return "Destination already exists: \(path). Pass overwrite=true to replace it."
        }
    }
}

/// Sidecar shape carried alongside the accepted manifest so the audit trail
/// (suggestion id, evidence, savings, source events, redaction summary,
/// risk/privacy notes, accepted-at timestamp) is preserved next to the
/// operational artifact rather than lost when the suggestion file is
/// deleted.
public struct ContextPackProvenanceSidecar: Codable, Sendable, Equatable {
    public static let schemaIdentifier = "burin.context_pack.provenance"
    public static let supportedSchemaVersion: Int = 1

    public let schema: String
    public let schemaVersion: Int
    public let suggestionId: String
    public let title: String
    public let recommendedArtifact: String
    public let confidence: Double
    public let estimatedSavings: ContextPackEstimatedSavings
    public let evidence: [ContextPackSuggestionEvidence]
    public let sourceEventIds: [String]
    public let riskPrivacyNotes: [String]
    public let suggestionCreatedAt: String
    public let acceptedAt: String
    public let suggestionPath: String

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, schemaVersion, suggestionId, title, recommendedArtifact, confidence, estimatedSavings,
            evidence, sourceEventIds, riskPrivacyNotes, suggestionCreatedAt, acceptedAt, suggestionPath
    }
}

public enum ContextPackAcceptanceWriter {

    /// Default repo-local destination for an accepted manifest.
    /// `<projectRoot>/.burin/context-packs/<id>.json` mirrors the
    /// `.burin/workflows/` location used for accepted workflows.
    public static func defaultDestination(
        projectRoot: String,
        manifest: ContextPackManifest
    ) -> String {
        let id = manifest.id.isEmpty ? sanitize(manifest.name) : manifest.id
        let safeId = sanitize(id)
        return (projectRoot as NSString)
            .appendingPathComponent(".burin/context-packs/\(safeId).json")
    }

    public static func sidecarPath(forManifestAt path: String) -> String {
        path + ".provenance.json"
    }

    public static func accept(
        record: ContextPackSuggestionRecord,
        destinationPath: String,
        overwrite: Bool = false,
        fileManager: FileManager = .default,
        now: Date = Date()
    ) throws -> ContextPackAcceptanceResult {
        let sidecarPath = sidecarPath(forManifestAt: destinationPath)
        if !overwrite {
            for path in [destinationPath, sidecarPath] where fileManager.fileExists(atPath: path) {
                throw ContextPackAcceptanceError.destinationConflict(path)
            }
        }

        let parent = (destinationPath as NSString).deletingLastPathComponent
        if !fileManager.fileExists(atPath: parent) {
            do {
                try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
            } catch {
                throw ContextPackAcceptanceError.writeFailed(String(describing: error))
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        do {
            let manifestData = try encoder.encode(record.suggestion.candidateManifest)
            try manifestData.write(to: URL(fileURLWithPath: destinationPath), options: .atomic)
        } catch {
            throw ContextPackAcceptanceError.writeFailed(String(describing: error))
        }

        let sidecar = ContextPackProvenanceSidecar(
            schema: ContextPackProvenanceSidecar.schemaIdentifier,
            schemaVersion: ContextPackProvenanceSidecar.supportedSchemaVersion,
            suggestionId: record.suggestion.suggestionId,
            title: record.suggestion.title,
            recommendedArtifact: record.suggestion.recommendedArtifact,
            confidence: record.suggestion.confidence,
            estimatedSavings: record.suggestion.estimatedSavings,
            evidence: record.suggestion.evidence,
            sourceEventIds: record.suggestion.sourceEventIds,
            riskPrivacyNotes: record.suggestion.riskPrivacyNotes,
            suggestionCreatedAt: record.suggestion.createdAt,
            acceptedAt: ISO8601DateFormatter().string(from: now),
            suggestionPath: record.path
        )

        do {
            let sidecarData = try encoder.encode(sidecar)
            try sidecarData.write(to: URL(fileURLWithPath: sidecarPath), options: .atomic)
        } catch {
            throw ContextPackAcceptanceError.writeFailed(String(describing: error))
        }

        return ContextPackAcceptanceResult(
            manifestDestination: destinationPath,
            provenanceDestination: sidecarPath
        )
    }

    private static func sanitize(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let scalars = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let cleaned = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return cleaned.isEmpty ? "context-pack" : cleaned
    }
}
