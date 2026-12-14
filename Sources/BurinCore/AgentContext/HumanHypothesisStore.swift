//
//  HumanHypothesisStore.swift
//  BurinCore
//
//  Harn-session-backed human hypotheses for deterministic context assembly.
//  These records are expert priors that agents must verify, not memories
//  that can be asserted as facts.
//

import Foundation

public enum HumanHypothesisScopeKind: String, CaseIterable, Codable, Sendable {
    case tenant
    case team
    case repo
    case file
    case branch
    case service
    case incident
    case ticket
    case oncallWeek = "oncall_week"
    case workflow
    case customer
    case tag

    public var displayName: String {
        switch self {
        case .oncallWeek:
            return "Oncall Week"
        default:
            return rawValue.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

public enum HumanHypothesisConfidence: String, CaseIterable, Codable, Sendable {
    case low
    case medium
    case high
}

public enum HumanHypothesisStatus: String, CaseIterable, Codable, Sendable {
    case active
    case verifying
    case confirmed
    case disproven
    case stale
    case archived
}

public enum HumanHypothesisRiskLevel: String, CaseIterable, Codable, Sendable {
    case low
    case medium
    case high
}

public enum HumanHypothesisPrivacy: String, CaseIterable, Codable, Sendable {
    case `public`
    case `internal`
    case confidential
    case restricted

    public var displayName: String { rawValue.capitalized }
}

public enum HumanHypothesisDestination: String, CaseIterable, Codable, Sendable {
    case localOnly = "local_only"
    case repoContextPackCandidate = "repo_context_pack_candidate"

    public var displayName: String {
        switch self {
        case .localOnly: return "Local Only"
        case .repoContextPackCandidate: return "Repo Context Candidate"
        }
    }
}

public enum HumanHypothesisOutcome: String, CaseIterable, Codable, Sendable {
    case confirmed
    case disproven
    case unresolved
}

public struct HumanHypothesisSourceReference: Codable, Equatable, Sendable {
    public var kind: String
    public var label: String?
    public var path: String?
    public var line: Int?
    public var endLine: Int?
    public var conversationEntryID: String?
    public var selectedText: String?
    public var url: String?

    public init(
        kind: String,
        label: String? = nil,
        path: String? = nil,
        line: Int? = nil,
        endLine: Int? = nil,
        conversationEntryID: String? = nil,
        selectedText: String? = nil,
        url: String? = nil
    ) {
        self.kind = kind
        self.label = label
        self.path = path
        self.line = line
        self.endLine = endLine
        self.conversationEntryID = conversationEntryID
        self.selectedText = selectedText
        self.url = url
    }
}

public struct HumanHypothesisEvidence: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var outcome: HumanHypothesisOutcome
    public var summary: String
    public var source: HumanHypothesisSourceReference?
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        outcome: HumanHypothesisOutcome,
        summary: String,
        source: HumanHypothesisSourceReference? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.outcome = outcome
        self.summary = summary
        self.source = source
        self.createdAt = createdAt
    }
}

public struct HumanHypothesisRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var rawNote: String
    public var author: String
    public var scopeKind: HumanHypothesisScopeKind
    public var scopeValue: String
    public var scopeTags: [String]
    public var confidence: HumanHypothesisConfidence
    public var status: HumanHypothesisStatus
    public var checkbackAt: Date?
    public var expiresAt: Date?
    public var suggestedVerificationSteps: [String]
    public var suggestedTools: [String]
    public var riskLevel: HumanHypothesisRiskLevel
    public var privacyClassification: HumanHypothesisPrivacy
    public var destination: HumanHypothesisDestination
    public var source: HumanHypothesisSourceReference?
    public var evidence: [HumanHypothesisEvidence]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        rawNote: String,
        author: String,
        scopeKind: HumanHypothesisScopeKind,
        scopeValue: String,
        scopeTags: [String] = [],
        confidence: HumanHypothesisConfidence = .medium,
        status: HumanHypothesisStatus = .active,
        checkbackAt: Date? = nil,
        expiresAt: Date? = nil,
        suggestedVerificationSteps: [String] = [],
        suggestedTools: [String] = [],
        riskLevel: HumanHypothesisRiskLevel = .medium,
        privacyClassification: HumanHypothesisPrivacy = .internal,
        destination: HumanHypothesisDestination = .localOnly,
        source: HumanHypothesisSourceReference? = nil,
        evidence: [HumanHypothesisEvidence] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.rawNote = rawNote
        self.author = author
        self.scopeKind = scopeKind
        self.scopeValue = scopeValue
        self.scopeTags = scopeTags
        self.confidence = confidence
        self.status = status
        self.checkbackAt = checkbackAt
        self.expiresAt = expiresAt
        self.suggestedVerificationSteps = suggestedVerificationSteps
        self.suggestedTools = suggestedTools
        self.riskLevel = riskLevel
        self.privacyClassification = privacyClassification
        self.destination = destination
        self.source = source
        self.evidence = evidence
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct HumanHypothesisDraft: Equatable, Sendable {
    public var title: String
    public var rawNote: String
    public var author: String
    public var scopeKind: HumanHypothesisScopeKind
    public var scopeValue: String
    public var scopeTags: [String]
    public var confidence: HumanHypothesisConfidence
    public var checkbackAt: Date?
    public var expiresAt: Date?
    public var suggestedVerificationSteps: [String]
    public var suggestedTools: [String]
    public var riskLevel: HumanHypothesisRiskLevel
    public var privacyClassification: HumanHypothesisPrivacy
    public var destination: HumanHypothesisDestination
    public var source: HumanHypothesisSourceReference?

    public init(
        title: String = "",
        rawNote: String = "",
        author: String = "",
        scopeKind: HumanHypothesisScopeKind = .repo,
        scopeValue: String = "",
        scopeTags: [String] = [],
        confidence: HumanHypothesisConfidence = .medium,
        checkbackAt: Date? = nil,
        expiresAt: Date? = nil,
        suggestedVerificationSteps: [String] = [],
        suggestedTools: [String] = [],
        riskLevel: HumanHypothesisRiskLevel = .medium,
        privacyClassification: HumanHypothesisPrivacy = .internal,
        destination: HumanHypothesisDestination = .localOnly,
        source: HumanHypothesisSourceReference? = nil
    ) {
        self.title = title
        self.rawNote = rawNote
        self.author = author
        self.scopeKind = scopeKind
        self.scopeValue = scopeValue
        self.scopeTags = scopeTags
        self.confidence = confidence
        self.checkbackAt = checkbackAt
        self.expiresAt = expiresAt
        self.suggestedVerificationSteps = suggestedVerificationSteps
        self.suggestedTools = suggestedTools
        self.riskLevel = riskLevel
        self.privacyClassification = privacyClassification
        self.destination = destination
        self.source = source
    }

    public func record(now: Date = Date()) throws -> HumanHypothesisRecord {
        let normalizedTitle = Self.normalizeText(title)
        let normalizedNote = Self.normalizeText(rawNote)
        let normalizedScopeValue = Self.normalizeText(scopeValue)
        guard !normalizedNote.isEmpty else { throw HumanHypothesisStoreError.emptyRawNote }
        guard !normalizedScopeValue.isEmpty else { throw HumanHypothesisStoreError.emptyScope }
        let resolvedTitle = normalizedTitle.isEmpty
            ? String(normalizedNote.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
            : normalizedTitle
        let resolvedAuthor = Self.normalizeText(author).isEmpty ? "burin-user" : Self.normalizeText(author)
        return HumanHypothesisRecord(
            title: resolvedTitle,
            rawNote: normalizedNote,
            author: resolvedAuthor,
            scopeKind: scopeKind,
            scopeValue: normalizedScopeValue,
            scopeTags: Self.normalizedList(scopeTags),
            confidence: confidence,
            status: .active,
            checkbackAt: checkbackAt,
            expiresAt: expiresAt,
            suggestedVerificationSteps: Self.normalizedList(suggestedVerificationSteps),
            suggestedTools: Self.normalizedList(suggestedTools),
            riskLevel: riskLevel,
            privacyClassification: privacyClassification,
            destination: destination,
            source: source,
            createdAt: now,
            updatedAt: now
        )
    }

    public static func normalizedList(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var output: [String] = []
        for value in values {
            let normalized = normalizeText(value)
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            output.append(normalized)
        }
        return output
    }

    public static func normalizeText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

public enum HumanHypothesisStoreError: LocalizedError, Equatable {
    case emptyWorkspaceRoot
    case emptyRawNote
    case emptyScope
    case invalidID(String)
    case missingRecord(String)
    case pathOutsideRoot(path: String, root: String)

    public var errorDescription: String? {
        switch self {
        case .emptyWorkspaceRoot:
            return "Workspace root was empty."
        case .emptyRawNote:
            return "Hypothesis note was empty."
        case .emptyScope:
            return "Hypothesis scope was empty."
        case .invalidID(let id):
            return "Hypothesis id contains unsupported characters: '\(id)'."
        case .missingRecord(let id):
            return "Hypothesis not found: \(id)."
        case .pathOutsideRoot(let path, let root):
            return "Hypothesis path '\(path)' is outside root '\(root)'."
        }
    }
}

public final class HumanHypothesisStore {
    private let fileManager: FileManager
    private typealias HypothesisMutation = AgentContextCollectionMutation<HumanHypothesisRecord>

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func listHypotheses(workspaceRoot: String) throws -> [HumanHypothesisRecord] {
        let root = try hypothesesRoot(workspaceRoot: workspaceRoot)
        return AgentContextProjectionLog<HypothesisMutation>.projectCollection(
            hypothesisLog(root: root).readPayloads(),
            key: \.id,
            sort: Self.sortRecords
        )
    }

    public func listHypotheses(
        workspaceRoot: String,
        status: HumanHypothesisStatus
    ) throws -> [HumanHypothesisRecord] {
        try listHypotheses(workspaceRoot: workspaceRoot).filter { $0.status == status }
    }

    public func create(
        _ draft: HumanHypothesisDraft,
        workspaceRoot: String,
        now: Date = Date()
    ) throws -> HumanHypothesisRecord {
        let record = try draft.record(now: now)
        try save(record, workspaceRoot: workspaceRoot)
        return record
    }

    public func save(_ record: HumanHypothesisRecord, workspaceRoot: String) throws {
        try validateID(record.id)
        let root = try hypothesesRoot(workspaceRoot: workspaceRoot)
        _ = try hypothesisLog(root: root).append(.upsert(record), now: record.updatedAt)
    }

    public func delete(id: String, workspaceRoot: String) throws {
        try validateID(id)
        let root = try hypothesesRoot(workspaceRoot: workspaceRoot)
        _ = try hypothesisLog(root: root).append(.delete(id: id))
    }

    public func setStatus(
        id: String,
        status: HumanHypothesisStatus,
        workspaceRoot: String,
        evidence: HumanHypothesisEvidence? = nil,
        now: Date = Date()
    ) throws -> HumanHypothesisRecord {
        var record = try record(id: id, workspaceRoot: workspaceRoot)
        record.status = status
        if let evidence {
            record.evidence.append(evidence)
        }
        record.updatedAt = now
        try save(record, workspaceRoot: workspaceRoot)
        return record
    }

    public func addEvidence(
        id: String,
        evidence: HumanHypothesisEvidence,
        workspaceRoot: String,
        now: Date = Date()
    ) throws -> HumanHypothesisRecord {
        var record = try record(id: id, workspaceRoot: workspaceRoot)
        record.evidence.append(evidence)
        record.updatedAt = now
        try save(record, workspaceRoot: workspaceRoot)
        return record
    }

    public func relevantHypotheses(
        workspaceRoot: String,
        task: String = "",
        activeFilePaths: [String] = [],
        maxCount: Int = 8,
        now: Date = Date()
    ) throws -> [HumanHypothesisRecord] {
        try Self.relevantHypotheses(
            records: listHypotheses(workspaceRoot: workspaceRoot),
            workspaceRoot: workspaceRoot,
            task: task,
            activeFilePaths: activeFilePaths,
            maxCount: maxCount,
            now: now
        )
    }

    public func renderPromptBlock(
        workspaceRoot: String,
        task: String = "",
        activeFilePaths: [String] = [],
        maxCount: Int = 8,
        now: Date = Date()
    ) throws -> String {
        try Self.renderPromptBlock(
            records: listHypotheses(workspaceRoot: workspaceRoot),
            workspaceRoot: workspaceRoot,
            task: task,
            activeFilePaths: activeFilePaths,
            maxCount: maxCount,
            now: now
        )
    }

    public static func relevantHypotheses(
        records: [HumanHypothesisRecord],
        workspaceRoot: String,
        task: String = "",
        activeFilePaths: [String] = [],
        maxCount: Int = 8,
        now: Date = Date()
    ) -> [HumanHypothesisRecord] {
        let relevant = records.sorted(by: sortRecords).filter { record in
            switch record.status {
            case .active, .verifying, .stale:
                return isRelevant(
                    record,
                    workspaceRoot: workspaceRoot,
                    task: task,
                    activeFilePaths: activeFilePaths,
                    now: now
                )
            case .confirmed, .disproven, .archived:
                return false
            }
        }
        return Array(relevant.prefix(max(0, maxCount)))
    }

    public static func renderPromptBlock(
        records: [HumanHypothesisRecord],
        workspaceRoot: String,
        task: String = "",
        activeFilePaths: [String] = [],
        maxCount: Int = 8,
        now: Date = Date()
    ) -> String {
        let records = relevantHypotheses(
            records: records,
            workspaceRoot: workspaceRoot,
            task: task,
            activeFilePaths: activeFilePaths,
            maxCount: maxCount,
            now: now
        )
        guard !records.isEmpty else { return "" }
        var lines = [
            "Human hypotheses are unverified expert priors. Verify before relying on them; cite the hypothesis id when used."
        ]
        lines.append(contentsOf: records.map { Self.promptLine(for: $0, now: now) })
        return lines.joined(separator: "\n")
    }

    public func hypothesesRoot(workspaceRoot: String) throws -> URL {
        let trimmedRoot = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoot.isEmpty else {
            throw HumanHypothesisStoreError.emptyWorkspaceRoot
        }
        let workspaceURL = Self.normalizedURL(for: trimmedRoot)
        let root = workspaceURL
        guard PathScope.contains(path: root.path, in: workspaceURL.path) else {
            throw HumanHypothesisStoreError.pathOutsideRoot(path: root.path, root: workspaceURL.path)
        }
        return root
    }

    private func record(id: String, workspaceRoot: String) throws -> HumanHypothesisRecord {
        guard let record = try listHypotheses(workspaceRoot: workspaceRoot).first(where: { $0.id == id }) else {
            throw HumanHypothesisStoreError.missingRecord(id)
        }
        return record
    }

    private func validateID(_ id: String) throws {
        guard id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw HumanHypothesisStoreError.invalidID(id)
        }
    }

    private func hypothesisLog(root: URL) -> AgentContextProjectionLog<HypothesisMutation> {
        AgentContextProjectionLog(
            root: root,
            sessionID: "burin.agent_context.hypotheses",
            kind: .hypothesis,
            tags: ["agent_context", "hypothesis"],
            fileManager: fileManager
        )
    }

    private static func isRelevant(
        _ record: HumanHypothesisRecord,
        workspaceRoot: String,
        task: String,
        activeFilePaths: [String],
        now: Date
    ) -> Bool {
        if let expiresAt = record.expiresAt, expiresAt <= now {
            return false
        }
        if let checkbackAt = record.checkbackAt, checkbackAt <= now {
            return true
        }
        switch record.scopeKind {
        case .tenant, .team, .repo:
            return true
        case .file:
            return fileScopeMatches(record.scopeValue, workspaceRoot: workspaceRoot, activeFilePaths: activeFilePaths)
                || containsNeedle(record.scopeValue, in: task)
        case .branch, .service, .incident, .ticket, .oncallWeek, .workflow, .customer, .tag:
            return containsNeedle(record.scopeValue, in: task)
                || record.scopeTags.contains(where: { containsNeedle($0, in: task) })
        }
    }

    private static func fileScopeMatches(
        _ scopeValue: String,
        workspaceRoot: String,
        activeFilePaths: [String]
    ) -> Bool {
        let normalizedScope = normalizedFileScope(scopeValue, workspaceRoot: workspaceRoot)
        return activeFilePaths.contains { path in
            normalizedFileScope(path, workspaceRoot: workspaceRoot) == normalizedScope
        }
    }

    private static func normalizedFileScope(_ path: String, workspaceRoot: String) -> String {
        let normalized = normalizedURL(for: path).path
        let root = normalizedURL(for: workspaceRoot).path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if normalized.hasPrefix(prefix) {
            return String(normalized.dropFirst(prefix.count)).lowercased()
        }
        return path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func containsNeedle(_ needle: String, in haystack: String) -> Bool {
        let normalizedNeedle = needle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedNeedle.isEmpty else { return false }
        return haystack.lowercased().contains(normalizedNeedle)
    }

    private static func normalizedURL(for path: String) -> URL {
        URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL
    }

    private static func sortRecords(_ lhs: HumanHypothesisRecord, _ rhs: HumanHypothesisRecord) -> Bool {
        let lhsDue = lhs.checkbackAt ?? .distantFuture
        let rhsDue = rhs.checkbackAt ?? .distantFuture
        if lhsDue != rhsDue { return lhsDue < rhsDue }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
    }

    private static func promptLine(for record: HumanHypothesisRecord, now: Date) -> String {
        var metadata = [
            "id \(record.id)",
            "\(record.scopeKind.rawValue):\(record.scopeValue)",
            "confidence \(record.confidence.rawValue)",
            "status \(record.status.rawValue)"
        ]
        if let checkbackAt = record.checkbackAt {
            let formatter = ISO8601DateFormatter()
            let due = checkbackAt <= now ? " due" : ""
            metadata.append("checkback \(formatter.string(from: checkbackAt))\(due)")
        }
        if let expiresAt = record.expiresAt {
            metadata.append("expires \(ISO8601DateFormatter().string(from: expiresAt))")
        }
        var details = "\(record.title): \(HumanHypothesisDraft.normalizeText(record.rawNote))"
        if !record.suggestedVerificationSteps.isEmpty {
            details += " Verification: \(record.suggestedVerificationSteps.joined(separator: "; "))."
        }
        if !record.suggestedTools.isEmpty {
            details += " Tools: \(record.suggestedTools.joined(separator: ", "))."
        }
        if let source = record.source {
            details += " Source: \(sourceSummary(source))."
        }
        return "- [\(metadata.joined(separator: "; "))] \(details)"
    }

    private static func sourceSummary(_ source: HumanHypothesisSourceReference) -> String {
        var parts = [source.kind]
        if let path = source.path, !path.isEmpty {
            if let line = source.line {
                parts.append("\(path):\(line)")
            } else {
                parts.append(path)
            }
        } else if let label = source.label, !label.isEmpty {
            parts.append(label)
        }
        return parts.joined(separator: " ")
    }
}
