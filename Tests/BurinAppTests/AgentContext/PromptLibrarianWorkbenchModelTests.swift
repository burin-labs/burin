import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class PromptLibrarianWorkbenchModelTests: XCTestCase {
    func testReloadAcceptOptOutAndInjectionBlock() async throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.harvestConversation(.init(
            id: "conversation-1",
            tenantID: store.tenantID,
            text: "Repeated SwiftPM test context"
        ))
        try store.saveLibrary([
            PromptLibrarianFragment(
                id: "swift-tests",
                title: "Swift tests",
                body: "Use targeted swift test filters while iterating.",
                tags: ["swift"],
                support: 2
            )
        ])
        try store.replacePending([
            PromptLibrarianFragment(
                id: "ui-hotspot",
                title: "UI hotspot",
                body: "Use ViewInspector for compact UI checks.",
                tags: ["ui"],
                provenance: "kmeans",
                status: "pending_review",
                members: ["conversation-2", "conversation-3"],
                support: 2,
                tokensSaved: 80
            )
        ])

        let model = PromptLibrarianWorkbenchModel(projectRoot: fixture.workspace.path)
        try await model.reload()

        XCTAssertEqual(model.library.map(\.id), ["swift-tests"])
        XCTAssertEqual(model.pendingProposals.map(\.id), ["ui-hotspot"])
        XCTAssertEqual(model.harvestedCount, 1)
        XCTAssertEqual(model.selectedKind, .pending)

        try await model.accept(fragmentID: "ui-hotspot")
        XCTAssertTrue(model.pendingProposals.isEmpty)
        XCTAssertEqual(Set(model.library.map(\.id)), ["swift-tests", "ui-hotspot"])
        XCTAssertEqual(model.selectedKind, .library)

        try await model.setOptedOut(fragmentID: "ui-hotspot", optedOut: true)
        let accepted = try XCTUnwrap(model.library.first { $0.id == "ui-hotspot" })
        XCTAssertTrue(model.isOptedOut(accepted))

        let block = model.injectionBlock(for: accepted)
        XCTAssertTrue(block.contains(#"fragment_id="ui-hotspot""#))
        XCTAssertTrue(block.contains("Injected from 2 related past conversations"))
        XCTAssertTrue(block.contains("Use ViewInspector for compact UI checks."))
    }

    func testSavePendingEditsAndMergeIntoAcceptedFragment() async throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.saveLibrary([
            PromptLibrarianFragment(
                id: "swift-tests",
                title: "Swift tests",
                body: "Run targeted Swift tests.",
                tags: ["swift"],
                support: 2,
                tokensSaved: 30
            )
        ])
        try store.replacePending([
            PromptLibrarianFragment(
                id: "swift-ui",
                title: "Swift UI",
                body: "Check accessibility labels in ViewInspector.",
                tags: ["ui"],
                provenance: "kmeans",
                status: "pending_review",
                members: ["conversation-7", "conversation-8", "conversation-9"],
                support: 3,
                tokensSaved: 45
            )
        ])

        let model = PromptLibrarianWorkbenchModel(projectRoot: fixture.workspace.path)
        try await model.reload()
        var proposal = try XCTUnwrap(model.pendingProposals.first)
        proposal.title = "SwiftUI checks"
        proposal.tags = ["ui", "accessibility"]

        try await model.save(fragment: proposal, kind: .pending)

        let edited = try XCTUnwrap(store.loadPending().proposals.first)
        XCTAssertEqual(edited.title, "SwiftUI checks")
        XCTAssertEqual(edited.tags, ["ui", "accessibility"])

        try await model.merge(proposalID: "swift-ui", into: "swift-tests")

        XCTAssertTrue(store.loadPending().proposals.isEmpty)
        let merged = try XCTUnwrap(store.loadLibrary().first { $0.id == "swift-tests" })
        XCTAssertTrue(merged.body.contains("Run targeted Swift tests."))
        XCTAssertTrue(merged.body.contains("Check accessibility labels in ViewInspector."))
        XCTAssertEqual(merged.tags, ["accessibility", "swift", "ui"])
        XCTAssertEqual(merged.support, 5)
        XCTAssertEqual(merged.tokensSaved, 75)
    }

    private func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-prompt-librarian-workbench-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }
}
