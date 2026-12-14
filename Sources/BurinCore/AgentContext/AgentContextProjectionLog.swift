//
//  AgentContextProjectionLog.swift
//  BurinCore
//
//  Burin-owned product persistence for agent-context projections. These
//  records are preferences/memory facts, not Harn session transcripts.
//

import Foundation
import Crypto

private let agentContextProjectionLogLocks = MutexBox<[String: NSLock]>(initialState: [:])

enum AgentContextEventKind: Equatable, Sendable {
    case hypothesis
    case custom(String)
}

extension AgentContextEventKind: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case type
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "hypothesis":
            self = .hypothesis
        case "custom":
            self = .custom(try container.decode(String.self, forKey: .type))
        default:
            self = .custom(kind)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hypothesis:
            try container.encode("hypothesis", forKey: .kind)
        case .custom(let customType):
            try container.encode("custom", forKey: .kind)
            try container.encode(customType, forKey: .type)
        }
    }
}

struct AgentContextStoredEvent<Payload: Codable & Sendable>: Codable, Sendable {
    let eventID: UInt64
    let sessionID: String
    let tenantID: String?
    let parentEventID: UInt64?
    let actor: String?
    let kind: AgentContextEventKind
    let payload: Payload
    let tags: [String]
    let headers: [String: String]
    let tsMs: Int64
    let ts: String
    let recordHash: String
    let prevHash: String?

    private enum CodingKeys: String, SnakeCaseCodingKey {
        case eventID, sessionID, tenantID, parentEventID, actor, kind, payload, tags, headers, tsMs, ts,
            recordHash, prevHash
    }
}

enum AgentContextProjectionOperation: String, Codable, Sendable {
    case upsert
    case delete
    case replace
    case clear
}

struct AgentContextCollectionMutation<Record: Codable & Sendable>: Codable, Sendable {
    var operation: AgentContextProjectionOperation
    var record: Record?
    var records: [Record]?
    var id: String?

    static func upsert(_ record: Record) -> Self {
        Self(operation: .upsert, record: record)
    }

    static func delete(id: String) -> Self {
        Self(operation: .delete, id: id)
    }

    static func replace(_ records: [Record]) -> Self {
        Self(operation: .replace, records: records)
    }

    static func clear() -> Self {
        Self(operation: .clear)
    }
}

struct AgentContextValueMutation<Value: Codable & Sendable>: Codable, Sendable {
    var operation: AgentContextProjectionOperation
    var value: Value?

    static func replace(_ value: Value) -> Self {
        Self(operation: .replace, value: value)
    }

    static func clear() -> Self {
        Self(operation: .clear)
    }
}

final class AgentContextProjectionLog<Payload: Codable & Sendable>: @unchecked Sendable {
    private let fileManager: FileManager
    private let root: URL
    private let sessionID: String
    private let kind: AgentContextEventKind
    private let tenantID: String?
    private let actor: String?
    private let tags: [String]
    private let headers: [String: String]

    init(
        root: URL,
        sessionID: String,
        kind: AgentContextEventKind,
        tenantID: String? = nil,
        actor: String? = "burin-core",
        tags: [String] = [],
        headers: [String: String] = [:],
        fileManager: FileManager = .default
    ) {
        self.root = root.standardizedFileURL
        self.sessionID = sessionID
        self.kind = kind
        self.tenantID = tenantID
        self.actor = actor
        self.tags = tags
        self.headers = headers
        self.fileManager = fileManager
    }

    var eventsFileURL: URL {
        root
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("agent-context", isDirectory: true)
            .appendingPathComponent("\(Self.safeSessionID(sessionID)).jsonl")
    }

    func append(_ payload: Payload, now: Date = Date()) throws -> AgentContextStoredEvent<Payload> {
        let lock = Self.appendLock(for: eventsFileURL)
        lock.lock()
        defer { lock.unlock() }

        let previous = readLastEvent()
        let event = AgentContextStoredEvent(
            eventID: (previous?.eventID ?? 0) + 1,
            sessionID: sessionID,
            tenantID: tenantID,
            parentEventID: previous?.eventID,
            actor: actor,
            kind: kind,
            payload: payload,
            tags: tags,
            headers: headers,
            tsMs: Self.milliseconds(since1970: now),
            ts: Self.formatTimestamp(now),
            recordHash: Self.recordHash(
                sessionID: sessionID,
                eventID: (previous?.eventID ?? 0) + 1,
                previousHash: previous?.recordHash,
                payload: payload
            ),
            prevHash: previous?.recordHash
        )
        try fileManager.createDirectory(
            at: eventsFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = Self.encoder()
        let data = try encoder.encode(event)
        let line = data + Data([0x0A])
        if fileManager.fileExists(atPath: eventsFileURL.path) {
            let handle = try FileHandle(forWritingTo: eventsFileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: eventsFileURL, options: .atomic)
        }
        return event
    }

    func readPayloads() -> [Payload] {
        readEvents().map(\.payload)
    }

    func readLastPayload() -> Payload? {
        readLastEvent()?.payload
    }

    func readEvents() -> [AgentContextStoredEvent<Payload>] {
        guard let data = try? Data(contentsOf: eventsFileURL),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        let decoder = Self.decoder()
        return text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                guard let data = String(line).data(using: .utf8) else { return nil }
                return try? decoder.decode(AgentContextStoredEvent<Payload>.self, from: data)
            }
    }

