import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class DashboardWidgetDraftTests: XCTestCase {
    func testWidgetDraftPersistsManifestAndAttachesRef() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["widget-card"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var draft = viewModel.makeCreateDraft(kind: .widget)
        draft.title = "Status Beam"
        draft.summary = "Live status beam widget"
        draft.widgetID = "status-beam"
        draft.widgetVersion = "1.0.0"
        draft.widgetHTML = "<p>Hello widget</p>"
        draft.widgetFallback = "Status beam offline"
        draft.widgetAllowsHostBridge = true

        XCTAssertTrue(viewModel.save(draft))

        let card = try XCTUnwrap(viewModel.document?
            .sections.first { $0.id == DashboardHomeDefaults.widgetsSectionID }?
            .cards.first
        )
        XCTAssertEqual(card.id, "widget-card")
        XCTAssertEqual(card.widgetRefs.count, 1)
        XCTAssertEqual(card.widgetRefs.first?.id, "status-beam")
        XCTAssertEqual(card.widgetRefs.first?.kind, .web)

        let manifestURL = fixture.workspace
            .appendingPathComponent(".burin/home/widgets/status-beam/manifest.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))

        let manifest = try DashboardWidgetManifestLoader.loadFromBundle(at: manifestURL)
        XCTAssertEqual(manifest.title, "Status Beam")
        XCTAssertEqual(manifest.summary, "Live status beam widget")
        XCTAssertEqual(manifest.fallback.plainText, "Status beam offline")
        XCTAssertTrue(manifest.capabilities.contains(.hostBridge))
        XCTAssertEqual(manifest.hostActions.map(\.name).sorted(), ["host.echo", "host.notify"])
        XCTAssertEqual(manifest.networkPolicy.allowedHosts, [])
    }

    func testWidgetValidationRequiresAllCoreFields() throws {
        let viewModel = makeViewModel()
        var draft = viewModel.makeCreateDraft(kind: .widget)
        draft.title = "T"
        draft.summary = "S"
        draft.widgetID = "OK1"
        draft.widgetHTML = "<p>x</p>"
        draft.widgetFallback = "fallback"
        XCTAssertNil(viewModel.validationError(for: draft))

        let requiredFields: [WritableKeyPath<DashboardCardDraft, String>] = [
            \.title, \.summary, \.widgetID, \.widgetHTML, \.widgetFallback
        ]
        for field in requiredFields {
            var invalid = draft
            invalid[keyPath: field] = ""
            XCTAssertNotNil(viewModel.validationError(for: invalid), "Missing field: \(field)")
        }
    }

    func testWidgetEditDraftHydratesFromManifest() throws {
        let fixture = try makeFixture()
        let viewModel = makeViewModel(generatedIDs: ["widget-card"])
        viewModel.configure(projectRoot: fixture.workspace.path)

        var draft = viewModel.makeCreateDraft(kind: .widget)
        draft.title = "Original"
        draft.summary = "Original summary"
        draft.widgetID = "edit-demo"
        draft.widgetHTML = "<p>original</p>"
        draft.widgetFallback = "original fallback"
        XCTAssertTrue(viewModel.save(draft))

        let card = try XCTUnwrap(viewModel.document?
            .sections.first { $0.id == DashboardHomeDefaults.widgetsSectionID }?
            .cards.first
        )
        let edit = try XCTUnwrap(viewModel.makeEditDraft(
            sectionID: DashboardHomeDefaults.widgetsSectionID,
            card: card
        ))
        XCTAssertEqual(edit.kind, .widget)
        XCTAssertEqual(edit.title, "Original")
        XCTAssertEqual(edit.widgetID, "edit-demo")
        XCTAssertEqual(edit.widgetHTML, "<p>original</p>")
        XCTAssertEqual(edit.widgetFallback, "original fallback")
    }

    private func makeViewModel(generatedIDs: [String] = []) -> DashboardViewModel {
        var ids = generatedIDs
        return DashboardViewModel(
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            idGenerator: {
                if ids.isEmpty { return UUID().uuidString }
                return ids.removeFirst()
            }
        )
    }

    private func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-dashboard-widget-draft-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }
}
