//
//  ProjectMemory.swift
//  BurinCore
//
//  What Burin learned about a project, read and changed through the one
//  memory owner: the `knowledge/memory` Harn pipeline over the Harn session
//  store. The IDE never reads or writes memory files itself; every surface
//  (the memory screen, the profile audit, the dashboard bulletins, context
//  readiness) goes through `ProjectMemoryClient`.
//

import Foundation

public enum AgentMemoryScope: String, CaseIterable, Codable, Sendable {
    case user
    case project
}

public enum AgentMemoryStatus: String, Codable, Sendable, CaseIterable {
    case pending
    case accepted
    case rejected
}

public enum AgentMemoryConfidence: String, CaseIterable, Codable, Sendable {
    case low
    case medium
    case high
}

public enum AgentMemoryEvidenceKind: String, CaseIterable, Codable, Sendable {
    case file
    case url
    case github
    case slack
    case harn
    case transcript
    case other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AgentMemoryEvidenceKind(rawValue: raw) ?? .other
    }
}

public struct AgentMemoryEvidence: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var kind: AgentMemoryEvidenceKind
    public var label: String?
    public var url: String?
    public var excerpt: String?

    public init(
        id: String,
        kind: AgentMemoryEvidenceKind,
        label: String? = nil,
        url: String? = nil,
        excerpt: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.url = url
        self.excerpt = excerpt
    }

    var harnValue: HarnValue {
        var object: [String: HarnValue] = ["id": .string(id), "kind": .string(kind.rawValue)]
        if let label { object["label"] = .string(label) }
        if let url { object["url"] = .string(url) }
        if let excerpt { object["excerpt"] = .string(excerpt) }
        return .dict(object)
    }
}

public enum AgentMemoryReviewFlag: String, Equatable, Sendable {
    case expired
    case reviewDue = "review_due"

    public static func of(reviewAfter: Date?, expiresAt: Date?, now: Date = Date()) -> AgentMemoryReviewFlag? {
        if let expiresAt, expiresAt <= now { return .expired }
        if let reviewAfter, reviewAfter <= now { return .reviewDue }
        return nil
    }
}

/// One session that used a memory, and whether the rule held up.
public struct ProjectMemoryUse: Decodable, Equatable, Sendable {
    public enum Verdict: String, Decodable, Sendable {
        case confirmed
        case contradicted
        case given

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Verdict(rawValue: raw) ?? .given
        }
    }

    public let sessionID: String
    public let at: String
    public let verdict: Verdict

    private enum CodingKeys: String, CodingKey {
        case sessionID = "session_id", at, verdict
    }
}

/// Where a memory came from, in the user's terms.
public enum ProjectMemoryOrigin: Equatable, Sendable {
    /// Learned from commands the agent ran (`trust: observed`).
    case learnedFromCommands
    /// Written in the user's own words (`trust: user_authored`).
    case userAuthored
    /// Suggested by the agent and reviewed by the user.
    case suggested
}

