import Foundation
@testable import BurinApp
@testable import BurinCore

struct HomeSteelThreadInboxFixture: Decodable {
    var id: String
    var source: DashboardInboxSource
    var feedOrigin: DashboardInboxFeedOrigin
    var priority: DashboardPriority
    var summary: String
    var whyItMatters: String
    var suggestedAction: String
    var confidence: Double
    var sourceLinks: [HomeSteelThreadExternalRefFixture]
    var relatedRefs: [HomeSteelThreadRelatedRefFixture]

    func card(now: Date) -> DashboardCard {
        let refs = sourceLinks.map(\.dashboardRef)
        return DashboardCard(
            id: id,
            createdAt: now,
            updatedAt: now,
            provenance: DashboardProvenance(
                source: .system,
                summary: "Loaded from the Burin Home steel-thread fixture."
            ),
            sourceLinks: refs,
            content: .inbox(InboxCard(
                source: source,
                feedOrigin: feedOrigin,
                priority: priority,
                summary: summary,
                whyItMatters: whyItMatters,
                suggestedAction: suggestedAction,
                confidence: confidence,
                proposedActions: [
                    DashboardInboxAction(
                        id: "convert",
                        kind: .convertToTask,
                        title: "Convert to task",
                        target: refs.first
                    )
                ],
                relatedRefs: relatedRefs.map(\.dashboardRef)
            ))
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case source
        case feedOrigin = "feed_origin"
        case priority
        case summary
        case whyItMatters = "why_it_matters"
        case suggestedAction = "suggested_action"
        case confidence
        case sourceLinks = "source_links"
        case relatedRefs = "related_refs"
    }
}

struct HomeSteelThreadExternalRefFixture: Decodable {
    var id: String
    var kind: DashboardExternalRefKind
    var label: String?
    var url: String?
    var externalID: String?

    var dashboardRef: DashboardExternalRef {
        DashboardExternalRef(
            id: id,
            kind: kind,
            label: label,
            url: url,
            externalID: externalID
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case label
        case url
        case externalID = "external_id"
    }
}

struct HomeSteelThreadRelatedRefFixture: Decodable {
    var id: String
    var kind: DashboardRelatedRefKind
    var label: String?
    var url: String?
    var externalID: String?

    var dashboardRef: DashboardRelatedRef {
        DashboardRelatedRef(
            id: id,
            kind: kind,
            label: label,
            url: url,
            externalID: externalID
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case label
        case url
        case externalID = "external_id"
    }
}
