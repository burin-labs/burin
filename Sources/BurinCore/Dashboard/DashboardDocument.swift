import Foundation

public enum DashboardExternalRefKind: String, Codable, Sendable {
    case github
    case linear
    case slack
    case harn
    case url
    case file
}

public struct DashboardExternalRef: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: DashboardExternalRefKind
    public var label: String?
    public var url: String?
    public var externalID: String?

    public init(
        id: String,
        kind: DashboardExternalRefKind,
        label: String? = nil,
        url: String? = nil,
        externalID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.url = url
        self.externalID = externalID
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, kind, label, url, externalID }
}

public enum DashboardWidgetKind: String, Codable, Sendable {
    case native
    case web
    case harn
}

public struct DashboardWidgetRef: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: DashboardWidgetKind
    public var title: String
    public var manifestPath: String?

    public init(
        id: String,
        kind: DashboardWidgetKind,
        title: String,
        manifestPath: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.manifestPath = manifestPath
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, kind, title, manifestPath }
}

public enum DashboardProvenanceSource: String, Codable, Sendable {
    case human
    case agent
    case system
    case github
    case slack
    case harn
    case widget
}

public struct DashboardProvenance: Codable, Equatable, Sendable {
    public var source: DashboardProvenanceSource
    public var actorID: String?
    public var summary: String?

    public init(
        source: DashboardProvenanceSource,
        actorID: String? = nil,
        summary: String? = nil
    ) {
        self.source = source
        self.actorID = actorID
        self.summary = summary
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case source, actorID, summary }
}

public enum DashboardTaskStatus: String, Codable, Sendable {
    case todo
    case inProgress = "in_progress"
    case blocked
    case done
    case canceled
}

public enum DashboardPriority: String, Codable, Sendable {
    case low
    case normal
    case high
    case urgent
}

public struct TaskCard: Codable, Equatable, Sendable {
    public var title: String
    public var summary: String?
    public var status: DashboardTaskStatus
    public var priority: DashboardPriority
    public var dueAt: Date?
    public var canvasID: String?
    public var notebookID: String?
    public var conversationID: String?
    public var workflowID: String?
    public var runIDs: [String]
    public var githubRefs: [DashboardExternalRef]
    public var slackRefs: [DashboardExternalRef]
    public var widgetRefs: [DashboardWidgetRef]

    public init(
        title: String,
        summary: String? = nil,
        status: DashboardTaskStatus = .todo,
        priority: DashboardPriority = .normal,
        dueAt: Date? = nil,
        canvasID: String? = nil,
        notebookID: String? = nil,
        conversationID: String? = nil,
        workflowID: String? = nil,
        runIDs: [String] = [],
        githubRefs: [DashboardExternalRef] = [],
        slackRefs: [DashboardExternalRef] = [],
        widgetRefs: [DashboardWidgetRef] = []
    ) {
        self.title = title
        self.summary = summary
        self.status = status
        self.priority = priority
        self.dueAt = dueAt
        self.canvasID = canvasID
        self.notebookID = notebookID
        self.conversationID = conversationID
        self.workflowID = workflowID
        self.runIDs = runIDs
        self.githubRefs = githubRefs
        self.slackRefs = slackRefs
        self.widgetRefs = widgetRefs
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case title, summary, status, priority, dueAt, canvasID, notebookID, conversationID, workflowID,
            runIDs, githubRefs, slackRefs, widgetRefs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        status = try container.decode(DashboardTaskStatus.self, forKey: .status)
        priority = try container.decode(DashboardPriority.self, forKey: .priority)
        dueAt = try container.decodeIfPresent(Date.self, forKey: .dueAt)
        canvasID = try container.decodeIfPresent(String.self, forKey: .canvasID)
        notebookID = try container.decodeIfPresent(String.self, forKey: .notebookID)
        conversationID = try container.decodeIfPresent(String.self, forKey: .conversationID)
        workflowID = try container.decodeIfPresent(String.self, forKey: .workflowID)
        runIDs = try container.decodeIfPresent([String].self, forKey: .runIDs) ?? []
        githubRefs = try container.decodeIfPresent([DashboardExternalRef].self, forKey: .githubRefs) ?? []
        slackRefs = try container.decodeIfPresent([DashboardExternalRef].self, forKey: .slackRefs) ?? []
        widgetRefs = try container.decodeIfPresent([DashboardWidgetRef].self, forKey: .widgetRefs) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encode(status, forKey: .status)
        try container.encode(priority, forKey: .priority)
        try container.encodeIfPresent(dueAt, forKey: .dueAt)
        try container.encodeIfPresent(canvasID, forKey: .canvasID)
        try container.encodeIfPresent(notebookID, forKey: .notebookID)
        try container.encodeIfPresent(conversationID, forKey: .conversationID)
        try container.encodeIfPresent(workflowID, forKey: .workflowID)
        try container.encode(runIDs, forKey: .runIDs)
        try container.encode(githubRefs, forKey: .githubRefs)
        try container.encode(slackRefs, forKey: .slackRefs)
        try container.encode(widgetRefs, forKey: .widgetRefs)
    }
}