/// A memory as the `knowledge/memory` pipeline publishes it.
public struct ProjectMemory: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let scope: AgentMemoryScope
    public let text: String
    public let status: AgentMemoryStatus
    public let source: String
    public let pinned: Bool
    public let evidence: [AgentMemoryEvidence]
    public let trust: String?
    public let kind: String?
    public let command: String?
    public let useCount: Int
    public let lastUse: ProjectMemoryUse?
    public let demotedAt: String?
    public let demotedReason: String?
    public let reviewFlag: AgentMemoryReviewFlag?
    public let createdAt: String
    public let updatedAt: String

    private enum CodingKeys: String, CodingKey {
        case id, scope, text, status, source, pinned, evidence, trust, kind, command
        case useCount = "use_count", lastUse = "last_use", demotedAt = "demoted_at"
        case demotedReason = "demoted_reason", reviewFlag = "review_flag"
        case createdAt = "created_at", updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        scope = try container.decodeIfPresent(AgentMemoryScope.self, forKey: .scope) ?? .project
        text = try container.decode(String.self, forKey: .text)
        status = try container.decodeIfPresent(AgentMemoryStatus.self, forKey: .status) ?? .accepted
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? "manual"
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        evidence = try container.decodeIfPresent([AgentMemoryEvidence].self, forKey: .evidence) ?? []
        trust = try container.decodeIfPresent(String.self, forKey: .trust)
        kind = try container.decodeIfPresent(String.self, forKey: .kind)
        command = try container.decodeIfPresent(String.self, forKey: .command)
        useCount = try container.decodeIfPresent(Int.self, forKey: .useCount) ?? 0
        lastUse = try container.decodeIfPresent(ProjectMemoryUse.self, forKey: .lastUse)
        demotedAt = try container.decodeIfPresent(String.self, forKey: .demotedAt)
        demotedReason = try container.decodeIfPresent(String.self, forKey: .demotedReason)
        reviewFlag = try container.decodeIfPresent(String.self, forKey: .reviewFlag)
            .flatMap(AgentMemoryReviewFlag.init(rawValue:))
        createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }

    public var origin: ProjectMemoryOrigin {
        switch trust {
        case "observed": return .learnedFromCommands
        case "proposed": return .suggested
        default: return .userAuthored
        }
    }

    /// The session this rule cites, when it was learned from one.
    public var sourceSession: AgentMemoryEvidence? {
        evidence.first { $0.kind == .harn }
    }

    /// A demoted rule stays visible but no longer reaches the prompt.
    public var isDemoted: Bool {
        !(demotedAt ?? "").isEmpty
    }

    /// Whether this memory reaches the agent's prompt.
    public var steersAgent: Bool {
        status == .accepted && !isDemoted && reviewFlag != .expired
    }
}

/// Review metadata a surface attaches when it writes a memory down.
public struct ProjectMemoryFields: Sendable {
    public var source: String?
    public var confidence: AgentMemoryConfidence?
    public var evidence: [AgentMemoryEvidence]
    public var reviewAfter: Date?
    public var expiresAt: Date?
    public var provenanceNote: String?
    public var scopeDetail: String?

    public init(
        source: String? = nil,
        confidence: AgentMemoryConfidence? = nil,
        evidence: [AgentMemoryEvidence] = [],
        reviewAfter: Date? = nil,
        expiresAt: Date? = nil,
        provenanceNote: String? = nil,
        scopeDetail: String? = nil
    ) {
        self.source = source
        self.confidence = confidence
        self.evidence = evidence
        self.reviewAfter = reviewAfter
        self.expiresAt = expiresAt
        self.provenanceNote = provenanceNote
        self.scopeDetail = scopeDetail
    }

    var harnValue: HarnValue {
        var object: [String: HarnValue] = ["evidence": .list(evidence.map(\.harnValue))]
        let iso = ISO8601DateFormatter()
        if let source { object["source"] = .string(source) }
        if let confidence { object["confidence"] = .string(confidence.rawValue) }
        if let reviewAfter { object["reviewAfter"] = .string(iso.string(from: reviewAfter)) }
        if let expiresAt { object["expiresAt"] = .string(iso.string(from: expiresAt)) }
        if let provenanceNote { object["provenanceNote"] = .string(provenanceNote) }
        if let scopeDetail { object["scopeDetail"] = .string(scopeDetail) }
        return .dict(object)
    }
}

public struct ProjectMemoryAddResult: Equatable, Sendable {
    public let memory: ProjectMemory
    public let deduplicated: Bool

    public init(memory: ProjectMemory, deduplicated: Bool) {
        self.memory = memory
        self.deduplicated = deduplicated
    }
}

