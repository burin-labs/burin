//
//  LibrarianStore.swift
//  BurinCore
//
//  Typed facade in front of the AgentContext stores. The facade is
//  read-only: concrete stores keep their mutation and review APIs,
//  while consumers query records through named lanes.
//

import Foundation

/// Stable string identifier for each lane. Wire-safe rawValues match
/// the issue's lane names so future Harn callers can pass a string.
public enum LibrarianLane: String, CaseIterable, Codable, Sendable {
    case prompts
    case hypotheses
    case harnFacts = "harn_facts"
    case layeredContext = "layered_context"
}

/// One query parameter object. A nil `lane` fans out across every
/// registered lane; the registry merges results in the order
/// `LibrarianLane.allCases`.
public struct LibrarianQuery: Sendable {
    public let lane: LibrarianLane?
    public let projectRoot: String
    public let limit: Int?
    public let filter: LibrarianFilter?
    public let semantic: LibrarianSemanticQuery?

    public init(
        lane: LibrarianLane? = nil,
        projectRoot: String,
        limit: Int? = nil,
        filter: LibrarianFilter? = nil,
        semantic: LibrarianSemanticQuery? = nil
    ) {
        self.lane = lane
        self.projectRoot = projectRoot
        self.limit = limit
        self.filter = filter
        self.semantic = semantic
    }

    public var effectiveLimit: Int? {
        limit.map { max(0, $0) }
    }
}

/// A validated semantic lookup request. The boundary trims empty text and
/// clamps the score threshold, so stores never interpret malformed search
/// input differently.
public struct LibrarianSemanticQuery: Sendable, Equatable {
    public let text: String
    public let minimumSimilarity: Double

    public init?(text: String, minimumSimilarity: Double = 0) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, minimumSimilarity.isFinite else { return nil }
        self.text = normalized
        self.minimumSimilarity = min(1, max(0, minimumSimilarity))
    }
}

/// Optional filter constraints applied per-lane. Each lane interprets
/// the constraints in its own way (or ignores them when the underlying
/// record type doesn't carry the field — e.g. layered context has no
/// `status`). `nil` filter means "no filter".
///
/// The numeric mapping for record confidences is:
///   - low    → 0.3
///   - medium → 0.6
///   - high   → 0.9
/// Harn fact confidences are already doubles, prompt scores are doubles.
public struct LibrarianFilter: Sendable {
    public let tags: [String]?
    public let scope: String?
    public let status: String?
    public let minConfidence: Double?
    public let since: Date?

    public init(
        tags: [String]? = nil,
        scope: String? = nil,
        status: String? = nil,
        minConfidence: Double? = nil,
        since: Date? = nil
    ) {
        self.tags = tags
        self.scope = scope
        self.status = status
        self.minConfidence = minConfidence
        self.since = since
    }
}

/// Lightweight, BurinCore-visible mirror of an App-side `HarnProbeFact`.
/// Defined here because `LibrarianRecord` lives in BurinCore and
/// `HarnProbeFact` is BurinApp-internal. The App adapter converts.
public struct LibrarianHarnFact: Sendable, Equatable {
    public let id: String
    public let claim: String
    public let probeKind: String?
    public let command: String?
    public let storedAt: Date
    public let confidence: Double?
    public let evidence: [Evidence]

    public struct Evidence: Sendable, Equatable {
        public let id: String
        public let kind: String?
        public let ref: String?
        public let snippet: String?

        public init(id: String, kind: String? = nil, ref: String? = nil, snippet: String? = nil) {
            self.id = id
            self.kind = kind
            self.ref = ref
            self.snippet = snippet
        }
    }

    public init(
        id: String,
        claim: String,
        probeKind: String? = nil,
        command: String? = nil,
        storedAt: Date,
        confidence: Double? = nil,
        evidence: [Evidence] = []
    ) {
        self.id = id
        self.claim = claim
        self.probeKind = probeKind
        self.command = command
        self.storedAt = storedAt
        self.confidence = confidence
        self.evidence = evidence
    }
}

/// Sum type of every record kind a librarian lane can return. The
/// payload types are the existing public store record types; we do
/// not redefine them here.
public enum LibrarianRecord: Sendable {
    case prompt(PromptLibrarianFragment)
    case hypothesis(HumanHypothesisRecord)
    case harnFact(LibrarianHarnFact)
    case layeredContext(HarnContextSnapshot)

    /// The lane this record originated from. Useful when fanning out
    /// queries; lets callers re-bucket the merged result.
    public var lane: LibrarianLane {
        switch self {
        case .prompt: return .prompts
        case .hypothesis: return .hypotheses
        case .harnFact: return .harnFacts
        case .layeredContext: return .layeredContext
        }
    }

    /// The canonical "storedAt"-equivalent for each record kind. The registry
    /// uses this to apply `since:` filtering consistently after lane queries.
    public var storedAt: Date {
        switch self {
        case .prompt:
            // Prompt fragments do not carry per-fragment timestamps on disk.
            // Their store-level freshness comes from injection and harvest
            // telemetry, so per-record `since:` filters should drop them.
            return .distantPast
        case .hypothesis(let record):
            return record.updatedAt
        case .harnFact(let fact):
            return fact.storedAt
        case .layeredContext(let assembled):
            return assembled.assembledAt
        }
    }

