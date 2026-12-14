import Foundation

public enum DashboardTriageItemKind: String, Codable, Sendable {
    case generic
    case pullRequest = "pull_request"
    case issue
}

public enum DashboardTriageEvidenceKind: String, Codable, Sendable {
    case source
    case pullRequest = "pull_request"
    case issue
    case comment
    case commit
    case checkRun = "check_run"
    case workflowRun = "workflow_run"
    case receipt
    case other
}

public struct DashboardTriageEvidenceRef: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: DashboardTriageEvidenceKind
    public var label: String?
    public var url: String?
    public var externalID: String?
    public var excerpt: String?

    public init(
        id: String,
        kind: DashboardTriageEvidenceKind = .other,
        label: String? = nil,
        url: String? = nil,
        externalID: String? = nil,
        excerpt: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.url = url
        self.externalID = externalID
        self.excerpt = excerpt
    }

    private enum CodingKeys: String, SnakeCaseCodingKey { case id, kind, label, url, externalID, excerpt }
}

public enum DashboardTriageDriftKind: String, Codable, Sendable {
    case closeStale = "close_stale"
    case updateLabels = "update_labels"
    case trackerMismatch = "tracker_mismatch"
    case other
}

public struct DashboardTriageDriftProposal: Codable, Equatable, Sendable {
    public var kind: DashboardTriageDriftKind
    public var title: String
    public var rationale: String?
    public var proposedAction: String
    public var evidenceRefIDs: [String]
    public var requiresApproval: Bool

    public init(
        kind: DashboardTriageDriftKind,
        title: String,
        rationale: String? = nil,
        proposedAction: String,
        evidenceRefIDs: [String] = []
    ) {
        self.kind = kind
        self.title = title
        self.rationale = rationale
        self.proposedAction = proposedAction
        self.evidenceRefIDs = evidenceRefIDs
        self.requiresApproval = true
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case kind, title, rationale, proposedAction, evidenceRefIDs, requiresApproval
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decodeIfPresent(DashboardTriageDriftKind.self, forKey: .kind) ?? .other
        title = try container.decode(String.self, forKey: .title)
        rationale = try container.decodeIfPresent(String.self, forKey: .rationale)
        proposedAction = try container.decode(String.self, forKey: .proposedAction)
        evidenceRefIDs = try container.decodeIfPresent([String].self, forKey: .evidenceRefIDs) ?? []
        requiresApproval = true
    }
}

public struct DashboardTriageMetrics: Codable, Equatable, Sendable {
    public var modelTier: String?
    public var model: String?
    public var costPerItemUSD: Double?
    public var escalationRate: Double?
    public var escalated: Bool
    public var escalationReason: String?
    public var acceptanceRate: Double?
    public var overrideRate: Double?

    public init(
        modelTier: String? = nil,
        model: String? = nil,
        costPerItemUSD: Double? = nil,
        escalationRate: Double? = nil,
        escalated: Bool = false,
        escalationReason: String? = nil,
        acceptanceRate: Double? = nil,
        overrideRate: Double? = nil
    ) {
        self.modelTier = modelTier
        self.model = model
        self.costPerItemUSD = costPerItemUSD
        self.escalationRate = escalationRate
        self.escalated = escalated
        self.escalationReason = escalationReason
        self.acceptanceRate = acceptanceRate
        self.overrideRate = overrideRate
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case modelTier, model, costPerItemUSD, escalationRate, escalated, escalationReason, acceptanceRate,
            overrideRate
    }
}

public struct DashboardTriageMetadata: Codable, Equatable, Sendable {
    public var itemKind: DashboardTriageItemKind
    public var evidenceRefs: [DashboardTriageEvidenceRef]
    public var reviewerSuggestions: [String]
    public var labelSuggestions: [String]
    public var driftProposal: DashboardTriageDriftProposal?
    public var metrics: DashboardTriageMetrics?
    public var verifierStatus: String?
    public var verifierReason: String?
    public var needsReview: Bool

    public init(
        itemKind: DashboardTriageItemKind = .generic,
        evidenceRefs: [DashboardTriageEvidenceRef] = [],
        reviewerSuggestions: [String] = [],
        labelSuggestions: [String] = [],
        driftProposal: DashboardTriageDriftProposal? = nil,
        metrics: DashboardTriageMetrics? = nil,
        verifierStatus: String? = nil,
        verifierReason: String? = nil,
        needsReview: Bool? = nil
    ) {
        self.itemKind = itemKind
        self.evidenceRefs = evidenceRefs
        self.reviewerSuggestions = reviewerSuggestions
        self.labelSuggestions = labelSuggestions
        self.driftProposal = driftProposal
        self.metrics = metrics
        self.verifierStatus = verifierStatus
        self.verifierReason = verifierReason
        self.needsReview = needsReview ?? evidenceRefs.isEmpty
    }

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case itemKind, evidenceRefs, reviewerSuggestions, labelSuggestions, driftProposal, metrics,
            verifierStatus, verifierReason, needsReview
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        itemKind = try container.decodeIfPresent(DashboardTriageItemKind.self, forKey: .itemKind) ?? .generic
        evidenceRefs = try container.decodeIfPresent([DashboardTriageEvidenceRef].self, forKey: .evidenceRefs) ?? []
        reviewerSuggestions = try container.decodeIfPresent([String].self, forKey: .reviewerSuggestions) ?? []
        labelSuggestions = try container.decodeIfPresent([String].self, forKey: .labelSuggestions) ?? []
        driftProposal = try container.decodeIfPresent(DashboardTriageDriftProposal.self, forKey: .driftProposal)
        metrics = try container.decodeIfPresent(DashboardTriageMetrics.self, forKey: .metrics)
        verifierStatus = try container.decodeIfPresent(String.self, forKey: .verifierStatus)
        verifierReason = try container.decodeIfPresent(String.self, forKey: .verifierReason)
        needsReview = try container.decodeIfPresent(Bool.self, forKey: .needsReview) ?? evidenceRefs.isEmpty
    }
}
