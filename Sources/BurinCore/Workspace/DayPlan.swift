import Foundation

// MARK: - Public data shapes

/// Risk classification for a day-plan item. Drives UI affordances —
/// the panel sorts/colors high-risk items at the top, and the planning
/// prompt asks the model to be conservative when assigning `.high`.
public enum DayPlanRiskClass: String, Codable, Sendable, CaseIterable {
    case low
    case medium
    case high

}

/// Estimated cost tier for a day-plan item. The planning UI uses this
/// to color budget chips and the transcript stores it alongside the
/// item id so we can compare estimated-vs-actual cost over time.
public enum DayPlanCostClass: String, Codable, Sendable, CaseIterable {
    case cheap
    case standard
    case expensive

}

/// Canonical execution state for a day-plan item. Raw values mirror
/// Harn's `std/plan` `PlanStepStatus` vocabulary so the IDE can round-trip a
/// `DayPlan` through a `harn.plan.v1` artifact without translation loss.
public enum DayPlanStepStatus: String, Codable, Sendable, Equatable, CaseIterable {
    case pending
    case inProgress = "in_progress"
    case completed
    case blocked
    case cancelled

    public static func tolerant(_ raw: String) -> DayPlanStepStatus {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "pending", "todo", "not_started":
            return .pending
        case "in_progress", "active", "running", "started":
            return .inProgress
        case "completed", "complete", "done":
            return .completed
        case "blocked", "waiting":
            return .blocked
        case "cancelled", "canceled", "dropped", "skipped":
            return .cancelled
        default:
            return .pending
        }
    }

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self.tolerant(rawValue)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// One actionable item inside a `DayPlan`. The `id` is stable across
/// regenerations so the IDE can preserve user notes/highlights.
public struct DayPlanItem: Codable, Sendable, Equatable {
    public let id: String
    public let root: URL
    public let fileScope: [String]
    public let riskClass: DayPlanRiskClass
    public let dependencies: [String]
    public let estimatedCostClass: DayPlanCostClass
    public let status: DayPlanStepStatus
    public let summary: String

    private enum CodingKeys: String, CodingKey {
        case id
        case root
        case fileScope
        case riskClass
        case dependencies
        case estimatedCostClass
        case status
        case summary
    }

    public init(
        id: String,
        root: URL,
        fileScope: [String],
        riskClass: DayPlanRiskClass,
        dependencies: [String],
        estimatedCostClass: DayPlanCostClass,
        status: DayPlanStepStatus = .pending,
        summary: String
    ) {
        self.id = id
        self.root = root
        self.fileScope = fileScope
        self.riskClass = riskClass
        self.dependencies = dependencies
        self.estimatedCostClass = estimatedCostClass
        self.status = status
        self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            root: try container.decode(URL.self, forKey: .root),
            fileScope: try container.decode([String].self, forKey: .fileScope),
            riskClass: try container.decode(DayPlanRiskClass.self, forKey: .riskClass),
            dependencies: try container.decode([String].self, forKey: .dependencies),
            estimatedCostClass: try container.decode(DayPlanCostClass.self, forKey: .estimatedCostClass),
            status: try container.decodeIfPresent(DayPlanStepStatus.self, forKey: .status) ?? .pending,
            summary: try container.decode(String.self, forKey: .summary)
        )
    }

    public func withStatus(_ status: DayPlanStepStatus) -> DayPlanItem {
        DayPlanItem(
            id: id,
            root: root,
            fileScope: fileScope,
            riskClass: riskClass,
            dependencies: dependencies,
            estimatedCostClass: estimatedCostClass,
            status: status,
            summary: summary
        )
    }
}

/// Plan persisted by the transcript and IDE.
public struct DayPlan: Codable, Sendable, Equatable {
    public let objective: String
    public let items: [DayPlanItem]
    public let generatedAt: Date

    public init(objective: String, items: [DayPlanItem], generatedAt: Date) {
        self.objective = objective
        self.items = items
        self.generatedAt = generatedAt
    }

    public func withItems(_ items: [DayPlanItem]) -> DayPlan {
        DayPlan(objective: objective, items: items, generatedAt: generatedAt)
    }

    public func applyingStatusUpdates(_ updates: [String: DayPlanStepStatus]) -> DayPlan? {
        guard !updates.isEmpty else { return nil }
        var changed = false
        let updatedItems = items.map { item in
            guard let status = updates[item.id], status != item.status else { return item }
            changed = true
            return item.withStatus(status)
        }
        return changed ? withItems(updatedItems) : nil
    }
}

/// Lightweight projection of one open ledger item — the composer only
/// needs identity + a short blurb to anchor the plan against in-flight
/// work. The caller flattens whatever heavy `ConversationLedgerItem`
/// shape it has down to this struct.
public struct DayPlanLedgerItem: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let scope: String?
    public let kind: String?
    public let summary: String?

    public init(
        id: String,
        title: String,
        scope: String? = nil,
        kind: String? = nil,
        summary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.scope = scope
        self.kind = kind
        self.summary = summary
    }
}
