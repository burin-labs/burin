import XCTest
@testable import BurinCore

final class HarnConnectorRuntimePackageTests: XCTestCase {
    func testUsesActiveProjectManifestWithoutStaging() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("[package]\nname = \"test\"\nversion = \"0.1.0\"\n".utf8)
            .write(to: root.appendingPathComponent("harn.toml"))

        let package = try HarnConnectorRuntimePackage.prepare(
            projectRoot: root.path,
            environment: [:]
        )
        XCTAssertEqual(package.workingDirectory, root.standardizedFileURL)
        package.cleanup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testProjectFreeSessionStagesBundledPackageAndCleansItUp() throws {
        let project = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: project) }

        let package = try HarnConnectorRuntimePackage.prepare(
            projectRoot: project.path,
            environment: [:]
        )
        let staged = package.workingDirectory
        XCTAssertNotEqual(staged, project.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.appendingPathComponent("harn.toml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.appendingPathComponent("harn-static-check-capabilities.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.appendingPathComponent("harn.lock").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.appendingPathComponent(".harn/package-current.toml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.appendingPathComponent("pipelines").path))

        package.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-connector-runtime-test-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}
