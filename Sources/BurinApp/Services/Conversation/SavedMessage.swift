import BurinCore
import Foundation

struct SavedMessage: Codable {
    let id: UUID
    let kind: String // "user", "assistant", "tool", "thinking"
    let text: String
    var origin: String?
    var stream: String?
    var toolName: String?
    var toolInput: String?
    var toolInputJson: String?
    var toolResult: String?
    var toolEndedAt: Date?
    var isToolError: Bool
    var timestamp: Date
    var canonicalNodeId: String?
    var canonicalParentId: String?
    var canonicalStatus: String?
    var canonicalReferenceIds: [String]?
    var canonicalLinkTargets: [String]?
    var historyAnchor: HarnHistoryAnchor?
    /// Caller correlation from Harn's message link, independent of row identity.
    var callerMessageId: String?
    var userTurnContent: UserTurnContent?
    /// The typed notice an entry carried (`TranscriptNoticeLevel` raw value and
    /// diagnostic code). Without it a restored failure line reads as the
    /// model's reply and loses its density class.
    var noticeLevel: String?
    var noticeCode: String?
    /// The action label a host-composed user turn shows; see `ChatEntry.displayText`.
    var displayText: String?
    /// See `ChatEntry.isUnsent`.
    var isUnsent: Bool

    init(
        id: UUID = UUID(),
        kind: String,
        text: String,
        origin: String? = nil,
        stream: String? = nil,
        toolName: String? = nil,
        toolInput: String? = nil,
        toolInputJson: String? = nil,
        toolResult: String? = nil,
        toolEndedAt: Date? = nil,
        isToolError: Bool,
        timestamp: Date,
        canonicalNodeId: String? = nil,
        canonicalParentId: String? = nil,
        canonicalStatus: String? = nil,
        canonicalReferenceIds: [String]? = nil,
        canonicalLinkTargets: [String]? = nil,
        historyAnchor: HarnHistoryAnchor? = nil,
        callerMessageId: String? = nil,
        noticeLevel: String? = nil,
        noticeCode: String? = nil,
        userTurnContent: UserTurnContent? = nil,
        displayText: String? = nil,
        isUnsent: Bool = false
    ) {
        self.displayText = displayText
        self.isUnsent = isUnsent
        self.id = id
        self.kind = kind
        self.text = text
        self.origin = origin
        self.stream = stream
        self.toolName = toolName
        self.toolInput = toolInput
        self.toolInputJson = toolInputJson
        self.toolResult = toolResult
        self.toolEndedAt = toolEndedAt
        self.isToolError = isToolError
        self.timestamp = timestamp
        self.canonicalNodeId = canonicalNodeId
        self.canonicalParentId = canonicalParentId
        self.canonicalStatus = canonicalStatus
        self.canonicalReferenceIds = canonicalReferenceIds
        self.canonicalLinkTargets = canonicalLinkTargets
        self.historyAnchor = historyAnchor
        self.callerMessageId = callerMessageId
        self.userTurnContent = userTurnContent
        self.noticeLevel = noticeLevel
        self.noticeCode = noticeCode
    }

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case text
        case origin
        case stream
        case toolName
        case toolInput
        case toolInputJson
        case toolResult
        case toolEndedAt
        case isToolError
        case timestamp
        case canonicalNodeId
        case canonicalParentId
        case canonicalStatus
        case canonicalReferenceIds
        case canonicalLinkTargets
        case historyAnchor
        case callerMessageId
        case userTurnContent
        case noticeLevel
        case noticeCode
        case displayText
        case isUnsent
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try container.decode(String.self, forKey: .kind)
        text = try container.decode(String.self, forKey: .text)
        origin = try container.decodeIfPresent(String.self, forKey: .origin)
        stream = try container.decodeIfPresent(String.self, forKey: .stream)
        toolName = try container.decodeIfPresent(String.self, forKey: .toolName)
        toolInput = try container.decodeIfPresent(String.self, forKey: .toolInput)
        toolInputJson = try container.decodeIfPresent(String.self, forKey: .toolInputJson)
        toolResult = try container.decodeIfPresent(String.self, forKey: .toolResult)
        toolEndedAt = try container.decodeIfPresent(Date.self, forKey: .toolEndedAt)
        isToolError = try container.decodeIfPresent(Bool.self, forKey: .isToolError) ?? false
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        canonicalNodeId = try container.decodeIfPresent(String.self, forKey: .canonicalNodeId)
        canonicalParentId = try container.decodeIfPresent(String.self, forKey: .canonicalParentId)
        canonicalStatus = try container.decodeIfPresent(String.self, forKey: .canonicalStatus)
        canonicalReferenceIds = try container.decodeIfPresent(
            [String].self,
            forKey: .canonicalReferenceIds
        )
        canonicalLinkTargets = try container.decodeIfPresent(
            [String].self,
            forKey: .canonicalLinkTargets
        )
        historyAnchor = try container.decodeIfPresent(HarnHistoryAnchor.self, forKey: .historyAnchor)
        callerMessageId = try container.decodeIfPresent(String.self, forKey: .callerMessageId)
        userTurnContent = try container.decodeIfPresent(UserTurnContent.self, forKey: .userTurnContent)
        noticeLevel = try container.decodeIfPresent(String.self, forKey: .noticeLevel)
        noticeCode = try container.decodeIfPresent(String.self, forKey: .noticeCode)
        displayText = try container.decodeIfPresent(String.self, forKey: .displayText)
        isUnsent = try container.decodeIfPresent(Bool.self, forKey: .isUnsent) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(origin, forKey: .origin)
        try container.encodeIfPresent(stream, forKey: .stream)
        try container.encodeIfPresent(toolName, forKey: .toolName)
        try container.encodeIfPresent(toolInput, forKey: .toolInput)
        try container.encodeIfPresent(toolInputJson, forKey: .toolInputJson)
        try container.encodeIfPresent(toolResult, forKey: .toolResult)
        try container.encodeIfPresent(toolEndedAt, forKey: .toolEndedAt)
        try container.encode(isToolError, forKey: .isToolError)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(canonicalNodeId, forKey: .canonicalNodeId)
        try container.encodeIfPresent(canonicalParentId, forKey: .canonicalParentId)
        try container.encodeIfPresent(canonicalStatus, forKey: .canonicalStatus)
        try container.encodeIfPresent(canonicalReferenceIds, forKey: .canonicalReferenceIds)
        try container.encodeIfPresent(canonicalLinkTargets, forKey: .canonicalLinkTargets)
        try container.encodeIfPresent(historyAnchor, forKey: .historyAnchor)
        try container.encodeIfPresent(callerMessageId, forKey: .callerMessageId)
        try container.encodeIfPresent(userTurnContent, forKey: .userTurnContent)
        try container.encodeIfPresent(noticeLevel, forKey: .noticeLevel)
        try container.encodeIfPresent(noticeCode, forKey: .noticeCode)
        try container.encodeIfPresent(displayText, forKey: .displayText)
        if isUnsent { try container.encode(isUnsent, forKey: .isUnsent) }
    }
}
