//
//  CrystallizationBundleImporter.swift
//  BurinCore
//
//  Reads `harn.crystallization.candidate.bundle` directories from disk and
//  validates the schema/version contract before exposing them to the Burin
//  review UI. Mirrors the rules in
//  `harn crystallize validate <BUNDLE_DIR>` so offline review matches the
//  Harn command line.
//

import Foundation

/// A bundle directory loaded from disk together with the workflow source
/// and any sibling artifacts the review UI may surface (eval pack, report,
/// redacted fixtures).
public struct CrystallizationBundleRecord: Sendable, Equatable {
    /// Absolute path to the bundle directory.
    public let directory: String
    /// Decoded `candidate.json`.
    public let manifest: CrystallizationBundleManifest
    /// Decoded `report.json` left as raw `Data` so the UI can render or
    /// fold/unfold without forcing the full Harn report schema into Burin.
    public let reportJSON: Data?
    /// Contents of `workflow.harn`, if present.
    public let workflowSource: String?
    /// Contents of `harn.eval.toml`, if present.
    public let evalPackTOML: String?
    /// Absolute path to the workflow file inside the bundle, if present.
    public let workflowPath: String?
    /// Absolute path to the eval pack file inside the bundle, if present.
    public let evalPackPath: String?
    /// Absolute paths of the redacted fixture files referenced by the
    /// manifest, in the same order as `manifest.fixtures`.
    public let fixturePaths: [String]
}

public enum CrystallizationBundleImportError: Error, LocalizedError, Equatable {
    case directoryUnreadable(String)
    case missingManifest(String)
    case manifestUnreadable(String)
    case manifestDecodeFailed(String)
    case unknownSchema(String)
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case missingFile(String)
    case unredactedFixture(String)
    case secretShapedRequiredSecret(String)

    public var errorDescription: String? {
        switch self {
        case .directoryUnreadable(let path):
            return "Bundle directory is not readable: \(path)"
        case .missingManifest(let path):
            return "Bundle is missing candidate.json: \(path)"
        case .manifestUnreadable(let path):
            return "Bundle manifest could not be read: \(path)"
        case .manifestDecodeFailed(let detail):
            return "Bundle manifest could not be decoded: \(detail)"
        case .unknownSchema(let schema):
            return "Bundle schema is not \(CrystallizationBundle.schema): \(schema)"
        case .unsupportedSchemaVersion(let found, let supported):
            return "Bundle schema_version \(found) is unsupported (expected \(supported))"
        case .missingFile(let path):
            return "Bundle is missing a referenced file: \(path)"
        case .unredactedFixture(let path):
            return "Bundle fixture is not marked redacted: \(path)"
        case .secretShapedRequiredSecret(let value):
            return "required_secrets entry looks like a raw secret value, not a logical id: \(value)"
        }
    }
}

public enum CrystallizationBundleImporter {

    /// Read and validate a bundle directory. Returns a `CrystallizationBundleRecord`
    /// when the directory satisfies the schema marker, schema version cap,
    /// the documented file layout, and the redaction invariants.
    public static func read(
        directory: String,
        fileManager: FileManager = .default
    ) throws -> CrystallizationBundleRecord {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
            throw CrystallizationBundleImportError.directoryUnreadable(directory)
        }

        let manifestPath = (directory as NSString).appendingPathComponent(CrystallizationBundle.manifestFile)
        guard fileManager.fileExists(atPath: manifestPath) else {
            throw CrystallizationBundleImportError.missingManifest(manifestPath)
        }

        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        } catch {
            throw CrystallizationBundleImportError.manifestUnreadable(manifestPath)
        }

        let manifest: CrystallizationBundleManifest
        do {
            manifest = try JSONDecoder().decode(CrystallizationBundleManifest.self, from: manifestData)
        } catch {
            throw CrystallizationBundleImportError.manifestDecodeFailed(String(describing: error))
        }

        guard manifest.schema == CrystallizationBundle.schema else {
            throw CrystallizationBundleImportError.unknownSchema(manifest.schema)
        }
        guard manifest.schemaVersion == CrystallizationBundle.schemaVersion else {
            throw CrystallizationBundleImportError.unsupportedSchemaVersion(
                found: manifest.schemaVersion,
                supported: CrystallizationBundle.schemaVersion
            )
        }

        for secret in manifest.requiredSecrets where CredentialSecretValueRedactor.looksLikeRawSecretValue(secret) {
            throw CrystallizationBundleImportError.secretShapedRequiredSecret(secret)
        }

        let workflowAbs = (directory as NSString).appendingPathComponent(manifest.workflow.path)
        guard fileManager.fileExists(atPath: workflowAbs) else {
            throw CrystallizationBundleImportError.missingFile(workflowAbs)
        }
        let workflowSource = try? String(contentsOf: URL(fileURLWithPath: workflowAbs), encoding: .utf8)

        let reportAbs = (directory as NSString).appendingPathComponent(CrystallizationBundle.reportFile)
        let reportJSON: Data?
        if fileManager.fileExists(atPath: reportAbs) {
            reportJSON = try? Data(contentsOf: URL(fileURLWithPath: reportAbs))
        } else {
            reportJSON = nil
        }

        var evalPackPath: String?
        var evalPackTOML: String?
        if let evalRef = manifest.evalPack {
            let evalAbs = (directory as NSString).appendingPathComponent(evalRef.path)
            guard fileManager.fileExists(atPath: evalAbs) else {
                throw CrystallizationBundleImportError.missingFile(evalAbs)
            }
            evalPackPath = evalAbs
            evalPackTOML = try? String(contentsOf: URL(fileURLWithPath: evalAbs), encoding: .utf8)
        }

        var fixturePaths: [String] = []
        fixturePaths.reserveCapacity(manifest.fixtures.count)
        for fixture in manifest.fixtures {
            let fixtureAbs = (directory as NSString).appendingPathComponent(fixture.path)
            guard fileManager.fileExists(atPath: fixtureAbs) else {
                throw CrystallizationBundleImportError.missingFile(fixtureAbs)
            }
            guard fixture.redacted else {
                throw CrystallizationBundleImportError.unredactedFixture(fixture.path)
            }
            fixturePaths.append(fixtureAbs)
        }

        return CrystallizationBundleRecord(
            directory: directory,
            manifest: manifest,
            reportJSON: reportJSON,
            workflowSource: workflowSource,
            evalPackTOML: evalPackTOML,
            workflowPath: workflowAbs,
            evalPackPath: evalPackPath,
            fixturePaths: fixturePaths
        )
    }

    /// Discover bundle directories under a root (e.g. `<projectRoot>/.burin/crystallization`).
    /// A directory is considered a bundle if it directly contains `candidate.json`.
    /// Returns absolute paths in stable, alphabetical order.
    public static func discoverBundles(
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
        var hits: [String] = []
        for entry in entries.sorted() {
            let path = (root as NSString).appendingPathComponent(entry)
            var entryIsDir: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &entryIsDir), entryIsDir.boolValue else {
                continue
            }
            let manifest = (path as NSString).appendingPathComponent(CrystallizationBundle.manifestFile)
            if fileManager.fileExists(atPath: manifest) {
                hits.append(path)
            }
        }
        return hits
    }
}
