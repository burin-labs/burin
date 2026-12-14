//
//  PromptLibrarianStore.swift
//  BurinCore
//
//  Per-repo Harn session-event projection for the Prompt Librarian.
//
//  K-means hotspot consolidation and agent-facing review mutations run in
//  Harn. Harn session events own the per-repo storage. Burin keeps the
//  Swift projection API for app/workbench UI and background harvesting:
//  harvested conversations the offline worker
//  feeds into `prompt_library_hotspots`, the accepted catalog of
//  canonical-prefix fragments rendered into every conversation start,
//  the pending-review queue surfaced to the IDE, and per-fragment
//  utility scores (injection count, override decay, opt-outs).
//
//  Tenant scoping: fragments and proposals carry a tenant id derived
//  from a stable hash of the project root path. The Harn k-means
//  worker filters on this tenant id, so even when the same Burin
//  install processes several repos, hotspots stay per-repo.
//

import Foundation
import Crypto

public struct PromptLibrarianFragment: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var body: String
    public var tags: [String]
    public var tokenBudget: Int
    public var provenance: String
    public var status: String
    public var tenantID: String?
    public var members: [String]?
    public var support: Int?
    public var tokensSaved: Int?
    public var monthlySavingsUSD: Double?
    public var score: Double?

    public init(
        id: String,
        title: String,
        body: String,
        tags: [String] = [],
        tokenBudget: Int = 0,
        provenance: String = "manual",
        status: String = "accepted",
        tenantID: String? = nil,
        members: [String]? = nil,
        support: Int? = nil,
        tokensSaved: Int? = nil,
        monthlySavingsUSD: Double? = nil,
        score: Double? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.tags = tags
        self.tokenBudget = tokenBudget == 0 ? max(1, body.count / 4) : tokenBudget
        self.provenance = provenance
        self.status = status
        self.tenantID = tenantID
        self.members = members
        self.support = support
        self.tokensSaved = tokensSaved
        self.monthlySavingsUSD = monthlySavingsUSD
        self.score = score
    }
}

public struct PromptLibrarianHarvestedConversation: Codable, Equatable, Sendable {
    public var id: String
    public var tenantID: String
    public var text: String
    public var capturedAt: Date

    public init(id: String, tenantID: String, text: String, capturedAt: Date = Date()) {
        self.id = id
        self.tenantID = tenantID
        self.text = text
        self.capturedAt = capturedAt
    }
}

public struct PromptLibrarianFragmentScore: Codable, Equatable, Sendable {
    public var injectionCount: Int
    public var overrideCount: Int
    public var lastInjectedAt: Date?
    public var score: Double

    public init(
        injectionCount: Int = 0,
        overrideCount: Int = 0,
        lastInjectedAt: Date? = nil,
        score: Double = 1.0
    ) {
        self.injectionCount = injectionCount
        self.overrideCount = overrideCount
        self.lastInjectedAt = lastInjectedAt
        self.score = score
    }
}

public struct PromptLibrarianState: Codable, Equatable, Sendable {
    public var utility: [String: PromptLibrarianFragmentScore]
    public var optedOut: [String]
    public var sessionFragments: [String: String]

    public init(
        utility: [String: PromptLibrarianFragmentScore] = [:],
        optedOut: [String] = [],
        sessionFragments: [String: String] = [:]
    ) {
        self.utility = utility
        self.optedOut = optedOut
        self.sessionFragments = sessionFragments
    }
}

public struct PromptLibrarianPending: Codable, Equatable, Sendable {
    public var generatedAt: Date
    public var proposals: [PromptLibrarianFragment]

    public init(generatedAt: Date = Date(), proposals: [PromptLibrarianFragment] = []) {
        self.generatedAt = generatedAt
        self.proposals = proposals
    }
}

public enum PromptLibrarianStoreError: LocalizedError, Equatable {
    case emptyWorkspaceRoot
    case invalidFragmentID(String)
    case proposalNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .emptyWorkspaceRoot:
            return "Workspace root was empty."
        case .invalidFragmentID(let id):
            return "Prompt librarian fragment id contains unsupported characters: '\(id)'."
        case .proposalNotFound(let id):
            return "Pending proposal '\(id)' not found."
        }
    }
}

public final class PromptLibrarianStore {

    /// Maximum number of harvested conversations retained on disk. The
    /// Harn k-means worker reads them as input; older ones are dropped
    /// FIFO so a long-lived install doesn't grow this unbounded.
    public static let transcriptCap: Int = 200

