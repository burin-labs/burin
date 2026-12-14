//
//  CrystallizationDecisionStore.swift
//  BurinCore
//
//  Local, file-backed ledger of accept/reject/snooze decisions for
//  crystallization candidates and context-pack suggestions (issue #276).
//
//  Decisions are persisted to `<projectRoot>/.burin/crystallization/decisions.json`
//  so a candidate that the reviewer has dispatched does not reappear in the
//  inbox the next time the IDE opens the project.
//
//  The schema is intentionally separate from the upstream
//  `harn.crystallization.candidate.bundle` schema: that one is the input
//  contract (what Harn emits); this one is Burin's owned local state.
//

import Foundation

public enum CrystallizationDecisionKind: String, Codable, Sendable, Equatable {
    case workflow
    case contextPack = "context_pack"
}

public enum CrystallizationDecision: Codable, Sendable, Equatable {
    case accepted(destinationPath: String?)
    case rejected(reason: String?)
    case snoozed(until: Date)

    private enum CodingKeys: String, SnakeCaseCodingKey { case kind, destinationPath, reason, until }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "accepted":
            let dest = try container.decodeIfPresent(String.self, forKey: .destinationPath)
            self = .accepted(destinationPath: dest)
        case "rejected":
            let reason = try container.decodeIfPresent(String.self, forKey: .reason)
            self = .rejected(reason: reason)
        case "snoozed":
            let until = try container.decode(Date.self, forKey: .until)
            self = .snoozed(until: until)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown decision kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .accepted(let destinationPath):
            try container.encode("accepted", forKey: .kind)
            try container.encodeIfPresent(destinationPath, forKey: .destinationPath)
        case .rejected(let reason):
            try container.encode("rejected", forKey: .kind)
            try container.encodeIfPresent(reason, forKey: .reason)
        case .snoozed(let until):
            try container.encode("snoozed", forKey: .kind)
            try container.encode(until, forKey: .until)
        }
    }

    public var isHidden: Bool {
        switch self {
        case .accepted, .rejected: return true
        case .snoozed(let until): return until > Date()
        }
    }
}

public struct CrystallizationDecisionEntry: Codable, Sendable, Equatable {
    public let id: String
    public let kind: CrystallizationDecisionKind
    public let decision: CrystallizationDecision
    public let decidedAt: Date

    public init(id: String, kind: CrystallizationDecisionKind, decision: CrystallizationDecision, decidedAt: Date) {
        self.id = id
        self.kind = kind
        self.decision = decision
        self.decidedAt = decidedAt
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case id, kind, decision, decidedAt }
}

public struct CrystallizationDecisionLedger: Codable, Sendable, Equatable {
    public static let schemaIdentifier = "burin.crystallization.decisions"
    public static let supportedSchemaVersion: Int = 1
    public static let storageFile = "decisions.json"

    public let schema: String
    public let schemaVersion: Int
    public var entries: [CrystallizationDecisionEntry]

    public init(
        schema: String = CrystallizationDecisionLedger.schemaIdentifier,
        schemaVersion: Int = CrystallizationDecisionLedger.supportedSchemaVersion,
        entries: [CrystallizationDecisionEntry] = []
    ) {
        self.schema = schema
        self.schemaVersion = schemaVersion
        self.entries = entries
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case schema, schemaVersion, entries }
}

public enum CrystallizationDecisionStoreError: Error, LocalizedError, Equatable {
    case unknownSchema(String)
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case persistFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownSchema(let schema):
            return "Decision ledger schema is not \(CrystallizationDecisionLedger.schemaIdentifier): \(schema)"
        case .unsupportedSchemaVersion(let found, let supported):
            return "Decision ledger schema_version \(found) is newer than the highest supported version \(supported)"
        case .persistFailed(let detail):
            return "Could not persist decision ledger: \(detail)"
        }
    }
}

/// File-backed accept/reject/snooze ledger keyed by candidate (or context-pack)
/// id. Round-trips through `<projectRoot>/.burin/crystallization/decisions.json`
/// so decisions survive process restarts and IDE relaunches.
public final class CrystallizationDecisionStore: @unchecked Sendable {

    public static let directorySubpath = ".burin/crystallization"

    private let storagePath: String
    private let fileManager: FileManager
    private var ledger: CrystallizationDecisionLedger
    private let queue = DispatchQueue(label: "crystallization.decisions")

