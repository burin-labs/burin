import CSQLite
import Foundation
import XCTest
@testable import BurinCore

final class HarnCanonicalSessionStoreTests: XCTestCase {
    func testMissingAuthoredStoreNeverLooksLikeANegativeAdmissionReceipt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MissingAuthoredStore-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HarnCanonicalSessionStore(projectRoot: root)
        XCTAssertFalse(store.exists)
        XCTAssertThrowsError(try store.userMessages(callerID: UUID().uuidString))
    }

    /// A new project's list is read while Harn is still setting up its history.
    func testOnlyAFileWithoutAnyTablesListsNoChats() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NewHistory-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HarnCanonicalSessionStore(projectRoot: root)
        try FileManager.default.createDirectory(
            at: store.databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opened: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.databaseURL.path, &opened), SQLITE_OK)
        try execute(XCTUnwrap(opened), "PRAGMA journal_mode = WAL; PRAGMA user_version = 1;")
        XCTAssertEqual(try store.listSessions(), [])

        try execute(XCTUnwrap(opened), "CREATE TABLE something_else (id TEXT);")
        XCTAssertThrowsError(try store.listSessions())
        sqlite3_close(opened)

        try Data(repeating: 7, count: 8192).write(to: store.databaseURL)
        XCTAssertThrowsError(try store.listSessions())
    }

    func testListsScopedCanonicalSessionMetadata() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HarnCanonicalSessionStoreTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let harnDirectory = root.appendingPathComponent(".harn", isDirectory: true)
        try FileManager.default.createDirectory(
            at: harnDirectory,
            withIntermediateDirectories: true
        )
        // Harn records the realpath; the IDE may open the project through a
        // symlink (macOS temp dirs live under the /var -> /private/var link).
        let recordedRoot = try XCTUnwrap(realpath(root.path, nil))
        let recordedPath = String(cString: recordedRoot)
        free(recordedRoot)
        let linkedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HarnCanonicalSessionStoreLink-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: linkedRoot) }
        let databaseURL = harnDirectory.appendingPathComponent("session-store.sqlite")
        var openedDatabase: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &openedDatabase), SQLITE_OK)
        let database = try XCTUnwrap(openedDatabase)
        defer { sqlite3_close(database) }

        try execute(
            database,
            """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY, title TEXT, cwd TEXT, model TEXT,
                session_type TEXT, project_scope TEXT, parent_session_id TEXT,
                created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
                status TEXT NOT NULL, event_count INTEGER NOT NULL,
                last_event_id INTEGER, usage_input INTEGER NOT NULL,
                usage_output INTEGER NOT NULL, usage_cost_usd_micros INTEGER NOT NULL
            );
            CREATE TABLE session_events (
                session_id TEXT NOT NULL, event_id INTEGER NOT NULL,
                parent_event_id INTEGER, actor TEXT, kind TEXT NOT NULL,
                custom_kind TEXT, payload_json TEXT NOT NULL,
                headers_json TEXT NOT NULL, ts_ms INTEGER NOT NULL
            );
            """
        )
        try execute(
            database,
            """
            INSERT INTO sessions VALUES (
                '11111111-1111-1111-1111-111111111111', 'Canonical chat',
                '\(recordedPath)', 'gpt-5.4', 'subagent', '\(recordedPath)',
                '22222222-2222-2222-2222-222222222222',
                1000, 3000, 'closed', 2, 2, 12, 7, 2500
            );
            INSERT INTO sessions VALUES (
                '33333333-3333-3333-3333-333333333333', 'Other project',
                '/tmp/other', NULL, 'user', '/tmp/other', NULL,
                1000, 2000, 'open', 0, NULL, 0, 0, 0
            ), (
                'helper', NULL, '\(recordedPath)', NULL, 'user', '\(recordedPath)', NULL,
                1000, 4000, 'open', 0, NULL, 0, 0, 0
            ), (
                'fork-from-the-start', NULL, '\(recordedPath)', NULL, 'user', '\(recordedPath)',
                '11111111-1111-1111-1111-111111111111', 1000, 1500, 'open', 0, NULL, 0, 0, 0
            );
            INSERT INTO session_events VALUES (
                '11111111-1111-1111-1111-111111111111', 2, 1, 'assistant',
                'custom', 'future_event', '{"transcript_event":{"text":"second"}}',
                '{"run_id":"run-1"}', 3000
            );
            INSERT INTO session_events VALUES (
                '11111111-1111-1111-1111-111111111111', 1, NULL, 'user',
                'message', NULL, '{"transcript_event":{"text":"first"}}',
                '{}', 2000
            );
            """
        )

        let store = HarnCanonicalSessionStore(projectRoot: linkedRoot)
        let sessions = try store.listSessions()
        XCTAssertEqual(sessions.map(\.id), ["11111111-1111-1111-1111-111111111111", "fork-from-the-start"])
        XCTAssertEqual(sessions[0].parentSessionID, "22222222-2222-2222-2222-222222222222")
        XCTAssertEqual(sessions[0].sessionType, "subagent")
        XCTAssertEqual(sessions[0].inputTokens, 12)
        XCTAssertEqual(sessions[0].costUSDMicros, 2500)

        XCTAssertEqual(sessions[0].stableUUID, sessions[0].stableUUID)

        try assertAuthoredMessageCensus(database: database, store: store)
    }

    private func assertAuthoredMessageCensus(database: OpaquePointer, store: HarnCanonicalSessionStore) throws {
        // A known committed caller read calibrates the same path before the
        // missing-ID and foreign-project negatives can be trusted.
        try execute(database, """
            INSERT INTO session_events VALUES (
                '11111111-1111-1111-1111-111111111111', 3, NULL, 'user',
                'message', NULL,
                '{"transcript_event":{"id":"first-source"},"raw_message":{"role":"user","content":[{"type":"text","text":"exact authored drawing"}]}}',
                '{"message_id":"caller-a"}', 4000
            );
            INSERT INTO session_events VALUES (
                '33333333-3333-3333-3333-333333333333', 1, NULL, 'user',
                'message', NULL,
                '{"raw_message":{"role":"user","content":"wrong project"}}',
                '{"message_id":"caller-a"}', 4000
            );
            """)
        let authored = try store.userMessages(callerID: "caller-a")
        XCTAssertEqual(authored.count, 1)
        XCTAssertEqual(authored.first?.content.prompt, "exact authored drawing")
        XCTAssertEqual(authored.first?.eventID, 3)
        XCTAssertEqual(try store.userMessages(callerID: "absent"), [])

        // Reused correlation IDs remain an explicit census, not an arbitrary
        // first-row success that hides duplicate admission.
        try execute(database, """
            INSERT INTO session_events VALUES (
                '11111111-1111-1111-1111-111111111111', 4, NULL, 'user',
                'message', NULL, '{"raw_message":{"role":"user","content":"second admission"}}',
                '{"message_id":"caller-a"}', 5000
            );
            """)
        XCTAssertEqual(try store.userMessages(callerID: "caller-a").count, 2)
        try execute(database, """
            INSERT INTO session_events VALUES (
                '11111111-1111-1111-1111-111111111111', 5, NULL, 'user',
                'custom', 'message_removed', '{"source_event_id":"first-source"}', '{}', 6000
            );
            """)
        XCTAssertEqual(try store.userMessages(callerID: "caller-a").map(\.eventID), [4])
        XCTAssertTrue(try store.hasSession("fork-from-the-start"))
        XCTAssertFalse(try store.hasSession("deleted"))
    }

    func testMissingStoreIsAnEmptyProjectionWithoutCreatingState() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HarnCanonicalSessionStoreTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = HarnCanonicalSessionStore(projectRoot: root)

        XCTAssertEqual(try store.listSessions(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.databaseURL.path))
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "unknown SQLite error"
            sqlite3_free(error)
            throw NSError(domain: "HarnCanonicalSessionStoreTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: message
            ])
        }
    }
}