    /// Score floor below which `evictBelowFloor()` removes fragments.
    /// A sustained pattern of overrides (each `recordOverride` cuts
    /// score by half) drives a fragment from 1.0 to ~0.06 in four
    /// strikes — well below this floor.
    public static let evictionFloor: Double = 0.1

    private let projectRoot: String
    private let fileManager: FileManager
    private let projectURL: URL
    private let directoryURL: URL
    private typealias FragmentMutation = AgentContextCollectionMutation<PromptLibrarianFragment>
    private typealias HarvestMutation = AgentContextCollectionMutation<PromptLibrarianHarvestedConversation>
    private typealias PendingMutation = AgentContextValueMutation<PromptLibrarianPending>
    private typealias StateMutation = AgentContextValueMutation<PromptLibrarianState>

    public init(
        projectRoot: String,
        fileManager: FileManager = .default
    ) throws {
        let trimmed = projectRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "." else {
            throw PromptLibrarianStoreError.emptyWorkspaceRoot
        }
        let rootURL = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
        self.projectRoot = rootURL.path
        self.fileManager = fileManager
        self.projectURL = rootURL
        self.directoryURL = rootURL
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("agent-context", isDirectory: true)
    }

    // MARK: - Public surface

    public var libraryPath: String { libraryLog.eventsFileURL.path }
    public var directoryPath: String { directoryURL.path }

    /// Stable per-repo tenant id derived from the absolute project root
    /// path. Used by the Harn k-means worker to scope clustering so
    /// hotspots from project A never leak into project B.
    public var tenantID: String {
        let normalized = (projectRoot as NSString).standardizingPath
        let digest = SHA256.hash(data: normalized.data(using: .utf8) ?? Data())
        let hex = digest.hexEncodedString()
        return "burin-\(hex.prefix(12))"
    }

    public func loadLibrary() -> [PromptLibrarianFragment] {
        AgentContextProjectionLog<FragmentMutation>.projectCollection(
            libraryLog.readPayloads(),
            key: \.id,
            sort: { $0.id < $1.id }
        )
    }

    public func saveLibrary(_ fragments: [PromptLibrarianFragment]) throws {
        _ = try libraryLog.append(.replace(fragments))
    }

    /// Append a harvested conversation. Writes are FIFO-capped at
    /// `transcriptCap` records so the offline worker stays bounded.
    /// Same-id replays overwrite in place — the IDE re-emits when a
    /// session resumes, and we want one row per conversation.
    public func harvestConversation(_ record: PromptLibrarianHarvestedConversation) throws {
        var existing = loadHarvestedConversations()
        if let index = existing.firstIndex(where: { $0.id == record.id }) {
            existing[index] = record
        } else {
            existing.append(record)
        }
        let overflow = max(0, existing.count - Self.transcriptCap)
        let dropIDs = existing.prefix(overflow).map(\.id)
        _ = try harvestedLog.append(.upsert(record), now: record.capturedAt)
        for id in dropIDs {
            _ = try harvestedLog.append(.delete(id: id), now: record.capturedAt)
        }
    }

    public func loadHarvestedConversations() -> [PromptLibrarianHarvestedConversation] {
        AgentContextProjectionLog<HarvestMutation>.projectCollection(
            harvestedLog.readPayloads(),
            key: \.id,
            sort: { $0.capturedAt < $1.capturedAt }
        )
    }

    public func wipeHarvested() throws {
        _ = try harvestedLog.append(.clear())
    }

    public func loadPending() -> PromptLibrarianPending {
        AgentContextProjectionLog<PendingMutation>.projectValue(
            pendingLog.readLastPayload().map { [$0] } ?? [],
            default: PromptLibrarianPending(proposals: [])
        )
    }

    public func replacePending(_ proposals: [PromptLibrarianFragment], generatedAt: Date = Date()) throws {
        let pending = PromptLibrarianPending(generatedAt: generatedAt, proposals: proposals)
        _ = try pendingLog.append(.replace(pending), now: generatedAt)
    }

    @discardableResult
    public func acceptProposal(id: String) throws -> PromptLibrarianFragment {
        try validateID(id)
        var pending = loadPending()
        guard let index = pending.proposals.firstIndex(where: { $0.id == id }) else {
            throw PromptLibrarianStoreError.proposalNotFound(id)
        }
        var fragment = pending.proposals.remove(at: index)
        fragment.status = "accepted"
        try replacePending(pending.proposals, generatedAt: pending.generatedAt)
        var library = loadLibrary().filter { $0.id != id }
        library.append(fragment)
        try saveLibrary(library)
        return fragment
    }

