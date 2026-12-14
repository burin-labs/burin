import XCTest
@testable import BurinCore

final class InvalidationCascadeTests: XCTestCase {

    func testInvalidateCachesDoesNotLeaveStaleMarkersForOrdinaryEdits() throws {
        let root = NSTemporaryDirectory() + "burin-invalidation-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        let sourceDir = (root as NSString).appendingPathComponent("internal/manifest")
        try FileManager.default.createDirectory(atPath: sourceDir, withIntermediateDirectories: true)
        let filePath = (sourceDir as NSString).appendingPathComponent("parser_extra_test.go")
        try "package manifest\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        InvalidationCascade.invalidateCaches(path: filePath, projectRoot: root)

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: (root as NSString).appendingPathComponent(".burin/skills/.stale")
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: (root as NSString).appendingPathComponent(".burin/templates/.stale")
            )
        )
    }

    func testInvalidateCachesRemovesGeneratedContextDigests() throws {
        let root = NSTemporaryDirectory() + "burin-invalidation-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        let sourceDir = (root as NSString).appendingPathComponent("src")
        try FileManager.default.createDirectory(atPath: sourceDir, withIntermediateDirectories: true)
        let filePath = (sourceDir as NSString).appendingPathComponent("main.ts")
        try "export const value = 1\n".write(toFile: filePath, atomically: true, encoding: .utf8)

        let digestDir = (root as NSString).appendingPathComponent(".burin/context-digests")
        try FileManager.default.createDirectory(atPath: digestDir, withIntermediateDirectories: true)
        let digestPath = (digestDir as NSString).appendingPathComponent("source-src.md")
        try "# Working in src\n".write(toFile: digestPath, atomically: true, encoding: .utf8)
        try ContextDigestManifest(
            metadataGeneratedAt: Date(),
            enrichmentContractVersion: DirectoryMetadataStore.currentEnrichmentContractVersion,
            files: ["source-src.md"]
        ).save(projectRoot: root)

        InvalidationCascade.invalidateCaches(path: filePath, projectRoot: root)

        XCTAssertFalse(FileManager.default.fileExists(atPath: digestPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ContextDigestManifest.path(projectRoot: root)))
    }
}