public enum DashboardJobStatus: String, Codable, Sendable {
    case queued
    case running
    case blocked
    case succeeded
    case failed
    case canceled
    case unknown
}

public struct JobCard: Codable, Equatable, Sendable {
    public var title: String
    public var summary: String?
    public var status: DashboardJobStatus
    public var jobID: String?
    public var harnRunID: String?
    public var harnWorkflowID: String?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var lastHeartbeatAt: Date?

    public init(
        title: String,
        summary: String? = nil,
        status: DashboardJobStatus = .unknown,
        jobID: String? = nil,
        harnRunID: String? = nil,
        harnWorkflowID: String? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        lastHeartbeatAt: Date? = nil
    ) {
        self.title = title
        self.summary = summary
        self.status = status
        self.jobID = jobID
        self.harnRunID = harnRunID
        self.harnWorkflowID = harnWorkflowID
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.lastHeartbeatAt = lastHeartbeatAt
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case title, summary, status, jobID, harnRunID, harnWorkflowID, startedAt, finishedAt,
            lastHeartbeatAt
    }
}

public enum DashboardInboxSource: String, Codable, Sendable {
    case github
    case linear
    case slack
    case harn
    case local
    case system
}

public enum DashboardInboxFeedOrigin: String, Codable, Sendable {
    case localFixture = "local_fixture"
    case localHarn = "local_harn"
}

public enum DashboardInboxState: String, Codable, Sendable {
    case new
    case snoozed
    case dismissed
    case convertedToTask = "converted_to_task"
}

public enum DashboardInboxActionKind: String, Codable, Sendable {
    case reply
    case open
    case dismiss
    case snooze
    case convertToTask = "convert_to_task"
    case runWorkflow = "run_workflow"
}

public struct DashboardInboxAction: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: DashboardInboxActionKind
    public var title: String
    public var target: DashboardExternalRef?

    public init(
        id: String,
        kind: DashboardInboxActionKind,
        title: String,
        target: DashboardExternalRef? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.target = target
    }
}

public enum DashboardRelatedRefKind: String, Codable, Sendable {
    case source
    case repository
    case task
    case job
    case person
    case profile
    case workflow
    case run
    case issue
    case pullRequest = "pull_request"
    case commit
    case receipt
}

public struct DashboardRelatedRef: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: DashboardRelatedRefKind
    public var label: String?
    public var url: String?
    public var externalID: String?

    public init(
        id: String,
        kind: DashboardRelatedRefKind,
        label: String? = nil,
        url: String? = nil,
        externalID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.url = url
        self.externalID = externalID
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, kind, label, url, externalID }
}

public struct InboxCard: Codable, Equatable, Sendable {
    public var source: DashboardInboxSource
    public var feedOrigin: DashboardInboxFeedOrigin
    public var priority: DashboardPriority
    public var summary: String
    public var whyItMatters: String?
    public var suggestedAction: String?
    public var confidence: Double?
    public var proposedActions: [DashboardInboxAction]
    public var relatedRefs: [DashboardRelatedRef]
    public var triage: DashboardTriageMetadata?
    public var state: DashboardInboxState
    public var snoozedUntil: Date?
    public var dismissedAt: Date?
    public var convertedTaskCardID: String?

