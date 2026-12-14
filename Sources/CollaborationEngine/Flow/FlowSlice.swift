import Foundation

// MARK: - Diff hunks

public struct FlowSliceDiffLine: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case context
        case added
        case removed
    }

    public let kind: Kind
    public let text: String
    public let oldNumber: Int?
    public let newNumber: Int?

    enum CodingKeys: String, CodingKey {
        case kind
        case text
        case oldNumber = "old_number"
        case newNumber = "new_number"
    }

    public init(kind: Kind, text: String, oldNumber: Int? = nil, newNumber: Int? = nil) {
        self.kind = kind
        self.text = text
        self.oldNumber = oldNumber
        self.newNumber = newNumber
    }
}

public struct FlowSliceDiffHunk: Codable, Equatable, Sendable {
    public let oldStart: Int
    public let oldLines: Int
    public let newStart: Int
    public let newLines: Int
    public let lines: [FlowSliceDiffLine]

    enum CodingKeys: String, CodingKey {
        case oldStart = "old_start"
        case oldLines = "old_lines"
        case newStart = "new_start"
        case newLines = "new_lines"
        case lines
    }

    public init(oldStart: Int, oldLines: Int, newStart: Int, newLines: Int, lines: [FlowSliceDiffLine]) {
        self.oldStart = oldStart
        self.oldLines = oldLines
        self.newStart = newStart
        self.newLines = newLines
        self.lines = lines
    }
}

// MARK: - Atoms in a slice

/// A slice-level reference to a Flow atom along with the presentation metadata
/// needed to render it in the timeline. The full FlowAtom CRDT bytes are not
/// duplicated here; the Ship Captain emits a diff-friendly summary instead so
/// reviewers can stay in the slice surface without round-tripping to the hub.
public struct FlowSliceAtomEntry: Codable, Equatable, Sendable, Identifiable {
    public let atomId: String
    public let sequence: Int
    public let displayPath: String
    public let summary: String?
    public let principal: String
    public let persona: String
    public let agentRunId: String?
    public let toolCallId: String?
    public let traceId: String?
    public let transcriptRef: String?
    public let timestamp: String?
    public let hunks: [FlowSliceDiffHunk]

    public var id: String { atomId }

    enum CodingKeys: String, CodingKey {
        case atomId = "atom_id"
        case sequence
        case displayPath = "display_path"
        case summary
        case principal
        case persona
        case agentRunId = "agent_run_id"
        case toolCallId = "tool_call_id"
        case traceId = "trace_id"
        case transcriptRef = "transcript_ref"
        case timestamp
        case hunks
    }

    public init(
        atomId: String,
        sequence: Int,
        displayPath: String,
        summary: String? = nil,
        principal: String,
        persona: String,
        agentRunId: String? = nil,
        toolCallId: String? = nil,
        traceId: String? = nil,
        transcriptRef: String? = nil,
        timestamp: String? = nil,
        hunks: [FlowSliceDiffHunk] = []
    ) {
        self.atomId = atomId
        self.sequence = sequence
        self.displayPath = displayPath
        self.summary = summary
        self.principal = principal
        self.persona = persona
        self.agentRunId = agentRunId
        self.toolCallId = toolCallId
        self.traceId = traceId
        self.transcriptRef = transcriptRef
        self.timestamp = timestamp
        self.hunks = hunks
    }
}

// MARK: - Typed atom conflicts

public enum FlowConflictOverlapKind: Codable, Equatable, Sendable {
    case nonOverlapping
    case textRange
    case semanticIntent
    case sameSymbol
    case dependency
    case invariant
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .nonOverlapping: return "non_overlapping"
        case .textRange: return "text_range"
        case .semanticIntent: return "semantic_intent"
        case .sameSymbol: return "same_symbol"
        case .dependency: return "dependency"
        case .invariant: return "invariant"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        switch rawValue {
        case "non_overlapping": self = .nonOverlapping
        case "text_range": self = .textRange
        case "semantic", "semantic_intent": self = .semanticIntent
        case "same_symbol": self = .sameSymbol
        case "dependency": self = .dependency
        case "invariant": self = .invariant
        default: self = .unknown(rawValue)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawValue: try container.decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum FlowConflictResolutionKind: String, Codable, Equatable, Sendable, CaseIterable {
    case acceptA = "accept_a"
    case acceptB = "accept_b"
    case acceptBoth = "accept_both"
    case manualMerge = "manual_merge"
    case deferToHuman = "defer_to_human"
}

public struct FlowConflictSuggestedResolution: Codable, Equatable, Sendable, Identifiable {
    public let kind: FlowConflictResolutionKind
    public let title: String?
    public let summary: String?
    public let isRecommended: Bool

    public var id: String { "\(kind.rawValue):\(title ?? "")" }

    enum CodingKeys: String, CodingKey {
        case kind
        case title
        case summary
        case isRecommended = "is_recommended"
    }

    public init(
        kind: FlowConflictResolutionKind,
        title: String? = nil,
        summary: String? = nil,
        isRecommended: Bool = false
    ) {
        self.kind = kind
        self.title = title
        self.summary = summary
        self.isRecommended = isRecommended
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try container.decode(FlowConflictResolutionKind.self, forKey: .kind)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary)
        self.isRecommended = try container.decodeIfPresent(Bool.self, forKey: .isRecommended) ?? false
    }
}

public struct FlowConflict: Codable, Equatable, Sendable, Identifiable {
    public let conflictId: String?
    public let atomA: FlowSliceAtomEntry
    public let atomB: FlowSliceAtomEntry
    public let overlapKind: FlowConflictOverlapKind
    public let suggestedResolutions: [FlowConflictSuggestedResolution]
    public let summary: String?

