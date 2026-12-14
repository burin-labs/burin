import XCTest
@testable import BurinApp

@MainActor
final class SpotlightIndexingServiceTests: XCTestCase {
    func testProjectItemUsesBurinOpenDeepLink() throws {
        let item = try XCTUnwrap(
            SpotlightIndexingService.projectItem(
                path: "/tmp/demo project",
                name: "demo project",
                lastOpened: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )

        XCTAssertEqual(item.domainIdentifier, SpotlightIndexingService.projectDomain)
        XCTAssertEqual(item.title, "demo project")
        XCTAssertEqual(item.uniqueIdentifier, "burin://open?path=/tmp/demo%20project")
        XCTAssertTrue(item.keywords.contains("Burin"))
        XCTAssertTrue(item.keywords.contains("/tmp/demo project"))
    }

    func testConversationItemUsesBurinConversationDeepLink() throws {
        let id = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let conversation = SavedConversation(
            id: id,
            title: "Fix parser",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )

        let item = try XCTUnwrap(
            SpotlightIndexingService.conversationItem(conversation, projectRoot: "/tmp/demo")
        )

        XCTAssertEqual(
            item.domainIdentifier,
            SpotlightIndexingService.conversationDomain(projectRoot: "/tmp/demo")
        )
        XCTAssertEqual(item.title, "Fix parser")
        XCTAssertEqual(
            item.uniqueIdentifier,
            "burin://conversation/11111111-2222-3333-4444-555555555555?project=/tmp/demo"
        )
        XCTAssertTrue(item.contentDescription.contains("demo"))
    }

    func testServiceIndexesProjectsThroughBackend() {
        let backend = CapturingSpotlightBackend()
        let service = SpotlightIndexingService(backend: backend)
        let project = RecentProjectsManager.RecentProject(
            path: "/tmp/demo",
            name: "demo",
            lastOpened: Date(timeIntervalSince1970: 1_700_000_000),
            bookmarkData: nil
        )

        service.indexRecentProjects([project])

        XCTAssertEqual(backend.indexedItems.map(\.title), ["demo"])
    }

    func testConversationReconciliationReplacesOnlyTheProjectsDomainAndPurgesLegacyEntries() {
        let backend = CapturingSpotlightBackend()
        let service = SpotlightIndexingService(backend: backend)
        let stale = SavedConversation(
            id: UUID(uuidString: "aaaaaaaa-2222-3333-4444-555555555555")!,
            title: "Expired"
        )
        let unrelated = SavedConversation(
            id: UUID(uuidString: "bbbbbbbb-2222-3333-4444-555555555555")!,
            title: "Other project"
        )
        let conversation = SavedConversation(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            title: "Survivor"
        )
        backend.seed([
            SpotlightIndexingService.conversationItem(stale, projectRoot: "/tmp/demo")!,
            SpotlightIndexableItem(
                uniqueIdentifier: "legacy-expired",
                domainIdentifier: SpotlightIndexingService.conversationDomain,
                contentTypeIdentifier: "public.text",
                title: stale.title,
                contentDescription: "legacy",
                keywords: [],
                updatedAt: stale.updatedAt
            ),
            SpotlightIndexingService.conversationItem(unrelated, projectRoot: "/tmp/other")!
        ])

        service.reconcileConversations([conversation], projectRoot: "/tmp/demo")

        XCTAssertEqual(backend.replacements.count, 1)
        XCTAssertEqual(backend.replacements[0].items.map(\.title), ["Survivor"])
        XCTAssertEqual(
            backend.replacements[0].domains,
            [
                SpotlightIndexingService.conversationDomain(projectRoot: "/tmp/demo"),
                SpotlightIndexingService.conversationDomain
            ]
        )
        XCTAssertEqual(
            backend.indexedItems.map(\.title).sorted(),
            ["Other project", "Survivor"]
        )
    }
}

private final class CapturingSpotlightBackend: SpotlightIndexingBackend {
    private(set) var indexedItems: [SpotlightIndexableItem] = []
    private(set) var deletedIdentifiers: [String] = []
    private(set) var deletedDomains: [String] = []
    private(set) var replacements: [(items: [SpotlightIndexableItem], domains: [String])] = []

    func index(_ items: [SpotlightIndexableItem]) {
        indexedItems.append(contentsOf: items)
    }

    func seed(_ items: [SpotlightIndexableItem]) {
        index(items)
    }

    func delete(identifiers: [String]) {
        deletedIdentifiers.append(contentsOf: identifiers)
    }

    func delete(domainIdentifiers: [String]) {
        deletedDomains.append(contentsOf: domainIdentifiers)
    }

    func replace(_ items: [SpotlightIndexableItem], deletingDomainIdentifiers: [String]) {
        replacements.append((items, deletingDomainIdentifiers))
        let removedDomains = Set(deletingDomainIdentifiers)
        indexedItems.removeAll { removedDomains.contains($0.domainIdentifier) }
        index(items)
    }
}