    public init(
        source: DashboardInboxSource,
        feedOrigin: DashboardInboxFeedOrigin = .localFixture,
        priority: DashboardPriority = .normal,
        summary: String,
        whyItMatters: String? = nil,
        suggestedAction: String? = nil,
        confidence: Double? = nil,
        proposedActions: [DashboardInboxAction] = [],
        relatedRefs: [DashboardRelatedRef] = [],
        triage: DashboardTriageMetadata? = nil,
        state: DashboardInboxState = .new,
        snoozedUntil: Date? = nil,
        dismissedAt: Date? = nil,
        convertedTaskCardID: String? = nil
    ) {
        self.source = source
        self.feedOrigin = feedOrigin
        self.priority = priority
        self.summary = summary
        self.whyItMatters = whyItMatters
        self.suggestedAction = suggestedAction
        self.confidence = confidence
        self.proposedActions = proposedActions
        self.relatedRefs = relatedRefs
        self.triage = triage
        self.state = state
        self.snoozedUntil = snoozedUntil
        self.dismissedAt = dismissedAt
        self.convertedTaskCardID = convertedTaskCardID
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case source, feedOrigin, priority, summary, whyItMatters, suggestedAction, confidence,
            proposedActions, relatedRefs, triage, state, snoozedUntil, dismissedAt, convertedTaskCardID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decode(DashboardInboxSource.self, forKey: .source)
        feedOrigin = try container.decodeIfPresent(DashboardInboxFeedOrigin.self, forKey: .feedOrigin) ?? .localFixture
        priority = try container.decode(DashboardPriority.self, forKey: .priority)
        summary = try container.decode(String.self, forKey: .summary)
        whyItMatters = try container.decodeIfPresent(String.self, forKey: .whyItMatters)
        suggestedAction = try container.decodeIfPresent(String.self, forKey: .suggestedAction)
        confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        proposedActions = try container.decodeIfPresent([DashboardInboxAction].self, forKey: .proposedActions) ?? []
        relatedRefs = try container.decodeIfPresent([DashboardRelatedRef].self, forKey: .relatedRefs) ?? []
        triage = try container.decodeIfPresent(DashboardTriageMetadata.self, forKey: .triage)
        state = try container.decode(DashboardInboxState.self, forKey: .state)
        snoozedUntil = try container.decodeIfPresent(Date.self, forKey: .snoozedUntil)
        dismissedAt = try container.decodeIfPresent(Date.self, forKey: .dismissedAt)
        convertedTaskCardID = try container.decodeIfPresent(String.self, forKey: .convertedTaskCardID)
    }
}

public enum DashboardReviewedRecordKind: String, Codable, Sendable {
    case userProfile = "user_profile"
    case projectProfile = "project_profile"
    case memory
    case preference
}

public struct DashboardReviewedRecordRef: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: DashboardReviewedRecordKind
    public var path: String?
    public var reviewedAt: Date

    public init(
        id: String,
        kind: DashboardReviewedRecordKind,
        path: String? = nil,
        reviewedAt: Date
    ) {
        self.id = id
        self.kind = kind
        self.path = path
        self.reviewedAt = reviewedAt
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, kind, path, reviewedAt }
}

public enum DashboardBulletinState: String, Codable, Sendable {
    case pendingReview = "pending_review"
    case accepted
    case rejected
}

public struct BulletinCard: Codable, Equatable, Sendable {
    public var title: String
    public var summary: String
    public var bullet: String?
    public var state: DashboardBulletinState
    public var memoryRecordID: String?
    /// Whether this card created `memoryRecordID`. A card that accepted a rule
    /// the user already had borrows that memory: unlinking it never forgets it.
    public var ownsMemory: Bool
    public var scope: AgentMemoryScope
    public var confidence: AgentMemoryConfidence?
    public var evidence: [AgentMemoryEvidence]
    public var reviewAfter: Date?
    public var expiresAt: Date?
    public var reviewedRecords: [DashboardReviewedRecordRef]

