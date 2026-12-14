import XCTest
@testable import BurinCore

/// Tests the headless candidate-report renderer used by the CLI/TUI
/// inspect surfaces (issue #516). Uses the real release-harness candidate
/// fixture so format drift on the bundle schema surfaces here.
final class CrystallizationCandidateReportTests: XCTestCase {

    private var fixturesRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/CrystallizationBundles", isDirectory: true)
            .path
    }

    func testRendersDeterministicPlanCheckpointsApprovalsAndShadow() throws {
        let directory = (fixturesRoot as NSString).appendingPathComponent("version-bump")
        let record = try CrystallizationBundleImporter.read(directory: directory)
        let text = CrystallizationCandidateReport.render(record)

        XCTAssertTrue(text.contains("Candidate version_bump"))
        XCTAssertTrue(text.contains("kind candidate"))
        XCTAssertTrue(text.contains("risk high"))
        XCTAssertTrue(text.contains("Deterministic plan"))
        XCTAssertTrue(text.contains("- 1. [tool_call] git.checkout_branch"))
        XCTAssertTrue(text.contains("- 2. [file_mutation] update_manifest_version"))
        XCTAssertTrue(text.contains("- 3. [tool_call] prepare_release_notes"))
        XCTAssertTrue(text.contains("Agentic checkpoints"))
        XCTAssertTrue(text.contains("Approvals"))
        XCTAssertTrue(text.contains("Side effects"))
        XCTAssertTrue(text.contains("file_write → harn.toml"))
        XCTAssertTrue(text.contains("Capabilities"))
        XCTAssertTrue(text.contains("- fs.write"))
        XCTAssertTrue(text.contains("Required secrets"))
        XCTAssertTrue(text.contains("- CRATES_IO_TOKEN"))
        XCTAssertTrue(text.contains("Shadow"))
        XCTAssertTrue(text.contains("- pass: true"))
        XCTAssertTrue(text.contains("- compared traces: 5"))
        XCTAssertTrue(text.contains("Promotion"))
        XCTAssertTrue(text.contains("Redaction"))
        XCTAssertTrue(text.contains("Source traces"))
        // Ordinary mined workflow has no composition lineage to surface.
        XCTAssertFalse(text.contains("Source composition"))
        XCTAssertFalse(text.contains("origin composition_run"))
    }

    func testRendersCompositionOriginForCompositionDerivedBundle() throws {
        let directory = (fixturesRoot as NSString).appendingPathComponent("composition-read-trace")
        let record = try CrystallizationBundleImporter.read(directory: directory)
        let text = CrystallizationCandidateReport.render(record)

        XCTAssertTrue(text.contains("origin composition_run (Code Mode crystallization candidate)"))
        XCTAssertTrue(text.contains("Source composition"))
        XCTAssertTrue(text.contains("- runs: 2"))
        XCTAssertTrue(text.contains("- languages: harn"))
        XCTAssertTrue(text.contains("- side-effect ceiling: read_only"))
        XCTAssertTrue(text.contains("- snippet hash: sha256:composition-snippet"))
        XCTAssertTrue(text.contains("- binding manifest hash: sha256:composition-manifest"))
        XCTAssertTrue(text.contains("- child tools: read_file"))
        XCTAssertTrue(text.contains("composition-run-a (composition_a)"))
        XCTAssertTrue(text.contains("0. read_file [composition-run-a:0]"))
    }
}
