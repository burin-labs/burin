import Foundation
import Crypto

public enum DashboardWidgetManifestError: Error, Equatable, LocalizedError {
    case unsupportedSchema(found: String)
    case unsupportedSchemaVersion(found: Int)
    case invalidWidgetID(String)
    case emptyVersion
    case emptyTitle
    case emptySummary
    case emptyFallback
    case invalidActionName(String)
    case duplicateActionName(String)
    case invalidAssetPath(String)
    case invalidEntryPath(String)
    case invalidHostPattern(String)
    case digestMismatch(declared: String, computed: String)
    case bundleMissing(path: String)
    case bundleNotADirectory(path: String)
    case bundleEntryMissing(path: String)
    case bundleEntryOutsideRoot(path: String, root: String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let found):
            return "Unsupported widget manifest schema '\(found)'."
        case .unsupportedSchemaVersion(let found):
            return "Unsupported widget manifest schema version \(found)."
        case .invalidWidgetID(let id):
            return "Widget id '\(id)' is invalid."
        case .emptyVersion:
            return "Widget manifest version is required."
        case .emptyTitle:
            return "Widget manifest title is required."
        case .emptySummary:
            return "Widget manifest summary is required (model-visible)."
        case .emptyFallback:
            return "Widget manifest fallback.plain_text is required."
        case .invalidActionName(let name):
            return "Host action name '\(name)' is invalid."
        case .duplicateActionName(let name):
            return "Host action '\(name)' is declared more than once."
        case .invalidAssetPath(let path):
            return "Widget asset path '\(path)' is invalid."
        case .invalidEntryPath(let path):
            return "Widget bundle entry path '\(path)' is invalid."
        case .invalidHostPattern(let host):
            return "Network policy host '\(host)' is invalid."
        case .digestMismatch(let declared, let computed):
            return "Widget content_hash mismatch (declared: \(declared), computed: \(computed))."
        case .bundleMissing(let path):
            return "Widget bundle directory '\(path)' is missing."
        case .bundleNotADirectory(let path):
            return "Widget bundle path '\(path)' is not a directory."
        case .bundleEntryMissing(let path):
            return "Widget bundle entry file '\(path)' is missing."
        case .bundleEntryOutsideRoot(let path, let root):
            return "Widget bundle entry '\(path)' is outside its bundle root '\(root)'."
        case .decodeFailed(let detail):
            return "Could not decode widget manifest: \(detail)"
        }
    }
}

