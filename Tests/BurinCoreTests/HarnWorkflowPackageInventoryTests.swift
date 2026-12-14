import XCTest
@testable import BurinCore

/// Tests for `HarnWorkflowPackageInventory` (issue #516).
///
/// The inventory walks `<projectRoot>/.burin/workflows`, `.burin/workflow-bundles`,
/// `.burin/crystallization`, and any caller-provided extra roots. Tests work
/// against a temp project root + the real release-harness candidate bundle
/// fixture to keep contract drift visible.
final class HarnWorkflowPackageInventoryTests: XCTestCase {

    private var fixturesRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CrystallizationBundles", isDirectory: true)
            .path
    }

    private func makeProjectRoot() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("workflow-inventory-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testReturnsEmptyWhenNothingIsPresent() throws {
        let project = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: project) }
        XCTAssertTrue(HarnWorkflowPackageInventory.discover(projectRoot: project).isEmpty)
    }

    func testDiscoversBundlesUnderDefaultRoots() throws {
        let project = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: project) }

        let workflowsDir = (project as NSString).appendingPathComponent(".burin/workflows/nested")
        try FileManager.default.createDirectory(atPath: workflowsDir, withIntermediateDirectories: true)
        let bundlePath = (workflowsDir as NSString).appendingPathComponent("github-pr-monitor.bundle.json")
        let json = """
        {
          "id": "github-pr-monitor",
          "version": "1.0.0",
          "workflow": { "id": "pr_monitor_workflow" }
        }
        """
        try json.write(toFile: bundlePath, atomically: true, encoding: .utf8)

        let entries = HarnWorkflowPackageInventory.discover(projectRoot: project)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.kind, .bundle)
        XCTAssertEqual(entry.path, (bundlePath as NSString).standardizingPath)
        XCTAssertEqual(entry.displayName, "github-pr-monitor")
        XCTAssertEqual(entry.summary, "workflow pr_monitor_workflow, bundle github-pr-monitor v1.0.0")
    }

    func testHonoursExtraBundleRoots() throws {
        let project = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: project) }

        let extraRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("extra-roots-\(UUID().uuidString)")
            .path
        try FileManager.default.createDirectory(atPath: extraRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: extraRoot) }
        let bundlePath = (extraRoot as NSString).appendingPathComponent("custom.bundle.json")
        try "{}".write(toFile: bundlePath, atomically: true, encoding: .utf8)

        let entries = HarnWorkflowPackageInventory.discover(
            projectRoot: project,
            extraBundleRoots: [extraRoot]
        )
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.displayName, "custom")
        XCTAssertEqual(entry.kind, .bundle)
    }

    func testDiscoversCrystallizationCandidatePackages() throws {
        let project = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: project) }

        let crystallizationRoot = (project as NSString).appendingPathComponent(".burin/crystallization")
        try FileManager.default.createDirectory(
            atPath: crystallizationRoot,
            withIntermediateDirectories: true
        )
        let symlinkTarget = (crystallizationRoot as NSString).appendingPathComponent("version-bump")
        try FileManager.default.copyItem(
            atPath: (fixturesRoot as NSString).appendingPathComponent("version-bump"),
            toPath: symlinkTarget
        )

        let entries = HarnWorkflowPackageInventory.discover(projectRoot: project)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.kind, .candidate)
        XCTAssertEqual(entry.displayName, "version_bump (3 steps)")
        let summary = try XCTUnwrap(entry.summary)
        XCTAssertTrue(summary.contains("kind candidate"))
        XCTAssertTrue(summary.contains("risk high"))
        XCTAssertTrue(summary.contains("shadow pass"))
    }

    func testCompositionDerivedCandidateSurfacesOriginInListing() throws {
        let project = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: project) }

        let crystallizationRoot = (project as NSString).appendingPathComponent(".burin/crystallization")
        try FileManager.default.createDirectory(
            atPath: crystallizationRoot,
            withIntermediateDirectories: true
        )
        let target = (crystallizationRoot as NSString).appendingPathComponent("composition-read-trace")
        try FileManager.default.copyItem(
            atPath: (fixturesRoot as NSString).appendingPathComponent("composition-read-trace"),
            toPath: target
        )

        let entries = HarnWorkflowPackageInventory.discover(projectRoot: project)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.kind, .candidate)
        let summary = try XCTUnwrap(entry.summary)
        XCTAssertTrue(summary.contains("origin composition_run"), "expected composition_run origin in listing summary, got: \(summary)")
    }

    func testDeduplicatesBundlesDiscoveredViaMultipleRoots() throws {
        let project = try makeProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: project) }

        let workflowsDir = (project as NSString).appendingPathComponent(".burin/workflows")
        try FileManager.default.createDirectory(atPath: workflowsDir, withIntermediateDirectories: true)
        let bundlePath = (workflowsDir as NSString).appendingPathComponent("foo.bundle.json")
        try "{\"id\":\"foo\"}".write(toFile: bundlePath, atomically: true, encoding: .utf8)

        let entries = HarnWorkflowPackageInventory.discover(
            projectRoot: project,
            extraBundleRoots: [".burin/workflows"]
        )
        XCTAssertEqual(entries.count, 1)
    }
}