    public var id: String {
        conflictId ?? "\(atomA.atomId):\(atomB.atomId):\(overlapKind.rawValue)"
    }

    enum CodingKeys: String, CodingKey {
        case conflictId = "conflict_id"
        case atomA = "atom_a"
        case atomB = "atom_b"
        case overlapKind = "overlap_kind"
        case suggestedResolutions = "suggested_resolutions"
        case summary
    }

    public init(
        conflictId: String? = nil,
        atomA: FlowSliceAtomEntry,
        atomB: FlowSliceAtomEntry,
        overlapKind: FlowConflictOverlapKind,
        suggestedResolutions: [FlowConflictSuggestedResolution] = [],
        summary: String? = nil
    ) {
        self.conflictId = conflictId
        self.atomA = atomA
        self.atomB = atomB
        self.overlapKind = overlapKind
        self.suggestedResolutions = suggestedResolutions
        self.summary = summary
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.conflictId = try container.decodeIfPresent(String.self, forKey: .conflictId)
        self.atomA = try container.decode(FlowSliceAtomEntry.self, forKey: .atomA)
        self.atomB = try container.decode(FlowSliceAtomEntry.self, forKey: .atomB)
        self.overlapKind = try container.decode(FlowConflictOverlapKind.self, forKey: .overlapKind)
        self.suggestedResolutions = try container.decodeIfPresent(
            [FlowConflictSuggestedResolution].self,
            forKey: .suggestedResolutions
        ) ?? []
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary)
    }
}

// MARK: - Invariant predicate results

public enum FlowInvariantVerdict: String, Codable, Equatable, Sendable {
    case allow
    case warn
    case block
    case requireApproval = "require_approval"
}

public enum FlowInvariantEvidence: Codable, Equatable, Sendable {
    case atom(atomId: String)
    case citation(url: String, title: String?)
    case text(message: String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case atomId = "atom_id"
        case url
        case title
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "atom":
            self = .atom(atomId: try container.decode(String.self, forKey: .atomId))
        case "citation":
            self = .citation(
                url: try container.decode(String.self, forKey: .url),
                title: try container.decodeIfPresent(String.self, forKey: .title)
            )
        case "text":
            self = .text(message: try container.decode(String.self, forKey: .message))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown FlowInvariantEvidence kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .atom(let atomId):
            try container.encode("atom", forKey: .kind)
            try container.encode(atomId, forKey: .atomId)
        case .citation(let url, let title):
            try container.encode("citation", forKey: .kind)
            try container.encode(url, forKey: .url)
            try container.encodeIfPresent(title, forKey: .title)
        case .text(let message):
            try container.encode("text", forKey: .kind)
            try container.encode(message, forKey: .message)
        }
    }
}

public struct FlowInvariantResult: Codable, Equatable, Sendable, Identifiable {
    public let predicateId: String
    public let title: String
    public let verdict: FlowInvariantVerdict
    public let message: String?
    public let evidence: [FlowInvariantEvidence]
    public let confidence: Double?
    public let directoryPath: String?
    public let archivistSourceDate: String?

    public var id: String { predicateId }

    enum CodingKeys: String, CodingKey {
        case predicateId = "predicate_id"
        case title
        case verdict
        case message
        case evidence
        case confidence
        case directoryPath = "directory_path"
        case archivistSourceDate = "archivist_source_date"
    }

    public init(
        predicateId: String,
        title: String,
        verdict: FlowInvariantVerdict,
        message: String? = nil,
        evidence: [FlowInvariantEvidence] = [],
        confidence: Double? = nil,
        directoryPath: String? = nil,
        archivistSourceDate: String? = nil
    ) {
        self.predicateId = predicateId
        self.title = title
        self.verdict = verdict
        self.message = message
        self.evidence = evidence
        self.confidence = confidence
        self.directoryPath = directoryPath
        self.archivistSourceDate = archivistSourceDate
    }
}

