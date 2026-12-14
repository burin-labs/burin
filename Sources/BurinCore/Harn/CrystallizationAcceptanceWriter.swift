//
//  CrystallizationAcceptanceWriter.swift
//  BurinCore
//
//  Writes an accepted crystallization candidate into a repo-local path so
//  the user owns the generated workflow as code (issue #276 acceptance
//  criterion 3). The destination gets a `<file>.crystallization.json`
//  sidecar carrying the provenance subset of the bundle manifest so audit
//  trails survive after the bundle directory is gone.
//
//  Sidecar shape is intentionally narrow: it is everything a future reader
//  needs to answer "where did this workflow come from?" without re-reading
//  the original bundle. The Harn-side `harn.crystallization.candidate.bundle`
//  remains the authoritative manifest while the bundle is on disk.
//

import Foundation

public struct CrystallizationProvenanceSidecar: Codable, Sendable, Equatable {
    public static let schemaIdentifier = "burin.crystallization.provenance"
    public static let supportedSchemaVersion: Int = 1

    public let schema: String
    public let schemaVersion: Int
    public let candidateId: String
    public let externalKey: String
    public let title: String
    public let team: String?
    public let repo: String?
    public let workflow: CrystallizationBundleWorkflowRef
    public let generator: CrystallizationBundleGenerator
    public let generatedAt: String
    public let acceptedAt: String
    public let bundleDirectory: String
    public let sourceTraceHashes: [String]
    public let promotion: CrystallizationBundlePromotion
    public let redaction: CrystallizationBundleRedactionSummary
    public let savings: CrystallizationSavingsEstimate
    public let evalPack: CrystallizationBundleEvalPackRef?

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, schemaVersion, candidateId, externalKey, title, team, repo, workflow, generator,
            generatedAt, acceptedAt, bundleDirectory, sourceTraceHashes, promotion, redaction, savings,
            evalPack
    }
}

public struct CrystallizationAcceptanceResult: Sendable, Equatable {
    public let workflowDestination: String
    public let sidecarDestination: String
}

public enum CrystallizationAcceptanceError: Error, LocalizedError, Equatable {
    case missingWorkflowSource
    case writeFailed(String)
    case destinationConflict(String)

    public var errorDescription: String? {
        switch self {
        case .missingWorkflowSource:
            return "Bundle is missing workflow source (workflow.harn)."
        case .writeFailed(let detail):
            return "Could not write workflow file: \(detail)"
        case .destinationConflict(let path):
            return "Destination already exists: \(path). Pass overwrite=true to replace it."
        }
    }
}

public enum CrystallizationAcceptanceWriter {

    /// Default repo-local destination for an accepted workflow:
    /// `<projectRoot>/.burin/workflows/<package>/<workflow_name>.harn`. The
    /// `.burin/workflows/` parent is intentionally the same family of paths
    /// as `.burin/crystallization/` so reviewers can locate accepted output
    /// next to the bundles it came from.
    public static func defaultDestination(
        projectRoot: String,
        manifest: CrystallizationBundleManifest
    ) -> String {
        let packageDir = manifest.workflow.packageName.isEmpty
            ? "_unpackaged"
            : manifest.workflow.packageName
        let workflowName = manifest.workflow.name.isEmpty
            ? "workflow"
            : manifest.workflow.name
        return (projectRoot as NSString)
            .appendingPathComponent(".burin/workflows/\(packageDir)/\(workflowName).harn")
    }

    /// Sidecar lives next to the workflow file: `<workflow>.crystallization.json`.
    public static func sidecarPath(forWorkflowAt path: String) -> String {
        path + ".crystallization.json"
    }

    /// Persist the bundle's `workflow.harn` (or the supplied edited string,
    /// when the user has tweaked the source in the IDE before accepting) into
    /// `destinationPath`, alongside a provenance sidecar. Returns the absolute
    /// paths of both files.
    public static func accept(
        record: CrystallizationBundleRecord,
        destinationPath: String,
        editedWorkflowSource: String? = nil,
        overwrite: Bool = false,
        fileManager: FileManager = .default,
        now: Date = Date()
    ) throws -> CrystallizationAcceptanceResult {
        let workflowSource: String
        if let edited = editedWorkflowSource {
            workflowSource = edited
        } else if let source = record.workflowSource {
            workflowSource = source
        } else {
            throw CrystallizationAcceptanceError.missingWorkflowSource
        }

        let sidecarPath = sidecarPath(forWorkflowAt: destinationPath)
        if !overwrite {
            for path in [destinationPath, sidecarPath] where fileManager.fileExists(atPath: path) {
                throw CrystallizationAcceptanceError.destinationConflict(path)
            }
        }

        let parent = (destinationPath as NSString).deletingLastPathComponent
        if !fileManager.fileExists(atPath: parent) {
            do {
                try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
            } catch {
                throw CrystallizationAcceptanceError.writeFailed(String(describing: error))
            }
        }

        do {
            try workflowSource.write(toFile: destinationPath, atomically: true, encoding: .utf8)
        } catch {
            throw CrystallizationAcceptanceError.writeFailed(String(describing: error))
        }

        let sidecar = CrystallizationProvenanceSidecar(
            schema: CrystallizationProvenanceSidecar.schemaIdentifier,
            schemaVersion: CrystallizationProvenanceSidecar.supportedSchemaVersion,
            candidateId: record.manifest.candidateId,
            externalKey: record.manifest.externalKey,
            title: record.manifest.title,
            team: record.manifest.team,
            repo: record.manifest.repo,
            workflow: record.manifest.workflow,
            generator: record.manifest.generator,
            generatedAt: record.manifest.generatedAt,
            acceptedAt: ISO8601DateFormatter().string(from: now),
            bundleDirectory: record.directory,
            sourceTraceHashes: record.manifest.sourceTraceHashes,
            promotion: record.manifest.promotion,
            redaction: record.manifest.redaction,
            savings: record.manifest.savings,
            evalPack: record.manifest.evalPack
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(sidecar)
            try data.write(to: URL(fileURLWithPath: sidecarPath), options: .atomic)
        } catch {
            throw CrystallizationAcceptanceError.writeFailed(String(describing: error))
        }

        return CrystallizationAcceptanceResult(
            workflowDestination: destinationPath,
            sidecarDestination: sidecarPath
        )
    }
}
