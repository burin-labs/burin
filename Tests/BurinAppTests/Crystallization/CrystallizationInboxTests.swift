import Foundation
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class CrystallizationInboxTests: XCTestCase {

    private var fixturesRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Crystallization
            .deletingLastPathComponent() // BurinAppTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("BurinCoreTests/Fixtures/CrystallizationBundles", isDirectory: true)
            .path
    }

    private var versionBumpBundle: String {
        (fixturesRoot as NSString).appendingPathComponent("version-bump")
    }

    private var compositionBundle: String {
        (fixturesRoot as NSString).appendingPathComponent("composition-read-trace")
    }

    private var contextPackFixture: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Crystallization
            .deletingLastPathComponent() // BurinAppTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("BurinCoreTests/Fixtures/CrystallizationContextPacks/incident-triage.json")
            .path
    }

    func testInboxStoreImportsRealBundle() throws {
        let store = CrystallizationInboxStore()
        store.importBundle(at: versionBumpBundle)

        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.items.count, 1)
        let firstWorkflow = workflowEntries(in: store.items)
        XCTAssertEqual(firstWorkflow.first?.directory, versionBumpBundle)
        XCTAssertEqual(store.selectedID, "workflow::\(versionBumpBundle)")
        XCTAssertEqual(firstWorkflow.first?.record.manifest.workflow.name, "version_bump")
    }

    func testInboxStoreSurfacesErrorsForUnreadableBundle() {
        let store = CrystallizationInboxStore()
        store.importBundle(at: "/nonexistent/path/that/does/not/exist")
        XCTAssertNotNil(store.lastError)
        XCTAssertTrue(store.items.isEmpty)
        store.clearError()
        XCTAssertNil(store.lastError)
    }

    func testProjectScanPicksUpBundlesUnderDotBurin() throws {
        let projectRoot = makeTempProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let bundleParent = (projectRoot as NSString).appendingPathComponent(CrystallizationInboxStore.defaultBundleSubpath)
        try FileManager.default.createDirectory(atPath: bundleParent, withIntermediateDirectories: true)
        let copied = (bundleParent as NSString).appendingPathComponent("version-bump")
        try FileManager.default.copyItem(atPath: versionBumpBundle, toPath: copied)

        let store = CrystallizationInboxStore()
        store.configure(projectRoot: projectRoot)

        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.source, .projectScan)
    }

    func testInboxRowRendersConfidence() throws {
        let store = CrystallizationInboxStore()
        store.importBundle(at: versionBumpBundle)
        guard let item = store.items.first else {
            return XCTFail("expected item")
        }
        let row = CrystallizationInboxRow(item: item, decision: nil)
        let labels = try row.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(labels.contains("99%"))
    }

    func testDetailViewSurfacesWorkflowFixtureContent() throws {
        let store = CrystallizationInboxStore()
        store.importBundle(at: versionBumpBundle)
        guard let entry = workflowEntries(in: store.items).first else {
            return XCTFail("expected workflow entry")
        }
        let detail = CrystallizationCandidateDetailView(entry: entry, store: store)
        let labels = try detail.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        // Real fixture content surfaced
        XCTAssertTrue(labels.contains("git.checkout_branch"))
        XCTAssertTrue(labels.contains("update_manifest_version"))
    }

    func testDetailViewExposesAcceptRejectAndShadowActions() throws {
        let store = CrystallizationInboxStore()
        store.importBundle(at: versionBumpBundle)
        guard let entry = workflowEntries(in: store.items).first else {
            return XCTFail("expected workflow entry")
        }
        let detail = CrystallizationCandidateDetailView(entry: entry, store: store)
        XCTAssertNoThrow(
            try detail.inspect().find(viewWithAccessibilityIdentifier: "crystallization.openWorkflow")
        )
        XCTAssertNoThrow(
            try detail.inspect().find(viewWithAccessibilityIdentifier: "crystallization.accept")
        )
        XCTAssertNoThrow(
            try detail.inspect().find(viewWithAccessibilityIdentifier: "crystallization.reject")
        )
        XCTAssertNoThrow(
            try detail.inspect().find(viewWithAccessibilityIdentifier: "crystallization.runShadow")
        )
    }

    func testAcceptingHidesItemFromInbox() throws {
        let projectRoot = makeTempProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let bundleParent = (projectRoot as NSString).appendingPathComponent(CrystallizationInboxStore.defaultBundleSubpath)
        try FileManager.default.createDirectory(atPath: bundleParent, withIntermediateDirectories: true)
        let copied = (bundleParent as NSString).appendingPathComponent("version-bump")
        try FileManager.default.copyItem(atPath: versionBumpBundle, toPath: copied)

        let store = CrystallizationInboxStore()
        store.configure(projectRoot: projectRoot)
        XCTAssertEqual(store.items.count, 1)

        guard let entry = workflowEntries(in: store.items).first else {
            return XCTFail("expected workflow entry")
        }
        let result = store.acceptWorkflow(entry: entry)
        XCTAssertNotNil(result)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result?.workflowDestination ?? ""))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result?.sidecarDestination ?? ""))
        XCTAssertTrue(store.items.isEmpty, "Accepted candidate should be hidden from the default view")

        // Toggling visibility brings it back so the reviewer can audit.
        store.includeHiddenDecisions = true
        store.refresh()
        XCTAssertEqual(store.items.count, 1)
    }

    func testCompositionDerivedBundleGetsCompositionChipInRow() throws {
        let store = CrystallizationInboxStore()
        store.importBundle(at: compositionBundle)
        guard let item = store.items.first else {
            return XCTFail("expected composition item")
        }
        let row = CrystallizationInboxRow(item: item, decision: nil)
        let labels = try row.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(
            labels.contains(L10n.CrystallizationReview.compositionBadge),
            "composition badge missing from row labels: \(labels)"
        )
        // Ordinary mined bundles do NOT carry the composition chip.
        let plainStore = CrystallizationInboxStore()
        plainStore.importBundle(at: versionBumpBundle)
        guard let plainItem = plainStore.items.first else {
            return XCTFail("expected version-bump item")
        }
        let plainRow = CrystallizationInboxRow(item: plainItem, decision: nil)
        let plainLabels = try plainRow.inspect()
            .findAll(ViewType.Text.self)
            .compactMap { try? $0.string() }
        XCTAssertFalse(plainLabels.contains(L10n.CrystallizationReview.compositionBadge))
    }

    func testCompositionDerivedDetailViewSurfacesOriginCardAndChildOperations() throws {
        let store = CrystallizationInboxStore()
        store.importBundle(at: compositionBundle)
        guard let entry = workflowEntries(in: store.items).first else {
            return XCTFail("expected composition workflow entry")
        }
        let detail = CrystallizationCandidateDetailView(entry: entry, store: store)
        let labels = try detail.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(labels.contains("sha256:composition-snippet"))
        XCTAssertTrue(labels.contains("sha256:composition-manifest"))
        XCTAssertTrue(labels.contains("read_file"))
        XCTAssertTrue(labels.contains("composition-run-a"))

        XCTAssertNoThrow(
            try detail.inspect()
                .find(viewWithAccessibilityIdentifier: "crystallization.compositionOrigin")
        )
        XCTAssertNoThrow(
            try detail.inspect()
                .find(viewWithAccessibilityIdentifier: "crystallization.compositionBadge")
        )
    }

    func testNonCompositionDetailViewOmitsOriginCard() throws {
        let store = CrystallizationInboxStore()
        store.importBundle(at: versionBumpBundle)
        guard let entry = workflowEntries(in: store.items).first else {
            return XCTFail("expected workflow entry")
        }
        let detail = CrystallizationCandidateDetailView(entry: entry, store: store)
        XCTAssertThrowsError(
            try detail.inspect()
                .find(viewWithAccessibilityIdentifier: "crystallization.compositionOrigin")
        )
        XCTAssertThrowsError(
            try detail.inspect()
                .find(viewWithAccessibilityIdentifier: "crystallization.compositionBadge")
        )
    }

    func testContextPackSuggestionImportsAndAccepts() throws {
        let projectRoot = makeTempProjectRoot()
        defer { try? FileManager.default.removeItem(atPath: projectRoot) }

        let store = CrystallizationInboxStore()
        store.configure(projectRoot: projectRoot)
        store.importContextPackSuggestion(at: contextPackFixture)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.items.count, 1)

        guard case .contextPack(let entry)? = store.items.first else {
            return XCTFail("expected context pack item")
        }
        let result = store.acceptContextPack(entry: entry)
        XCTAssertNotNil(result)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result?.manifestDestination ?? ""))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result?.provenanceDestination ?? ""))
        XCTAssertTrue(store.items.isEmpty)
    }

    private func makeTempProjectRoot() -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("crystallization-inbox-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func workflowEntries(in items: [CrystallizationInboxItem]) -> [CrystallizationInboxEntry] {
        items.compactMap { item in
            if case .workflow(let entry) = item { return entry }
            return nil
        }
    }
}