    public init(
        title: String,
        summary: String,
        bullet: String? = nil,
        state: DashboardBulletinState = .pendingReview,
        memoryRecordID: String? = nil,
        ownsMemory: Bool = false,
        scope: AgentMemoryScope = .project,
        confidence: AgentMemoryConfidence? = nil,
        evidence: [AgentMemoryEvidence] = [],
        reviewAfter: Date? = nil,
        expiresAt: Date? = nil,
        reviewedRecords: [DashboardReviewedRecordRef] = []
    ) {
        self.title = title
        self.summary = summary
        self.bullet = bullet
        self.state = state
        self.memoryRecordID = memoryRecordID
        self.ownsMemory = ownsMemory
        self.scope = scope
        self.confidence = confidence
        self.evidence = evidence
        self.reviewAfter = reviewAfter
        self.expiresAt = expiresAt
        self.reviewedRecords = reviewedRecords
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        summary = try container.decode(String.self, forKey: .summary)
        bullet = try container.decodeIfPresent(String.self, forKey: .bullet)
        state = try container.decodeIfPresent(DashboardBulletinState.self, forKey: .state) ?? .pendingReview
        memoryRecordID = try container.decodeIfPresent(String.self, forKey: .memoryRecordID)
        ownsMemory = try container.decodeIfPresent(Bool.self, forKey: .ownsMemory) ?? false
        scope = try container.decodeIfPresent(AgentMemoryScope.self, forKey: .scope) ?? .project
        confidence = try container.decodeIfPresent(AgentMemoryConfidence.self, forKey: .confidence)
        evidence = try container.decodeIfPresent([AgentMemoryEvidence].self, forKey: .evidence) ?? []
        reviewAfter = try container.decodeIfPresent(Date.self, forKey: .reviewAfter)
        expiresAt = try container.decodeIfPresent(Date.self, forKey: .expiresAt)
        reviewedRecords = try container.decodeIfPresent(
            [DashboardReviewedRecordRef].self,
            forKey: .reviewedRecords
        ) ?? []
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case title, summary, bullet, state, memoryRecordID, ownsMemory, scope, confidence, evidence,
            reviewAfter, expiresAt, reviewedRecords
    }
}

public struct InfoCard: Codable, Equatable, Sendable {
    public var title: String
    public var body: String
    public var detailURL: String?

    public init(title: String, body: String, detailURL: String? = nil) {
        self.title = title
        self.body = body
        self.detailURL = detailURL
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case title, body, detailURL }
}

public enum DashboardCardContent: Codable, Equatable, Sendable {
    case task(TaskCard)
    case job(JobCard)
    case inbox(InboxCard)
    case bulletin(BulletinCard)
    case info(InfoCard)

    private enum Kind: String, Codable {
        case task
        case job
        case inbox
        case bulletin
        case info
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case task
        case job
        case inbox
        case bulletin
        case info
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .task:
            self = .task(try container.decode(TaskCard.self, forKey: .task))
        case .job:
            self = .job(try container.decode(JobCard.self, forKey: .job))
        case .inbox:
            self = .inbox(try container.decode(InboxCard.self, forKey: .inbox))
        case .bulletin:
            self = .bulletin(try container.decode(BulletinCard.self, forKey: .bulletin))
        case .info:
            self = .info(try container.decode(InfoCard.self, forKey: .info))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .task(let card):
            try container.encode(Kind.task, forKey: .kind)
            try container.encode(card, forKey: .task)
        case .job(let card):
            try container.encode(Kind.job, forKey: .kind)
            try container.encode(card, forKey: .job)
        case .inbox(let card):
            try container.encode(Kind.inbox, forKey: .kind)
            try container.encode(card, forKey: .inbox)
        case .bulletin(let card):
            try container.encode(Kind.bulletin, forKey: .kind)
            try container.encode(card, forKey: .bulletin)
        case .info(let card):
            try container.encode(Kind.info, forKey: .kind)
            try container.encode(card, forKey: .info)
        }
    }
}