    fileprivate var searchableText: String {
        switch self {
        case .prompt(let fragment):
            return ([fragment.title, fragment.body] + fragment.tags).joined(separator: "\n")
        case .hypothesis(let record):
            return ([record.title, record.rawNote, record.scopeValue] + record.scopeTags).joined(separator: "\n")
        case .harnFact(let fact):
            return [fact.claim, fact.probeKind, fact.command].compactMap { $0 }.joined(separator: "\n")
        case .layeredContext(let snapshot):
            return snapshot.layers.flatMap { [$0.title, $0.body] }.joined(separator: "\n")
        }
    }
}

/// One lane's contract. Implementations are tiny adapter structs in
/// each store's neighborhood; they construct the underlying store on
/// demand so the adapter itself can stay `Sendable`.
public protocol LibrarianStore: Sendable {
    var lane: LibrarianLane { get }
    func query(_ query: LibrarianQuery) -> [LibrarianRecord]
    func freshness(for projectRoot: String) -> Date?
}

/// Project-wide registry of lanes. The registry is an actor; lookup,
/// fan-out, and registration are serialized through it so concurrent
/// callers don't observe a half-built registry.
public actor LibrarianRegistry {
    private var stores: [LibrarianLane: any LibrarianStore] = [:]

    public init() {}

    /// Add or replace a lane. Registering the same lane twice is a
    /// last-writer-wins replacement — useful for tests that swap in a
    /// fake store, and harmless for production callers that always
    /// register once at startup.
    public func register(_ store: any LibrarianStore) {
        stores[store.lane] = store
    }

    /// The lane ids currently registered, in `LibrarianLane.allCases`
    /// order. Mostly for diagnostics and tests.
    public func lanes() -> [LibrarianLane] {
        LibrarianLane.allCases.filter { stores[$0] != nil }
    }

    /// Run a query. A non-nil `lane` dispatches to that lane only
    /// (returns `[]` if it's not registered). A nil `lane` fans out
    /// across every registered lane in `LibrarianLane.allCases` order
    /// and concatenates the results, applying `limit` after the merge.
    public func query(_ query: LibrarianQuery) -> [LibrarianRecord] {
        guard !query.projectRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        if let lane = query.lane {
            let storeQuery = query.semantic == nil ? query : LibrarianQuery(
                lane: lane,
                projectRoot: query.projectRoot,
                limit: nil,
                filter: query.filter,
                semantic: query.semantic
            )
            return applyPostFilters(stores[lane]?.query(storeQuery) ?? [], query: query)
        }
        var merged: [LibrarianRecord] = []
        for lane in LibrarianLane.allCases {
            guard let store = stores[lane] else { continue }
            let perLane = LibrarianQuery(
                lane: lane,
                projectRoot: query.projectRoot,
                limit: nil,
                filter: query.filter,
                semantic: query.semantic
            )
            merged.append(contentsOf: applyPostFilters(store.query(perLane), query: perLane))
        }
        if let limit = query.effectiveLimit, merged.count > limit {
            merged = Array(merged.prefix(limit))
        }
        return merged
    }

    /// Most recent `storedAt`-equivalent across every registered lane.
    /// Returns `nil` when no lane has any record for `projectRoot`.
    public func freshness(for projectRoot: String) -> Date? {
        var newest: Date?
        for lane in LibrarianLane.allCases {
            guard let store = stores[lane] else { continue }
            guard let candidate = store.freshness(for: projectRoot) else { continue }
            if let current = newest {
                if candidate > current { newest = candidate }
            } else {
                newest = candidate
            }
        }
        return newest
    }

    private func applyPostFilters(_ records: [LibrarianRecord], query: LibrarianQuery) -> [LibrarianRecord] {
        var filtered = records
        if let since = query.filter?.since {
            filtered = filtered.filter { $0.storedAt >= since }
        }
        if let semantic = query.semantic {
            filtered = filtered.compactMap { record -> (LibrarianRecord, Double)? in
                let score = TextSimilarity.cosine(semantic.text, record.searchableText)
                return score >= semantic.minimumSimilarity ? (record, score) : nil
            }.sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                if lhs.0.storedAt != rhs.0.storedAt { return lhs.0.storedAt > rhs.0.storedAt }
                return lhs.0.lane.rawValue < rhs.0.lane.rawValue
            }.map(\.0)
        }
        if let limit = query.effectiveLimit, filtered.count > limit {
            filtered = Array(filtered.prefix(limit))
        }
        return filtered
    }
}

// MARK: - Filter helpers shared by adapters

enum LibrarianFilterSupport {
    /// Map low/medium/high enum-style confidences to a numeric range
    /// for cross-lane minConfidence filtering. Matches the documented
    /// mapping on `LibrarianFilter`.
    static func numericConfidence(_ raw: String) -> Double {
        switch raw.lowercased() {
        case "low": return 0.3
        case "medium", "med": return 0.6
        case "high": return 0.9
        default: return 0.0
        }
    }

    /// Case-insensitive tag membership, so a `tags: ["api"]` filter matches a
    /// record tagged `API`.
    static func hasAnyTag(_ recordTags: [String], in filterTags: [String]) -> Bool {
        let needles = filterTags.map { $0.lowercased() }
        let haystack = Set(recordTags.map { $0.lowercased() })
        return needles.contains { haystack.contains($0) }
    }
}