    public func rejectProposal(id: String) throws {
        try validateID(id)
        var pending = loadPending()
        guard pending.proposals.contains(where: { $0.id == id }) else {
            throw PromptLibrarianStoreError.proposalNotFound(id)
        }
        pending.proposals.removeAll { $0.id == id }
        try replacePending(pending.proposals, generatedAt: pending.generatedAt)
    }

    // MARK: - State (utility scoring + opt-outs)

    public func loadState() -> PromptLibrarianState {
        AgentContextProjectionLog<StateMutation>.projectValue(
            stateLog.readLastPayload().map { [$0] } ?? [],
            default: PromptLibrarianState()
        )
    }

    public func saveState(_ state: PromptLibrarianState) throws {
        _ = try stateLog.append(.replace(state))
    }

    @discardableResult
    public func recordOverride(fragmentID: String) throws -> PromptLibrarianFragmentScore {
        try validateID(fragmentID)
        var state = loadState()
        var utility = state.utility[fragmentID] ?? PromptLibrarianFragmentScore()
        utility.overrideCount += 1
        utility.score *= 0.5
        state.utility[fragmentID] = utility
        try saveState(state)
        return utility
    }

    public func setOptedOut(fragmentID: String, optedOut: Bool) throws {
        try validateID(fragmentID)
        var state = loadState()
        if optedOut {
            if !state.optedOut.contains(fragmentID) {
                state.optedOut.append(fragmentID)
            }
        } else {
            state.optedOut.removeAll { $0 == fragmentID }
        }
        try saveState(state)
    }

    /// Drop fragments whose utility score has decayed below
    /// `evictionFloor` and remove them from the accepted library projection. Returns
    /// the ids that were evicted so callers (CLI / IDE) can surface
    /// the change.
    @discardableResult
    public func evictBelowFloor(_ floor: Double = PromptLibrarianStore.evictionFloor) throws -> [String] {
        let state = loadState()
        let library = loadLibrary()
        let evictIDs: [String] = library.compactMap { fragment in
            guard let utility = state.utility[fragment.id] else { return nil }
            return utility.score < floor ? fragment.id : nil
        }
        guard !evictIDs.isEmpty else { return [] }
        let kept = library.filter { !evictIDs.contains($0.id) }
        try saveLibrary(kept)
        return evictIDs
    }

    // MARK: - Export / wipe

    public func exportLibraryAsJSONL() throws -> String {
        let fragments = loadLibrary()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var lines: [String] = []
        for fragment in fragments {
            let data = try encoder.encode(fragment)
            if let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    public func wipeAll() throws {
        for url in [libraryLog.eventsFileURL, harvestedLog.eventsFileURL, pendingLog.eventsFileURL, stateLog.eventsFileURL]
            where fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    // MARK: - Helpers

    private func validateID(_ id: String) throws {
        guard id.range(of: #"^[A-Za-z0-9_.\-]+$"#, options: .regularExpression) != nil else {
            throw PromptLibrarianStoreError.invalidFragmentID(id)
        }
    }

    private var libraryLog: AgentContextProjectionLog<FragmentMutation> {
        eventLog(session: "library", kind: .custom("LibrarianEntry"), tags: ["library"])
    }

    private var harvestedLog: AgentContextProjectionLog<HarvestMutation> {
        eventLog(session: "harvested", kind: .custom("LibrarianEntry"), tags: ["harvested"])
    }

    private var pendingLog: AgentContextProjectionLog<PendingMutation> {
        eventLog(session: "pending", kind: .custom("LibrarianEntry"), tags: ["pending"])
    }

    private var stateLog: AgentContextProjectionLog<StateMutation> {
        eventLog(session: "state", kind: .custom("LibrarianEntry"), tags: ["state"])
    }

    private func eventLog<Payload: Codable & Sendable>(
        session: String,
        kind: AgentContextEventKind,
        tags: [String]
    ) -> AgentContextProjectionLog<Payload> {
        AgentContextProjectionLog(
            root: projectURL,
            sessionID: "burin.agent_context.prompt_librarian.\(session)",
            kind: kind,
            tenantID: tenantID,
            tags: ["agent_context", "prompt_librarian"] + tags,
            fileManager: fileManager
        )
    }
}
