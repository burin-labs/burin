import Foundation

public enum DashboardActorKind: String, Codable, Sendable {
    case human
    case agent
    case system
    case widget
}

public struct DashboardEventActor: Codable, Equatable, Sendable {
    public var kind: DashboardActorKind
    public var id: String?
    public var displayName: String?

    public init(
        kind: DashboardActorKind,
        id: String? = nil,
        displayName: String? = nil
    ) {
        self.kind = kind
        self.id = id
        self.displayName = displayName
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case kind, id, displayName }
}

public enum DashboardEventPayload: Codable, Equatable, Sendable {
    case replaceDocument(DashboardDocument)
    case upsertSection(DashboardSection)
    case removeSection(sectionID: String)
    case reorderSections(sectionIDs: [String])
    case upsertCard(sectionID: String, card: DashboardCard)
    case removeCard(sectionID: String, cardID: String)
    case reorderCards(sectionID: String, cardIDs: [String])

    private enum Kind: String, Codable {
        case replaceDocument = "replace_document"
        case upsertSection = "upsert_section"
        case removeSection = "remove_section"
        case reorderSections = "reorder_sections"
        case upsertCard = "upsert_card"
        case removeCard = "remove_card"
        case reorderCards = "reorder_cards"
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case kind, document, section, sectionID, sectionIDs, card, cardID, cardIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .replaceDocument:
            self = .replaceDocument(try container.decode(DashboardDocument.self, forKey: .document))
        case .upsertSection:
            self = .upsertSection(try container.decode(DashboardSection.self, forKey: .section))
        case .removeSection:
            self = .removeSection(sectionID: try container.decode(String.self, forKey: .sectionID))
        case .reorderSections:
            self = .reorderSections(sectionIDs: try container.decode([String].self, forKey: .sectionIDs))
        case .upsertCard:
            self = .upsertCard(
                sectionID: try container.decode(String.self, forKey: .sectionID),
                card: try container.decode(DashboardCard.self, forKey: .card)
            )
        case .removeCard:
            self = .removeCard(
                sectionID: try container.decode(String.self, forKey: .sectionID),
                cardID: try container.decode(String.self, forKey: .cardID)
            )
        case .reorderCards:
            self = .reorderCards(
                sectionID: try container.decode(String.self, forKey: .sectionID),
                cardIDs: try container.decode([String].self, forKey: .cardIDs)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .replaceDocument(let document):
            try container.encode(Kind.replaceDocument, forKey: .kind)
            try container.encode(document, forKey: .document)
        case .upsertSection(let section):
            try container.encode(Kind.upsertSection, forKey: .kind)
            try container.encode(section, forKey: .section)
        case .removeSection(let sectionID):
            try container.encode(Kind.removeSection, forKey: .kind)
            try container.encode(sectionID, forKey: .sectionID)
        case .reorderSections(let sectionIDs):
            try container.encode(Kind.reorderSections, forKey: .kind)
            try container.encode(sectionIDs, forKey: .sectionIDs)
        case .upsertCard(let sectionID, let card):
            try container.encode(Kind.upsertCard, forKey: .kind)
            try container.encode(sectionID, forKey: .sectionID)
            try container.encode(card, forKey: .card)
        case .removeCard(let sectionID, let cardID):
            try container.encode(Kind.removeCard, forKey: .kind)
            try container.encode(sectionID, forKey: .sectionID)
            try container.encode(cardID, forKey: .cardID)
        case .reorderCards(let sectionID, let cardIDs):
            try container.encode(Kind.reorderCards, forKey: .kind)
            try container.encode(sectionID, forKey: .sectionID)
            try container.encode(cardIDs, forKey: .cardIDs)
        }
    }
}

public struct DashboardEvent: Codable, Equatable, Identifiable, Sendable {
    public static let schemaIdentifier = "burin.home.dashboard.event"
    public static let supportedSchemaVersion = 1

    public var schema: String
    public var schemaVersion: Int
    public let id: String
    public let documentID: String
    public let sequence: Int
    public let occurredAt: Date
    public var actor: DashboardEventActor
    public var payload: DashboardEventPayload

    public init(
        id: String,
        documentID: String,
        sequence: Int,
        occurredAt: Date,
        actor: DashboardEventActor,
        payload: DashboardEventPayload,
        schema: String = DashboardEvent.schemaIdentifier,
        schemaVersion: Int = DashboardEvent.supportedSchemaVersion
    ) {
        self.schema = schema
        self.schemaVersion = schemaVersion
        self.id = id
        self.documentID = documentID
        self.sequence = sequence
        self.occurredAt = occurredAt
        self.actor = actor
        self.payload = payload
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, schemaVersion, id, documentID, sequence, occurredAt, actor, payload
    }
}