    public init(projectRoot: String, fileManager: FileManager = .default) throws {
        let dir = (projectRoot as NSString).appendingPathComponent(Self.directorySubpath)
        self.storagePath = (dir as NSString).appendingPathComponent(CrystallizationDecisionLedger.storageFile)
        self.fileManager = fileManager
        self.ledger = try Self.loadOrEmpty(at: storagePath, fileManager: fileManager)
    }

    /// Direct-path initializer used by tests and tooling that does not have a
    /// project root yet. The store reads/writes exactly the file at `path`.
    public init(storagePath: String, fileManager: FileManager = .default) throws {
        self.storagePath = storagePath
        self.fileManager = fileManager
        self.ledger = try Self.loadOrEmpty(at: storagePath, fileManager: fileManager)
    }

    public var allDecisions: [CrystallizationDecisionEntry] {
        queue.sync { ledger.entries }
    }

    public func decision(forID id: String, kind: CrystallizationDecisionKind) -> CrystallizationDecisionEntry? {
        queue.sync { ledger.entries.first { $0.id == id && $0.kind == kind } }
    }

    /// Whether a candidate should be hidden from the inbox. Accepted/rejected
    /// decisions hide forever; snoozed decisions hide only until their
    /// `until` date elapses.
    public func isHidden(id: String, kind: CrystallizationDecisionKind, now: Date = Date()) -> Bool {
        guard let entry = decision(forID: id, kind: kind) else { return false }
        switch entry.decision {
        case .accepted, .rejected: return true
        case .snoozed(let until): return until > now
        }
    }

    @discardableResult
    public func accept(id: String, kind: CrystallizationDecisionKind, destinationPath: String?) throws -> CrystallizationDecisionEntry {
        try record(id: id, kind: kind, decision: .accepted(destinationPath: destinationPath))
    }

    @discardableResult
    public func reject(id: String, kind: CrystallizationDecisionKind, reason: String?) throws -> CrystallizationDecisionEntry {
        try record(id: id, kind: kind, decision: .rejected(reason: reason))
    }

    @discardableResult
    public func snooze(id: String, kind: CrystallizationDecisionKind, until: Date) throws -> CrystallizationDecisionEntry {
        try record(id: id, kind: kind, decision: .snoozed(until: until))
    }

    public func clear(id: String, kind: CrystallizationDecisionKind) throws {
        try queue.sync {
            ledger.entries.removeAll { $0.id == id && $0.kind == kind }
            try persist()
        }
    }

    private func record(
        id: String,
        kind: CrystallizationDecisionKind,
        decision: CrystallizationDecision
    ) throws -> CrystallizationDecisionEntry {
        try queue.sync {
            let entry = CrystallizationDecisionEntry(
                id: id, kind: kind, decision: decision, decidedAt: Date()
            )
            ledger.entries.removeAll { $0.id == id && $0.kind == kind }
            ledger.entries.append(entry)
            try persist()
            return entry
        }
    }

    private func persist() throws {
        let parent = (storagePath as NSString).deletingLastPathComponent
        if !fileManager.fileExists(atPath: parent) {
            do {
                try fileManager.createDirectory(atPath: parent, withIntermediateDirectories: true)
            } catch {
                throw CrystallizationDecisionStoreError.persistFailed(String(describing: error))
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(ledger)
            try data.write(to: URL(fileURLWithPath: storagePath), options: .atomic)
        } catch {
            throw CrystallizationDecisionStoreError.persistFailed(String(describing: error))
        }
    }

    private static func loadOrEmpty(
        at path: String,
        fileManager: FileManager
    ) throws -> CrystallizationDecisionLedger {
        guard fileManager.fileExists(atPath: path) else {
            return CrystallizationDecisionLedger()
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let ledger = try decoder.decode(CrystallizationDecisionLedger.self, from: data)
        guard ledger.schema == CrystallizationDecisionLedger.schemaIdentifier else {
            throw CrystallizationDecisionStoreError.unknownSchema(ledger.schema)
        }
        guard ledger.schemaVersion <= CrystallizationDecisionLedger.supportedSchemaVersion else {
            throw CrystallizationDecisionStoreError.unsupportedSchemaVersion(
                found: ledger.schemaVersion,
                supported: CrystallizationDecisionLedger.supportedSchemaVersion
            )
        }
        return ledger
    }
}