// MARK: - Required tests

public enum FlowSliceTestStatus: String, Codable, Equatable, Sendable {
    case pending
    case running
    case passed
    case failed
    case skipped
    case error
}

public struct FlowSliceRequiredTest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let status: FlowSliceTestStatus
    public let durationMs: Int?
    public let message: String?
    public let detailURL: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case status
        case durationMs = "duration_ms"
        case message
        case detailURL = "detail_url"
    }

    public init(
        id: String,
        name: String,
        status: FlowSliceTestStatus,
        durationMs: Int? = nil,
        message: String? = nil,
        detailURL: String? = nil
    ) {
        self.id = id
        self.name = name
        self.status = status
        self.durationMs = durationMs
        self.message = message
        self.detailURL = detailURL
    }
}

// MARK: - Approval chain

public enum FlowApprovalRole: String, Codable, Equatable, Sendable {
    case author
    case captain
    case archivist
    case fixer
    case reviewer
    case human
}

public enum FlowApprovalDecision: String, Codable, Equatable, Sendable {
    case pending
    case accepted
    case changesRequested = "changes_requested"
    case deferred
    case blocked
    case dismissed
}

public struct FlowApprovalEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let principal: String
    public let persona: String?
    public let role: FlowApprovalRole
    public let decision: FlowApprovalDecision
    public let comment: String?
    public let timestamp: String

    public init(
        id: String,
        principal: String,
        persona: String? = nil,
        role: FlowApprovalRole,
        decision: FlowApprovalDecision,
        comment: String? = nil,
        timestamp: String
    ) {
        self.id = id
        self.principal = principal
        self.persona = persona
        self.role = role
        self.decision = decision
        self.comment = comment
        self.timestamp = timestamp
    }
}

// MARK: - Receipts

public enum FlowReceiptStatus: String, Codable, Equatable, Sendable {
    case pass
    case warn
    case fail
    case info
}

public struct FlowReceipt: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let label: String
    public let status: FlowReceiptStatus
    public let summary: String?
    public let detailURL: String?
    public let timestamp: String

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case label
        case status
        case summary
        case detailURL = "detail_url"
        case timestamp
    }

    public init(
        id: String,
        kind: String,
        label: String,
        status: FlowReceiptStatus,
        summary: String? = nil,
        detailURL: String? = nil,
        timestamp: String
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.status = status
        self.summary = summary
        self.detailURL = detailURL
        self.timestamp = timestamp
    }
}

// MARK: - Slice proposal

public enum FlowSliceState: String, Codable, Equatable, Sendable {
    case proposed
    case underReview = "under_review"
    case approved
    case changesRequested = "changes_requested"
    case deferred
    case withdrawn
    case merged
    case blocked
}

public struct FlowSliceCaptainIdentity: Codable, Equatable, Sendable {
    public let principal: String
    public let persona: String
    public let agentRunId: String?

    enum CodingKeys: String, CodingKey {
        case principal
        case persona
        case agentRunId = "agent_run_id"
    }

    public init(principal: String, persona: String, agentRunId: String? = nil) {
        self.principal = principal
        self.persona = persona
        self.agentRunId = agentRunId
    }
}