public struct DashboardCard: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var createdAt: Date
    public var updatedAt: Date
    public var provenance: DashboardProvenance
    public var sourceLinks: [DashboardExternalRef]
    public var widgetRefs: [DashboardWidgetRef]
    public var content: DashboardCardContent

    public init(
        id: String,
        createdAt: Date,
        updatedAt: Date,
        provenance: DashboardProvenance,
        sourceLinks: [DashboardExternalRef] = [],
        widgetRefs: [DashboardWidgetRef] = [],
        content: DashboardCardContent
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.provenance = provenance
        self.sourceLinks = sourceLinks
        self.widgetRefs = widgetRefs
        self.content = content
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case id, createdAt, updatedAt, provenance, sourceLinks, widgetRefs, content
    }
}

public struct DashboardSection: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var cards: [DashboardCard]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        cards: [DashboardCard] = [],
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.title = title
        self.cards = cards
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, title, cards, createdAt, updatedAt }
}

public struct DashboardDocument: Codable, Equatable, Identifiable, Sendable {
    public static let schemaIdentifier = "burin.home.dashboard"
    public static let supportedSchemaVersion = 1

    public var schema: String
    public var schemaVersion: Int
    public let id: String
    public var title: String
    public var sections: [DashboardSection]
    public var lastEventSequence: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        title: String = "Burin Home",
        sections: [DashboardSection] = [],
        lastEventSequence: Int = 0,
        createdAt: Date,
        updatedAt: Date,
        schema: String = DashboardDocument.schemaIdentifier,
        schemaVersion: Int = DashboardDocument.supportedSchemaVersion
    ) {
        self.schema = schema
        self.schemaVersion = schemaVersion
        self.id = id
        self.title = title
        self.sections = sections
        self.lastEventSequence = lastEventSequence
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public func applying(_ event: DashboardEvent) -> DashboardDocument {
        var copy = self
        copy.apply(event)
        return copy
    }

    public mutating func apply(_ event: DashboardEvent) {
        switch event.payload {
        case .replaceDocument(let document):
            var replacement = document
            replacement.lastEventSequence = event.sequence
            replacement.updatedAt = event.occurredAt
            self = replacement
            return
        case .upsertSection(let section):
            upsertSection(section)
        case .removeSection(let sectionID):
            sections.removeAll { $0.id == sectionID }
        case .reorderSections(let sectionIDs):
            sections = orderedItems(sections, ids: sectionIDs)
        case .upsertCard(let sectionID, let card):
            upsertCard(card, sectionID: sectionID)
        case .removeCard(let sectionID, let cardID):
            removeCard(cardID: cardID, sectionID: sectionID)
        case .reorderCards(let sectionID, let cardIDs):
            reorderCards(cardIDs, sectionID: sectionID)
        }
        lastEventSequence = event.sequence
        updatedAt = event.occurredAt
    }

    private mutating func upsertSection(_ section: DashboardSection) {
        if let index = sections.firstIndex(where: { $0.id == section.id }) {
            sections[index] = section
        } else {
            sections.append(section)
        }
    }

    private mutating func upsertCard(_ card: DashboardCard, sectionID: String) {
        guard let sectionIndex = sections.firstIndex(where: { $0.id == sectionID }) else {
            return
        }
        if let cardIndex = sections[sectionIndex].cards.firstIndex(where: { $0.id == card.id }) {
            sections[sectionIndex].cards[cardIndex] = card
        } else {
            sections[sectionIndex].cards.append(card)
        }
        sections[sectionIndex].updatedAt = card.updatedAt
    }

    private mutating func removeCard(cardID: String, sectionID: String) {
        guard let sectionIndex = sections.firstIndex(where: { $0.id == sectionID }) else {
            return
        }
        sections[sectionIndex].cards.removeAll { $0.id == cardID }
    }

    private mutating func reorderCards(_ cardIDs: [String], sectionID: String) {
        guard let sectionIndex = sections.firstIndex(where: { $0.id == sectionID }) else {
            return
        }
        sections[sectionIndex].cards = orderedItems(sections[sectionIndex].cards, ids: cardIDs)
    }

    private func orderedItems<T: Identifiable>(_ items: [T], ids: [String]) -> [T] where T.ID == String {
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let ordered = ids.compactMap { byID[$0] }
        let orderedIDs = Set(ids)
        let remaining = items.filter { !orderedIDs.contains($0.id) }
        return ordered + remaining
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, schemaVersion, id, title, sections, lastEventSequence, createdAt, updatedAt
    }
}