public enum DashboardWidgetManifestLoader {
    public static func decode(_ data: Data) throws -> DashboardWidgetManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: DashboardWidgetManifest
        do {
            manifest = try decoder.decode(DashboardWidgetManifest.self, from: data)
        } catch {
            throw DashboardWidgetManifestError.decodeFailed(String(describing: error))
        }
        try validate(manifest)
        return manifest
    }

    public static func validate(_ manifest: DashboardWidgetManifest) throws {
        try validateSchema(manifest)
        try validateRequiredText(manifest)
        try validatePaths(manifest)
        try validateHostActions(manifest.hostActions)
        try validateNetworkPolicy(manifest.networkPolicy)
    }

    private static func validateSchema(_ manifest: DashboardWidgetManifest) throws {
        guard manifest.schema == DashboardWidgetManifest.schemaIdentifier else {
            throw DashboardWidgetManifestError.unsupportedSchema(found: manifest.schema)
        }
        guard manifest.schemaVersion == DashboardWidgetManifest.supportedSchemaVersion else {
            throw DashboardWidgetManifestError.unsupportedSchemaVersion(found: manifest.schemaVersion)
        }
        guard isValidWidgetID(manifest.widgetID) else {
            throw DashboardWidgetManifestError.invalidWidgetID(manifest.widgetID)
        }
    }

    private static func validateRequiredText(_ manifest: DashboardWidgetManifest) throws {
        if manifest.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DashboardWidgetManifestError.emptyVersion
        }
        if manifest.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DashboardWidgetManifestError.emptyTitle
        }
        if manifest.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DashboardWidgetManifestError.emptySummary
        }
        if manifest.fallback.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DashboardWidgetManifestError.emptyFallback
        }
    }

    private static func validatePaths(_ manifest: DashboardWidgetManifest) throws {
        if case .bundle(let entry) = manifest.source, !isSafeRelativePath(entry) {
            throw DashboardWidgetManifestError.invalidEntryPath(entry)
        }
        for asset in manifest.assets where !isSafeRelativePath(asset.path) {
            throw DashboardWidgetManifestError.invalidAssetPath(asset.path)
        }
    }

    private static func validateHostActions(_ actions: [DashboardWidgetHostAction]) throws {
        var seen: Set<String> = []
        for action in actions {
            guard isValidActionName(action.name) else {
                throw DashboardWidgetManifestError.invalidActionName(action.name)
            }
            guard seen.insert(action.name).inserted else {
                throw DashboardWidgetManifestError.duplicateActionName(action.name)
            }
        }
    }

    private static func validateNetworkPolicy(_ policy: DashboardWidgetNetworkPolicy) throws {
        for host in policy.allowedHosts where !isValidHost(host) {
            throw DashboardWidgetManifestError.invalidHostPattern(host)
        }
    }

    public static func loadFromBundle(at url: URL, fileManager: FileManager = .default) throws -> DashboardWidgetManifest {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw DashboardWidgetManifestError.decodeFailed(String(describing: error))
        }
        let manifest = try decode(data)
        let bundleRoot = url.deletingLastPathComponent()

        if case .bundle(let entry) = manifest.source {
            let entryURL = bundleRoot.appendingPathComponent(entry).standardizedFileURL
            let rootPath = bundleRoot.standardizedFileURL.path
            guard PathScope.contains(path: entryURL.path, in: rootPath) else {
                throw DashboardWidgetManifestError.bundleEntryOutsideRoot(
                    path: entryURL.path,
                    root: rootPath
                )
            }
            guard fileManager.fileExists(atPath: entryURL.path) else {
                throw DashboardWidgetManifestError.bundleEntryMissing(path: entryURL.path)
            }
        }

        let computed = try computeContentDigest(
            source: manifest.source,
            bundleRoot: bundleRoot,
            assets: manifest.assets
        )
        guard manifest.contentHash == computed else {
            throw DashboardWidgetManifestError.digestMismatch(
                declared: manifest.contentHash,
                computed: computed
            )
        }
        return manifest
    }

    public static func computeContentDigest(
        source: DashboardWidgetSource,
        bundleRoot: URL?,
        assets: [DashboardWidgetAsset] = []
    ) throws -> String {
        var hasher = SHA256()
        switch source {
        case .inlineHTML(let html):
            hasher.update(data: Data("inline:".utf8))
            hasher.update(data: Data(html.utf8))
        case .bundle(let entry):
            guard let bundleRoot else {
                throw DashboardWidgetManifestError.bundleMissing(path: "<unknown>")
            }
            hasher.update(data: Data("bundle:".utf8))
            hasher.update(data: Data(entry.utf8))
            let entryURL = bundleRoot.appendingPathComponent(entry)
            let entryData = (try? Data(contentsOf: entryURL)) ?? Data()
            hasher.update(data: entryData)
        }
        for asset in assets.sorted(by: { $0.path < $1.path }) {
            hasher.update(data: Data("asset:".utf8))
            hasher.update(data: Data(asset.path.utf8))
            hasher.update(data: Data(asset.kind.rawValue.utf8))
            if let bundleRoot {
                let assetURL = bundleRoot.appendingPathComponent(asset.path)
                let assetData = (try? Data(contentsOf: assetURL)) ?? Data()
                hasher.update(data: assetData)
            }
        }
        return hasher.finalize().hexEncodedString()
    }

    private static func isValidWidgetID(_ id: String) -> Bool {
        id.range(of: DashboardWidgetManifest.widgetIDPattern, options: .regularExpression) != nil
    }

    private static func isValidActionName(_ name: String) -> Bool {
        name.range(of: DashboardWidgetManifest.actionNamePattern, options: .regularExpression) != nil
    }

    private static func isValidHost(_ host: String) -> Bool {
        host.range(of: DashboardWidgetManifest.hostPattern, options: .regularExpression) != nil
            && !host.hasPrefix(".")
            && !host.hasSuffix(".")
            && !host.contains("..")
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        if path.isEmpty { return false }
        if path.hasPrefix("/") { return false }
        if path.contains("\\") { return false }
        let components = path.split(separator: "/").map(String.init)
        for component in components {
            if component.isEmpty { return false }
            if component == "." { return false }
            if component == ".." { return false }
        }
        return true
    }
}