public struct FlowSliceProposal: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let intentId: String?
    public let projectRoot: String?
    public let title: String
    public let summary: String?
    public let state: FlowSliceState
    public let captain: FlowSliceCaptainIdentity
    public let atoms: [FlowSliceAtomEntry]
    public let conflicts: [FlowConflict]
    public let invariants: [FlowInvariantResult]
    public let requiredTests: [FlowSliceRequiredTest]
    public let approvalChain: [FlowApprovalEntry]
    public let receipts: [FlowReceipt]
    public let createdAt: String
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case intentId = "intent_id"
        case projectRoot = "project_root"
        case title
        case summary
        case state
        case captain
        case atoms
        case conflicts
        case invariants
        case requiredTests = "required_tests"
        case approvalChain = "approval_chain"
        case receipts
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        intentId: String? = nil,
        projectRoot: String? = nil,
        title: String,
        summary: String? = nil,
        state: FlowSliceState,
        captain: FlowSliceCaptainIdentity,
        atoms: [FlowSliceAtomEntry] = [],
        conflicts: [FlowConflict] = [],
        invariants: [FlowInvariantResult] = [],
        requiredTests: [FlowSliceRequiredTest] = [],
        approvalChain: [FlowApprovalEntry] = [],
        receipts: [FlowReceipt] = [],
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.intentId = intentId
        self.projectRoot = projectRoot
        self.title = title
        self.summary = summary
        self.state = state
        self.captain = captain
        self.atoms = atoms
        self.conflicts = conflicts
        self.invariants = invariants
        self.requiredTests = requiredTests
        self.approvalChain = approvalChain
        self.receipts = receipts
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.intentId = try container.decodeIfPresent(String.self, forKey: .intentId)
        self.projectRoot = try container.decodeIfPresent(String.self, forKey: .projectRoot)
        self.title = try container.decode(String.self, forKey: .title)
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary)
        self.state = try container.decode(FlowSliceState.self, forKey: .state)
        self.captain = try container.decode(FlowSliceCaptainIdentity.self, forKey: .captain)
        self.atoms = try container.decodeIfPresent([FlowSliceAtomEntry].self, forKey: .atoms) ?? []
        self.conflicts = try container.decodeIfPresent([FlowConflict].self, forKey: .conflicts) ?? []
        self.invariants = try container.decodeIfPresent([FlowInvariantResult].self, forKey: .invariants) ?? []
        self.requiredTests = try container.decodeIfPresent(
            [FlowSliceRequiredTest].self,
            forKey: .requiredTests
        ) ?? []
        self.approvalChain = try container.decodeIfPresent([FlowApprovalEntry].self, forKey: .approvalChain) ?? []
        self.receipts = try container.decodeIfPresent([FlowReceipt].self, forKey: .receipts) ?? []
        self.createdAt = try container.decode(String.self, forKey: .createdAt)
        self.updatedAt = try container.decode(String.self, forKey: .updatedAt)
    }
}

// MARK: - Decisions emitted by the reviewer

public enum FlowSliceDecisionKind: String, Codable, Equatable, Sendable {
    case accept
    case requestChanges = "request_changes"
    case deferReview = "defer"
    case dismiss
}

public struct FlowSliceDecision: Codable, Equatable, Sendable {
    public let sliceId: String
    public let kind: FlowSliceDecisionKind
    public let comment: String?
    public let principal: String
    public let persona: String?
    public let timestamp: String

    enum CodingKeys: String, CodingKey {
        case sliceId = "slice_id"
        case kind
        case comment
        case principal
        case persona
        case timestamp
    }

    public init(
        sliceId: String,
        kind: FlowSliceDecisionKind,
        comment: String? = nil,
        principal: String,
        persona: String? = nil,
        timestamp: String = FlowProvenance.nowTimestamp()
    ) {
        self.sliceId = sliceId
        self.kind = kind
        self.comment = comment
        self.principal = principal
        self.persona = persona
        self.timestamp = timestamp
    }
}

public struct FlowConflictDecision: Codable, Equatable, Sendable {
    public let sliceId: String
    public let conflictId: String
    public let kind: FlowConflictResolutionKind
    public let comment: String?
    public let principal: String
    public let persona: String?
    public let timestamp: String

    enum CodingKeys: String, CodingKey {
        case sliceId = "slice_id"
        case conflictId = "conflict_id"
        case kind
        case comment
        case principal
        case persona
        case timestamp
    }

    public init(
        sliceId: String,
        conflictId: String,
        kind: FlowConflictResolutionKind,
        comment: String? = nil,
        principal: String,
        persona: String? = nil,
        timestamp: String = FlowProvenance.nowTimestamp()
    ) {
        self.sliceId = sliceId
        self.conflictId = conflictId
        self.kind = kind
        self.comment = comment
        self.principal = principal
        self.persona = persona
        self.timestamp = timestamp
    }
}

// MARK: - Wire envelopes (notifications hub <-> bridge)

/// `flow/slice_proposed` — Ship Captain publishes a brand-new candidate slice.
public struct FlowSliceProposedEvent: Codable, Equatable, Sendable {
    public let proposal: FlowSliceProposal
    public init(proposal: FlowSliceProposal) {
        self.proposal = proposal
    }
}

/// `flow/slice_updated` — partial update for an existing proposal. Carries the
/// full new state to keep the wire decoder simple.
public struct FlowSliceUpdatedEvent: Codable, Equatable, Sendable {
    public let proposal: FlowSliceProposal
    public init(proposal: FlowSliceProposal) {
        self.proposal = proposal
    }
}

/// `flow/slice_withdrawn` — captain pulled the proposal (e.g. composing
/// atoms invalidated it).
public struct FlowSliceWithdrawnEvent: Codable, Equatable, Sendable {
    public let sliceId: String
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case sliceId = "slice_id"
        case reason
    }

    public init(sliceId: String, reason: String? = nil) {
        self.sliceId = sliceId
        self.reason = reason
    }
}