    private func readLastEvent() -> AgentContextStoredEvent<Payload>? {
        guard let data = try? Data(contentsOf: eventsFileURL), !data.isEmpty else {
            return nil
        }
        let decoder = Self.decoder()
        var end = data.count
        while end > 0 {
            while end > 0 && data[end - 1] == 0x0A {
                end -= 1
            }
            guard end > 0 else { return nil }
            var start = end
            while start > 0 && data[start - 1] != 0x0A {
                start -= 1
            }
            let line = Data(data[start..<end])
            if let event = try? decoder.decode(AgentContextStoredEvent<Payload>.self, from: line) {
                return event
            }
            end = start > 0 ? start - 1 : 0
        }
        return nil
    }

    static func projectCollection<Record: Codable & Sendable>(
        _ mutations: [AgentContextCollectionMutation<Record>],
        key: (Record) -> String,
        sort: (Record, Record) -> Bool
    ) -> [Record] {
        var records: [String: Record] = [:]
        var order: [String] = []
        for mutation in mutations {
            switch mutation.operation {
            case .upsert:
                guard let record = mutation.record else { continue }
                let id = key(record)
                if records[id] == nil {
                    order.append(id)
                }
                records[id] = record
            case .delete:
                guard let id = mutation.id else { continue }
                records[id] = nil
                order.removeAll { $0 == id }
            case .replace:
                records = [:]
                order = []
                for record in mutation.records ?? [] {
                    let id = key(record)
                    if records[id] == nil {
                        order.append(id)
                    }
                    records[id] = record
                }
            case .clear:
                records = [:]
                order = []
            }
        }
        return order.compactMap { records[$0] }.sorted(by: sort)
    }

    static func projectValue<Value: Codable & Sendable>(
        _ mutations: [AgentContextValueMutation<Value>],
        default defaultValue: @autoclosure () -> Value
    ) -> Value {
        var value = defaultValue()
        for mutation in mutations {
            switch mutation.operation {
            case .replace:
                if let replacement = mutation.value {
                    value = replacement
                }
            case .clear:
                value = defaultValue()
            case .upsert, .delete:
                continue
            }
        }
        return value
    }

    static func safeSessionID(_ sessionID: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        var output = ""
        for scalar in sessionID.unicodeScalars {
            if allowed.contains(scalar) {
                output.unicodeScalars.append(scalar)
            } else {
                output.append("-")
            }
        }
        let trimmed = output.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "session" : trimmed
    }

    private static func appendLock(for url: URL) -> NSLock {
        agentContextProjectionLogLocks.withLock { locks in
            if let lock = locks[url.path] {
                return lock
            }
            let lock = NSLock()
            locks[url.path] = lock
            return lock
        }
    }

    /// Canonical record hash, byte-identical to harn's `std/session-store` and
    /// the Harn pipeline twin: `"sha256:" + sha256(json_stringify({session_id,
    /// event_id, payload, prev_hash}))`. `json_stringify` sorts object keys, so
    /// the canonical object is assembled in sorted-key order (`event_id`,
    /// `payload`, `prev_hash`, `session_id`) and the payload is encoded with the
    /// same serializer (`sortedKeys` + `withoutEscapingSlashes`, non-ASCII kept
    /// as UTF-8) so a Swift-written event and an equivalent Harn append produce
    /// the same hash. `kind` is deliberately NOT part of the hash — the earlier
    /// NUL-separated form that folded in `kind` disagreed with both Harn writers.
    private static func recordHash(
        sessionID: String,
        eventID: UInt64,
        previousHash: String?,
        payload: Payload
    ) -> String {
        let payloadData = (try? encoder().encode(payload)) ?? Data("null".utf8)
        var canonical = Data()
        canonical.append(Data(#"{"event_id":"#.utf8))
        canonical.append(Data(String(eventID).utf8))
        canonical.append(Data(#","payload":"#.utf8))
        canonical.append(payloadData)
        canonical.append(Data(#","prev_hash":"#.utf8))
        if let previousHash {
            canonical.append(jsonStringLiteral(previousHash))
        } else {
            canonical.append(Data("null".utf8))
        }
        canonical.append(Data(#","session_id":"#.utf8))
        canonical.append(jsonStringLiteral(sessionID))
        canonical.append(Data("}".utf8))
        let digest = SHA256.hash(data: canonical)
        return "sha256:" + digest.hexEncodedString()
    }

    /// Encode a bare string as a JSON string literal using the same serializer
    /// as payload encoding, so escaping matches harn's `json_stringify`.
    private static func jsonStringLiteral(_ value: String) -> Data {
        (try? encoder().encode(value)) ?? Data(#""""#.utf8)
    }

    private static func milliseconds(since1970 date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Reuse parsers throughout a log read. The decoding closure is Sendable,
        // while Foundation's mutable formatters require synchronized access.
        let formatters = MutexBox(initialState: (fractional: fractional, wholeSeconds: ISO8601DateFormatter()))
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let date = formatters.withLock { parsers in
                parsers.fractional.date(from: value) ?? parsers.wholeSeconds.date(from: value)
            }
            if let date {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date: \(value)"
            )
        }
        return decoder
    }

}
