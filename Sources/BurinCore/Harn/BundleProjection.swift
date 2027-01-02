import Foundation

/// The generated expectation for a complete BurinCore resource bundle.
///
/// Derived from Package.swift plus the packaged skill set and Harn runtime
/// projection. Launch and CI both refuse a bundle that is missing any
/// listed artifact instead of silently backfilling.
public enum BundleProjection {
    public static let schema = "burin.bundle-projection/v1"
    public static let resourceName = "bundle-projection"

    public struct Artifact: Decodable, Equatable, Sendable {
        public let path: String
        public let kind: String
        public let minBytes: Int

        public init(path: String, kind: String, minBytes: Int) {
            self.path = path
            self.kind = kind
            self.minBytes = minBytes
        }
    }

    public struct Manifest: Decodable, Equatable, Sendable {
        public let schema: String
        public let artifacts: [Artifact]

        public init(schema: String, artifacts: [Artifact]) {
            self.schema = schema
            self.artifacts = artifacts
        }
    }

    public static func loadManifest(
        from bundle: Bundle = BurinCoreResources.bundle
    ) throws -> Manifest {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json") else {
            throw HarnVMError.bundledRuntimeMissing
        }
        let data = try Data(contentsOf: url)
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.schema == schema else {
            throw HarnVMError.bundledRuntimeMissing
        }
        return manifest
    }

    public static func missingArtifacts(
        in resourceRoot: URL,
        manifest: Manifest,
        fileManager: FileManager = .default
    ) -> [String] {
        manifest.artifacts.compactMap { artifact in
            let url = resourceRoot.appendingPathComponent(artifact.path)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue
            else {
                return artifact.path
            }
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber,
                  size.intValue >= artifact.minBytes
            else {
                return artifact.path
            }
            return nil
        }
    }

    public static func isComplete(
        resourceRoot: URL,
        fileManager: FileManager = .default,
        bundle: Bundle = BurinCoreResources.bundle
    ) -> Bool {
        guard let manifest = try? loadManifest(from: bundle) else {
            return false
        }
        return missingArtifacts(
            in: resourceRoot,
            manifest: manifest,
            fileManager: fileManager
        ).isEmpty
    }
}

/// The resource folders this process has found complete. The check asks the
/// disk about every bundled file, so its good answer is kept. A missing file
/// is never remembered: a repaired installation counts at the next start.
final class CompleteBundles: Sendable {
    static let shared = CompleteBundles()

    private let roots = MutexBox<Set<String>>(initialState: [])

    func contains(resourceRoot: URL, fileManager: FileManager) -> Bool {
        let root = resourceRoot.path
        if roots.withLock({ $0.contains(root) }) { return true }
        guard BundleProjection.isComplete(resourceRoot: resourceRoot, fileManager: fileManager) else {
            return false
        }
        roots.withLock { _ = $0.insert(root) }
        return true
    }
}