/// One `list` read. `unavailableScopes` names the stores Burin could not
/// read, so an empty `memories` never stands in for an unreadable store.
public struct ProjectMemoryListing: Equatable, Sendable {
    public let memories: [ProjectMemory]
    public let unavailableScopes: [AgentMemoryScope]
    /// Why the unavailable stores could not be read, for the user.
    public let unavailableReason: String?

    public init(
        memories: [ProjectMemory],
        unavailableScopes: [AgentMemoryScope] = [],
        unavailableReason: String? = nil
    ) {
        self.memories = memories
        self.unavailableScopes = unavailableScopes
        self.unavailableReason = unavailableReason
    }

    public var isComplete: Bool { unavailableScopes.isEmpty }
}

public enum ProjectMemoryError: LocalizedError, Equatable {
    /// The pipeline did not run or returned nothing readable.
    case unavailable
    /// The pipeline ran, but a memory store it needed could not be read.
    case storeUnavailable(String)
    /// No memory has the requested id.
    case notFound(String)
    /// The pipeline ran and refused the request.
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Burin could not reach its memory store."
        case .storeUnavailable(let message), .notFound(let message), .refused(let message):
            return message
        }
    }
}

/// The memory operations a surface performs. `ProjectMemoryClient` is the one
/// production implementation; tests substitute an in-memory one.
public protocol ProjectMemoryStoring: Sendable {
    func list() async throws -> ProjectMemoryListing
    func add(
        text: String,
        scope: AgentMemoryScope,
        status: AgentMemoryStatus,
        pinned: Bool,
        fields: ProjectMemoryFields
    ) async throws -> ProjectMemoryAddResult
    /// Delete a memory. Forgetting one that is already gone succeeds.
    func forget(id: String, scope: AgentMemoryScope) async throws
    /// Accept or reject a memory. Moving one back to pending is refused.
    func setStatus(id: String, scope: AgentMemoryScope, status: AgentMemoryStatus) async throws -> ProjectMemory
}

/// Runs the `knowledge/memory` pipeline and decodes its JSON envelope.
public struct ProjectMemoryClient: ProjectMemoryStoring {
    public static let pipelineName = "knowledge/memory"

    private let projectRoot: String
    private let userStateRoot: String
    private let extraEnvironment: [String: String]
    private let timeout: TimeInterval

    /// `userStateRoot` holds the "every project" memories. It defaults to the
    /// root agent sessions read (`AgentPipelineInput`), so this list matches
    /// the prompt.
    public init(
        projectRoot: String,
        userStateRoot: String = BurinPlatformPaths.userStateDirectory,
        extraEnvironment: [String: String] = [:],
        timeout: TimeInterval = 30
    ) {
        self.projectRoot = projectRoot
        self.userStateRoot = userStateRoot
        self.extraEnvironment = extraEnvironment
        self.timeout = timeout
    }

    /// Every memory in this project and the user's scope, newest first. A
    /// store that could not be read is named in the listing, never dropped.
    public func list() async throws -> ProjectMemoryListing {
        let envelope = try await decode(["action": .string("list")])
        let unavailable = (envelope.unavailable ?? []).compactMap(AgentMemoryScope.init(rawValue:))
        guard envelope.ok || !unavailable.isEmpty, let records = envelope.records else {
            throw envelope.failure
        }
        return ProjectMemoryListing(
            memories: records,
            unavailableScopes: unavailable,
            unavailableReason: unavailable.isEmpty ? nil : envelope.error
        )
    }

    public func add(
        text: String,
        scope: AgentMemoryScope = .project,
        status: AgentMemoryStatus = .accepted,
        pinned: Bool = false,
        fields: ProjectMemoryFields = ProjectMemoryFields()
    ) async throws -> ProjectMemoryAddResult {
        let envelope = try await run([
            "action": .string("add"),
            "text": .string(text),
            "scope": .string(scope.rawValue),
            "status": .string(status.rawValue),
            "pinned": .bool(pinned),
            "fields": fields.harnValue
        ])
        guard let memory = envelope.record else { throw ProjectMemoryError.unavailable }
        return ProjectMemoryAddResult(memory: memory, deduplicated: envelope.deduplicated ?? false)
    }

