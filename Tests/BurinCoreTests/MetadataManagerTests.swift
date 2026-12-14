import XCTest
@testable import BurinCore

final class MetadataManagerTests: XCTestCase {

    func testClassifyChangeReturnsNoneForUnchangedDirectory() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try writeFile(root: root, relativePath: "src/main.ts", contents: "export const value = 1\n")
        let manager = MetadataManager(projectRoot: root)
        seedHashSnapshot(manager: manager, directory: "src")

        XCTAssertEqual(manager.classifyChange(directory: "src"), .none)
    }

    func testClassifyChangePromotesFileListChangesToContentTier() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try writeFile(root: root, relativePath: "src/main.ts", contents: "export const value = 1\n")
        let manager = MetadataManager(projectRoot: root)
        seedHashSnapshot(manager: manager, directory: "src")

        try writeFile(root: root, relativePath: "src/helper.ts", contents: "export const helper = 2\n")

        XCTAssertEqual(manager.classifyChange(directory: "src"), .content)
    }

    func testClassifyChangePromotesSameFileContentChangesToContentTier() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try writeFile(root: root, relativePath: "src/main.ts", contents: "export const flag = false\n")
        let manager = MetadataManager(projectRoot: root)
        seedHashSnapshot(manager: manager, directory: "src")

        try writeFile(root: root, relativePath: "src/main.ts", contents: "export const flag = true \n")

        XCTAssertEqual(manager.classifyChange(directory: "src"), .content)
    }

    func testClassifyChangePromotesManifestContentChangesToContentTier() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try writeFile(
            root: root,
            relativePath: "package.json",
            contents: #"{"scripts":{"test":"vitest"}}"# + "\n"
        )
        let manager = MetadataManager(projectRoot: root)
        seedHashSnapshot(manager: manager, directory: "")

        try writeFile(
            root: root,
            relativePath: "package.json",
            contents: #"{"scripts":{"test":"jest  "}}"# + "\n"
        )

        XCTAssertEqual(manager.classifyChange(directory: ""), .content)
    }

    func testClassifyChangePromotesSampleFileContentChangesToContentTier() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try writeFile(root: root, relativePath: "tests/conftest.py", contents: "pytest_plugins = ['a']\n")
        let manager = MetadataManager(projectRoot: root)
        seedHashSnapshot(manager: manager, directory: "tests")

        try writeFile(root: root, relativePath: "tests/conftest.py", contents: "pytest_plugins = ['b']\n")

        XCTAssertEqual(manager.classifyChange(directory: "tests"), .content)
    }

    func testClassifyChangePromotesDeletionsToContentTier() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try writeFile(root: root, relativePath: "src/main.ts", contents: "export const value = 1\n")
        let manager = MetadataManager(projectRoot: root)
        seedHashSnapshot(manager: manager, directory: "src")

        try FileManager.default.removeItem(atPath: (root as NSString).appendingPathComponent("src/main.ts"))

        XCTAssertEqual(manager.classifyChange(directory: "src"), .content)
    }

    func testHashRefreshOnlyUpdatesHashSnapshot() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        try writeFile(root: root, relativePath: "src/main.ts", contents: "export class OldName {}\n")
        let manager = MetadataManager(projectRoot: root)
        var store = DirectoryMetadataStore()
        var metadata = DirectoryMetadata()
        metadata.definedTypes = ["OldName"]
        let srcDir = (root as NSString).appendingPathComponent("src")
        metadata.structureHash = MetadataManager.computeStructureHash(directory: srcDir)
        metadata.contentHash = MetadataManager.computeContentHash(directory: srcDir)
        store.entries["src"] = metadata
        manager.metadataStore = store

        try writeFile(root: root, relativePath: "src/main.ts", contents: "export class NewName {}\n")
        manager.refreshHashes(for: ["src"])

        let refreshed = manager.metadataStore.entries["src"]
        XCTAssertEqual(refreshed?.definedTypes, ["OldName"])
        XCTAssertEqual(refreshed?.contentHash, MetadataManager.computeContentHash(directory: srcDir))
    }

    private func makeScratchProject() throws -> String {
        let root = NSTemporaryDirectory() + "metadata-manager-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    private func writeFile(root: String, relativePath: String, contents: String) throws {
        let path = (root as NSString).appendingPathComponent(relativePath)
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func seedHashSnapshot(manager: MetadataManager, directory: String) {
        let absolute = directory.isEmpty || directory == "."
            ? manager.projectRoot
            : (manager.projectRoot as NSString).appendingPathComponent(directory)
        var store = DirectoryMetadataStore()
        var metadata = DirectoryMetadata()
        metadata.structureHash = MetadataManager.computeStructureHash(directory: absolute)
        metadata.contentHash = MetadataManager.computeContentHash(directory: absolute)
        store.entries[directory] = metadata
        manager.metadataStore = store
    }
}
