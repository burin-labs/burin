//
//  HarnCanonicalSessionStore.swift
//  BurinCore
//
//  Read-only Swift projection over Harn's canonical SQLite session store.
//  Harn owns the schema, chronology, redaction, and write lifecycle. This
//  adapter intentionally exposes stored envelopes without inventing another
//  transcript format.
//

import CSQLite
import Crypto
import Foundation

public struct HarnCanonicalSession: Sendable, Equatable {
    public let id: String
    public let title: String?
    public let cwd: String?
    public let model: String?
    public let sessionType: String?
    public let projectScope: String?
    public let parentSessionID: String?
    public let createdAt: Date
    public let updatedAt: Date
    public let status: String
    public let eventCount: UInt64
    public let lastEventID: UInt64?
    public let inputTokens: UInt64
    public let outputTokens: UInt64
    public let costUSDMicros: UInt64

    public var stableUUID: UUID {
        canonicalStableUUID(for: "session:\(id)")
    }
}

public enum HarnCanonicalSessionStoreError: Error, LocalizedError, Equatable {
    case open(String)
    case prepare(String)
    case query(String)

    public var errorDescription: String? {
        switch self {
        case .open(let detail):
            return "Could not open Harn session store: \(detail)"
        case .prepare(let detail):
            return "Could not prepare Harn session query: \(detail)"
        case .query(let detail):
            return "Could not read Harn session store: \(detail)"
        }
    }
}

public struct HarnCanonicalSessionStore: Sendable {
    public struct UserMessage: Sendable, Equatable {
        public let sessionID: String
        public let eventID: UInt64
        public let content: UserTurnContent
    }
    public let projectRoot: URL

    public init(projectRoot: URL) {
        self.projectRoot = Self.recordedRoot(projectRoot)
    }

    /// The spelling Harn records in `project_scope`: the realpath. A root
    /// opened through a symlink would otherwise list nothing. Foundation's
    /// `resolvingSymlinksInPath` strips `/private`, so it cannot be used here.
    static func recordedRoot(_ root: URL) -> URL {
        let standardized = root.standardizedFileURL
        guard let resolved = realpath(standardized.path, nil) else { return standardized }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    public var databaseURL: URL {
        projectRoot
            .appendingPathComponent(".harn", isDirectory: true)
            .appendingPathComponent("session-store.sqlite")
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: databaseURL.path)
    }