    /// Delete a memory. A forgotten rule leaves the prompt and is not
    /// re-learned. One that is already gone counts as forgotten; one in a
    /// store Burin could not read throws `.storeUnavailable`.
    public func forget(id: String, scope: AgentMemoryScope) async throws {
        do {
            _ = try await run([
                "action": .string("forget"),
                "id": .string(id),
                "scope": .string(scope.rawValue)
            ])
        } catch ProjectMemoryError.notFound {
            return
        }
    }

    public func setStatus(
        id: String,
        scope: AgentMemoryScope,
        status: AgentMemoryStatus
    ) async throws -> ProjectMemory {
        let action: String
        switch status {
        case .accepted: action = "accept"
        case .rejected: action = "reject"
        case .pending: throw ProjectMemoryError.refused("A memory cannot be moved back to pending.")
        }
        let envelope = try await run([
            "action": .string(action),
            "id": .string(id),
            "scope": .string(scope.rawValue)
        ])
        guard let memory = envelope.record else { throw ProjectMemoryError.unavailable }
        return memory
    }

    /// How Burin checks this project: one row per check, unknown ones included.
    public func checks() async throws -> [ProjectCheckRow] {
        try await runChecks(["verb": .string("list")])
    }

    /// Set the user's command for `intent`. It outranks what the repository states.
    public func setCheck(_ edit: ProjectCheckEdit) async throws -> [ProjectCheckRow] {
        try await runChecks(edit.memoryRequest)
    }

    /// Clear the user's command for `intent`, so the repository's applies again.
    public func clearCheck(intent: ProjectCheckIntent) async throws -> [ProjectCheckRow] {
        try await runChecks(["verb": .string("clear"), "intent": .string(intent.rawValue)])
    }

    private func runChecks(_ request: [String: HarnValue]) async throws -> [ProjectCheckRow] {
        var input = request
        input["action"] = .string("checks")
        let envelope = try await run(input)
        guard let checks = envelope.checks else { throw ProjectMemoryError.unavailable }
        return checks
    }

    private struct Envelope: Decodable {
        let ok: Bool
        let error: String?
        /// `not_found`, `ambiguous`, `store_unavailable`, or absent.
        let code: String?
        let unavailable: [String]?
        let records: [ProjectMemory]?
        let record: ProjectMemory?
        let deduplicated: Bool?
        let checks: [ProjectCheckRow]?

        var failure: ProjectMemoryError {
            let message = error ?? "Burin refused the memory change."
            switch code {
            case "store_unavailable": return .storeUnavailable(message)
            case "not_found": return .notFound(message)
            default: return .refused(message)
            }
        }
    }

    private func run(_ request: [String: HarnValue]) async throws -> Envelope {
        let envelope = try await decode(request)
        guard envelope.ok else { throw envelope.failure }
        return envelope
    }

    private func decode(_ request: [String: HarnValue]) async throws -> Envelope {
        var input = request
        input["output_format"] = .string("json")
        input["user_state_root"] = .string(userStateRoot)
        // The memory run is the one run allowed to write the user-scope store.
        // The grant is that store's own directory (it holds only Harn's
        // `.harn` store, lease and state), never the rest of `~/.burin`.
        try? FileManager.default.createDirectory(atPath: userStateRoot, withIntermediateDirectories: true)
        let runner = LightweightPipelineRunner(
            projectRoot: projectRoot,
            extraEnvironment: extraEnvironment,
            extraWriteRoots: [userStateRoot]
        )
        guard let raw = try? await runner.run(pipeline: Self.pipelineName, input: .dict(input), timeout: timeout),
              let data = raw.data(using: .utf8) else {
            throw ProjectMemoryError.unavailable
        }
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch {
            throw ProjectMemoryError.unavailable
        }
        return envelope
    }
}
