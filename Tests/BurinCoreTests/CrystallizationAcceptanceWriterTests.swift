import XCTest
@testable import BurinCore

/// Tests for the accept-with-provenance writer (issue #276 acceptance
/// criterion 3): copying `workflow.harn` into a repo-local path and
/// emitting a `<file>.crystallization.json` sidecar.
final class CrystallizationAcceptanceWriterTests: XCTestCase {

    private var fixturesRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CrystallizationBundles", isDirectory: true)
            .path
    }

    private var versionBumpBundle: String {
        (fixturesRoot as NSString).appendingPathComponent("version-bump")
    }

    func testWritesWorkflowAndProvenanceSidecar() throws {
        let record = try CrystallizationBundleImporter.read(directory: versionBumpBundle)
        let dest = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dest) }
        let workflowPath = (dest as NSString).appendingPathComponent("version_bump.harn")

        let result = try CrystallizationAcceptanceWriter.accept(
            record: record,
            destinationPath: workflowPath
        )

        XCTAssertEqual(result.workflowDestination, workflowPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.workflowDestination))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.sidecarDestination))

        let written = try String(contentsOfFile: workflowPath, encoding: .utf8)
        XCTAssertTrue(written.contains("pipeline version_bump("))

        let sidecarData = try Data(contentsOf: URL(fileURLWithPath: result.sidecarDestination))
        let sidecar = try JSONDecoder().decode(CrystallizationProvenanceSidecar.self, from: sidecarData)
        XCTAssertEqual(sidecar.schema, CrystallizationProvenanceSidecar.schemaIdentifier)
        XCTAssertEqual(sidecar.candidateId, record.manifest.candidateId)
        XCTAssertEqual(sidecar.bundleDirectory, record.directory)
        XCTAssertEqual(sidecar.sourceTraceHashes.count, 5)
        XCTAssertFalse(sidecar.acceptedAt.isEmpty)
    }

    func testEditedWorkflowSourceIsHonored() throws {
        let record = try CrystallizationBundleImporter.read(directory: versionBumpBundle)
        let dest = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dest) }
        let workflowPath = (dest as NSString).appendingPathComponent("edited.harn")
        let edited = "// edited by reviewer\npipeline version_bump() { /* TODO */ }\n"

        let result = try CrystallizationAcceptanceWriter.accept(
            record: record,
            destinationPath: workflowPath,
            editedWorkflowSource: edited
        )

        let written = try String(contentsOfFile: result.workflowDestination, encoding: .utf8)
        XCTAssertEqual(written, edited)
    }

    func testRefusesToOverwriteWithoutFlag() throws {
        let record = try CrystallizationBundleImporter.read(directory: versionBumpBundle)
        let dest = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dest) }
        let workflowPath = (dest as NSString).appendingPathComponent("collision.harn")
        try "existing".write(toFile: workflowPath, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try CrystallizationAcceptanceWriter.accept(
            record: record,
            destinationPath: workflowPath
        )) { error in
            if case CrystallizationAcceptanceError.destinationConflict = error { return }
            XCTFail("expected destinationConflict, got \(error)")
        }
    }

    func testDefaultDestinationUsesPackageAndWorkflowName() throws {
        let record = try CrystallizationBundleImporter.read(directory: versionBumpBundle)
        let dest = CrystallizationAcceptanceWriter.defaultDestination(
            projectRoot: "/tmp/proj",
            manifest: record.manifest
        )
        XCTAssertEqual(
            dest,
            "/tmp/proj/.burin/workflows/release-workflows/version_bump.harn"
        )
    }

    private func makeTempDir() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("crystallization-accept-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }
}