    /// The sessions a person would call a chat. Opening a window or naming a
    /// chat also opens a session, with the same type as a chat and no parent;
    /// only its lack of events tells it apart. A fork is a chat from the start.
    ///
    /// A chat without a name that holds only a cleared goal is left out too.
    /// Earlier versions wrote a deleted chat back like that.
    public func listSessions(limit: Int = 500) throws -> [HarnCanonicalSession] {
        guard exists else { return [] }
        return try withReadOnlyDatabase { database in
            guard try Self.hasTables(database) else { return [] }
            let sql = """
                SELECT id, title, cwd, model, session_type, project_scope,
                       parent_session_id, created_at_ms, updated_at_ms, status,
                       event_count, last_event_id, usage_input, usage_output,
                       usage_cost_usd_micros
                  FROM sessions
                 WHERE status NOT IN ('soft_deleted', 'hard_deleted')
                   AND (project_scope = ?1 OR (project_scope IS NULL AND cwd = ?1))
                   AND (event_count > 0 OR parent_session_id IS NOT NULL)
                   AND NOT (
                       parent_session_id IS NULL AND trim(ifnull(title, '')) = ''
                       AND NOT EXISTS (
                           SELECT 1 FROM session_events e WHERE e.session_id = sessions.id
                              AND ifnull(e.custom_kind, '') NOT IN ('agent_run_started', 'agent_goal', 'agent_run_terminal'))
                       AND ifnull((
                           SELECT json_type(e.payload_json, '$.transcript_event.metadata.state.spec') FROM session_events e
                            WHERE e.session_id = sessions.id AND e.custom_kind = 'agent_goal'
                            ORDER BY e.event_id DESC LIMIT 1), '') = 'null')
                 ORDER BY updated_at_ms DESC, id ASC
                 LIMIT ?2
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement
            else {
                throw HarnCanonicalSessionStoreError.prepare(Self.databaseMessage(database))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, projectRoot.path, -1, sqliteTransient)
            sqlite3_bind_int64(statement, 2, Int64(max(1, min(limit, 10_000))))

            var sessions: [HarnCanonicalSession] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    sessions.append(
                        HarnCanonicalSession(
                            id: Self.requiredText(statement, 0),
                            title: Self.optionalText(statement, 1),
                            cwd: Self.optionalText(statement, 2),
                            model: Self.optionalText(statement, 3),
                            sessionType: Self.optionalText(statement, 4),
                            projectScope: Self.optionalText(statement, 5),
                            parentSessionID: Self.optionalText(statement, 6),
                            createdAt: Self.date(statement, 7),
                            updatedAt: Self.date(statement, 8),
                            status: Self.requiredText(statement, 9),
                            eventCount: Self.unsigned(statement, 10),
                            lastEventID: Self.optionalUnsigned(statement, 11),
                            inputTokens: Self.unsigned(statement, 12),
                            outputTokens: Self.unsigned(statement, 13),
                            costUSDMicros: Self.unsigned(statement, 14)
                        )
                    )
                case SQLITE_DONE:
                    return sessions
                default:
                    throw HarnCanonicalSessionStoreError.query(Self.databaseMessage(database))
                }
            }
        }
    }

    /// The first message of every chat that has no title, which is what such a
    /// chat is listed under.
    public func openingPromptsOfUntitledSessions() throws -> [String: String] {
        guard exists else { return [:] }
        return try withReadOnlyDatabase { database in
            let sql = """
                SELECT s.id, (
                    SELECT e.payload_json FROM session_events e
                     WHERE e.session_id = s.id AND e.kind = 'message'
                       AND json_extract(e.payload_json, '$.raw_message.role') = 'user'
                     ORDER BY e.event_id LIMIT 1)
                  FROM sessions s
                 WHERE s.status NOT IN ('soft_deleted', 'hard_deleted')
                   AND (s.project_scope = ?1 OR (s.project_scope IS NULL AND s.cwd = ?1))
                   AND s.event_count > 0 AND trim(ifnull(s.title, '')) = ''
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw HarnCanonicalSessionStoreError.prepare(Self.databaseMessage(database))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, projectRoot.path, -1, sqliteTransient)
            var prompts: [String: String] = [:]
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard sqlite3_column_type(statement, 1) != SQLITE_NULL,
                          let payload = try? JSONDecoder().decode(ACPValue.self, from: Data(Self.requiredText(statement, 1).utf8)),
                          let content = payload["raw_message"]?["content"] else { continue }
                    prompts[Self.requiredText(statement, 0)] = UserTurnContent(canonicalContent: content)?.prompt
                case SQLITE_DONE: return prompts
                default: throw HarnCanonicalSessionStoreError.query(Self.databaseMessage(database))
                }
            }
        }
    }

    /// Whether the session is still here. `listSessions` leaves out more than
    /// deleted ones: the oldest past its limit, and those with nothing said.
    public func hasSession(_ sessionID: String) throws -> Bool {
        guard exists else { return false }
        return try withReadOnlyDatabase { database in
            let sql = "SELECT 1 FROM sessions WHERE id = ?1 AND status NOT IN ('soft_deleted', 'hard_deleted')"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw HarnCanonicalSessionStoreError.prepare(Self.databaseMessage(database))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, sessionID, -1, sqliteTransient)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw HarnCanonicalSessionStoreError.query(Self.databaseMessage(database))
            }
        }
    }

    /// Whether the session's newest goal record still names a goal, whoever wrote it.
    public func hasGoal(sessionID: String) throws -> Bool {
        guard exists else { return false }
        return try withReadOnlyDatabase { database in
            let sql = """
                SELECT json_type(payload_json, '$.transcript_event.metadata.state.spec') FROM session_events
                 WHERE session_id = ?1 AND custom_kind = 'agent_goal' ORDER BY event_id DESC LIMIT 1
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw HarnCanonicalSessionStoreError.prepare(Self.databaseMessage(database))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, sessionID, -1, sqliteTransient)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return Self.optionalText(statement, 0) != "null"
            case SQLITE_DONE: return false
            default: throw HarnCanonicalSessionStoreError.query(Self.databaseMessage(database))
            }
        }
    }

    /// Caller IDs correlate authored turns. Multiple matches stay visible:
    /// an ID alone is never unique admission authority. A row that a pipeline's
    /// version of the same message replaced is not one of them.
    public func userMessages(callerID: String, resourceURI: String? = nil) throws -> [UserMessage] {
        guard exists else { throw HarnCanonicalSessionStoreError.open("The authored-message store is missing") }
        return try withReadOnlyDatabase { database in
            let sql = """
                SELECT e.session_id, e.event_id, e.payload_json
                  FROM session_events e JOIN sessions s ON s.id = e.session_id
                 WHERE e.kind = 'message'
                   AND (json_extract(e.headers_json, '$.message_id') = ?1 OR EXISTS (
                       SELECT 1 FROM json_each(CASE
                           WHEN json_type(e.payload_json, '$.raw_message.content') = 'array'
                           THEN json_extract(e.payload_json, '$.raw_message.content') ELSE '[]' END) c
                        WHERE json_extract(c.value, '$.resource.uri') = ?3
                           OR json_extract(c.value, '$._harn.source_content.resource.uri') = ?3
                   ))
                   AND json_extract(e.payload_json, '$.raw_message.role') = 'user'
                   AND NOT EXISTS (
                       SELECT 1 FROM session_events r
                        WHERE r.session_id = e.session_id AND r.custom_kind = 'message_removed'
                          AND json_extract(r.payload_json, '$.source_event_id') = json_extract(e.payload_json, '$.transcript_event.id'))
                   AND s.status NOT IN ('soft_deleted', 'hard_deleted')
                   AND (s.project_scope = ?2 OR (s.project_scope IS NULL AND s.cwd = ?2))
                 ORDER BY e.session_id, e.event_id
                """
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw HarnCanonicalSessionStoreError.prepare(Self.databaseMessage(database))
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, callerID, -1, sqliteTransient)
            sqlite3_bind_text(statement, 2, projectRoot.path, -1, sqliteTransient)
            if let resourceURI { sqlite3_bind_text(statement, 3, resourceURI, -1, sqliteTransient) } else { sqlite3_bind_null(statement, 3) }
            var messages: [UserMessage] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    let payload = Data(Self.requiredText(statement, 2).utf8)
                    let value = try JSONDecoder().decode(ACPValue.self, from: payload)
                    guard let raw = value["raw_message"]?["content"], let content = UserTurnContent(canonicalContent: raw) else {
                        throw HarnCanonicalSessionStoreError.query("Authored message content is missing")
                    }
                    messages.append(UserMessage(sessionID: Self.requiredText(statement, 0), eventID: Self.unsigned(statement, 1), content: content))
                case SQLITE_DONE: return messages
                default: throw HarnCanonicalSessionStoreError.query(Self.databaseMessage(database))
                }
            }
        }
    }

    private func withReadOnlyDatabase<Result>(
        _ body: (OpaquePointer) throws -> Result
    ) throws -> Result {
        var database: OpaquePointer?
        // Harn keeps this store in WAL mode and removes `-shm` on a clean
        // close. A READONLY connection cannot recreate it, so every query on a
        // store whose writer has exited fails with "unable to open database
        // file". Open read-write without CREATE and forbid writes instead.
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database
        else {
            let detail = Self.databaseMessage(database)
            if let database {
                sqlite3_close(database)
            }
            throw HarnCanonicalSessionStoreError.open(detail)
        }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil) == SQLITE_OK else {
            throw HarnCanonicalSessionStoreError.open(Self.databaseMessage(database))
        }
        sqlite3_busy_timeout(database, 250)
        return try body(database)
    }

    /// Harn creates the file first and all its tables in one later step, so a
    /// file without any is a history still being set up. One that has others but
    /// not ours is wrong, and the query on it says so.
    private static func hasTables(_ database: OpaquePointer) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &statement, nil) == SQLITE_OK,
              let statement
        else {
            throw HarnCanonicalSessionStoreError.prepare(databaseMessage(database))
        }
        defer { sqlite3_finalize(statement) }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw HarnCanonicalSessionStoreError.query(databaseMessage(database))
        }
    }

    private static func requiredText(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let text = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: text)
    }

    private static func optionalText(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return requiredText(statement, column)
    }

    private static func unsigned(_ statement: OpaquePointer, _ column: Int32) -> UInt64 {
        UInt64(max(0, sqlite3_column_int64(statement, column)))
    }

    private static func optionalUnsigned(
        _ statement: OpaquePointer,
        _ column: Int32
    ) -> UInt64? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return unsigned(statement, column)
    }

    private static func date(_ statement: OpaquePointer, _ column: Int32) -> Date {
        Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, column)) / 1_000)
    }

    private static func databaseMessage(_ database: OpaquePointer?) -> String {
        guard let database, let message = sqlite3_errmsg(database) else {
            return "unknown SQLite error"
        }
        return String(cString: message)
    }
}

private let sqliteTransient = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)

public func canonicalStableUUID(for value: String) -> UUID {
    let bytes = SHA256.hash(data: Data(value.utf8)).prefix(16)
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    return UUID(
        uuidString: "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
    ) ?? UUID()
}
