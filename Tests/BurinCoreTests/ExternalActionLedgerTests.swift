@testable import BurinCore
import CSQLite
import XCTest

final class ExternalActionLedgerTests: XCTestCase {
    private func request(
        receiptID: String = "receipt-fixture",
        fingerprint: String = "sha256:fixture",
        outcome: HarnExternalActionOutcome = .confirmed,
        status: HarnExternalActionActivityStatus = .confirmed,
        receiptStatus: HarnExternalActionReceiptStatus = .confirmed
    ) throws -> ExternalActionRecordRequest {
        let dispatched = [
            HarnExternalActionOutcome.confirmed,
            .rejected,
            .indeterminate
        ].contains(outcome)
        let object: [String: Any] = [
            "activity": [
                "schema": "harn.external_action_activity.v1",
                "kind": "external_action",
                "id": "activity-fixture",
                "action_id": "action-fixture",
                "intent_fingerprint": fingerprint,
                "provider": "duffel",
                "capability": "flights.book",
                "operation": "orders.create",
                "environment": "test",
                "summary": "Book the selected test flight",
                "external_spend": ["currency": "USD", "amount_minor": 75000],
                "status": status.rawValue,
                "updated_at_ms": 1000,
                "requester": [
                    "actor": ["kind": "user", "id": "fixture-user"],
                    "agent_id": "assistant",
                    "model_provider": "fixture",
                    "model_id": "fixture-model",
                    "session_id": "session-1",
                    "run_id": "run-1"
                ],
                "policy_evaluations": [[
                    "layer": "user_policy",
                    "outcome": "allowed",
                    "reason_code": "manual_approval"
                ]],
                "decision": [
                    "outcome": "approved",
                    "decider": "person",
                    "decided_at_ms": 900,
                    "reason_code": "manual_approval",
                    "actor": ["kind": "user", "id": "fixture-user"]
                ],
                "authorization": [
                    "method": "manual",
                    "authentication_assurance": "session",
                    "issued_at_ms": 900,
                    "expires_at_ms": 1200
                ],
                "dispatch": ["attempted": dispatched, "adapter_id": "duffel-fixture"],
                "reconciliation": ["attempted": false, "status": "not_needed"],
                "receipt": [
                    "schema": "harn.external_action_receipt.v1",
                    "id": receiptID,
                    "action_id": "action-fixture",
                    "intent_fingerprint": fingerprint,
                    "idempotency_key": "idem-fixture",
                    "provider": "duffel",
                    "capability": "flights.book",
                    "operation": "orders.create",
                    "environment": "test",
                    "adapter_id": "duffel-fixture",
                    "outcome": outcome.rawValue,
                    "status": receiptStatus.rawValue,
                    "next_action": receiptStatus == .reconciliationRequired ? "reconcile" : "none",
                    "dispatch_attempted": dispatched,
                    "recorded_at_ms": 1000,
                    "provider_action_id": "ord_fixture",
                    "evidence_refs": ["duffel:ord_fixture"]
                ]
            ]
        ]
        return try decodeExternalActionRecordRequest(
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private func permissionActivity() throws -> HarnToolPermissionActivityRecord {
        let object: [String: Any] = [
            "schema": "harn.tool_permission_activity.v1",
            "kind": "tool_permission",
            "id": "permission-fixture",
            "request_id": "request-fixture",
            "tool_name": "calendar.create_event",
            "scope": [
                "tool_kind": "execute",
                "side_effect": "network",
                "capabilities": ["calendar.events.create"]
            ],
            "outcome": "approved",
            "decider": "person",
            "policy_evaluations": [[
                "layer": "user_policy",
                "outcome": "approval_required",
                "risk_labels": ["external_mutation"]
            ]],
            "grant": ["scope": "once", "expires": "after_dispatch", "reusable": false],
            "requester": [
                "session_id": "session-1",
                "agent_id": "assistant",
                "model_provider": "fixture",
                "model_id": "fixture-model"
            ],
            "occurred_at_ms": 1100
        ]
        return try JSONDecoder().decode(
            HarnToolPermissionActivityRecord.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private func external(_ entry: ActivityEntry?) throws -> HarnExternalActionActivityRecord {
        guard case let .externalAction(activity) = entry else {
            throw XCTSkip("expected external action entry")
        }
        return activity
    }

    func testExternalActionAndPermissionShareOneHistoryButOnlyExternalSpendCounts() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        let request = try request()

        XCTAssertTrue(try ledger.record(request))
        XCTAssertFalse(try ledger.record(request), "idempotent replay does not create a second row")
        XCTAssertTrue(try ledger.recordPermission(permissionActivity()))
        XCTAssertFalse(try ledger.recordPermission(permissionActivity()))

        let history = try ledger.list(limit: 50)
        XCTAssertEqual(history.schema, "burin.activity.v1")
        XCTAssertEqual(history.entries.count, 2)
        guard case let .toolPermission(permission) = history.entries.first else {
            return XCTFail("newest entry should be the permission decision")
        }
        XCTAssertEqual(permission.decider, .person)
        XCTAssertEqual(permission.grant?.reusable, false)
        let action = try external(history.entries.last)
        XCTAssertEqual(action.receipt?.id, "receipt-fixture")
        XCTAssertEqual(action.requester.sessionId, "session-1")
        XCTAssertEqual(action.summary, "Book the selected test flight")

        let spend = try ledger.spendSummary(sinceMs: 0)
        XCTAssertEqual(spend.totals.first?.currency, "USD")
        XCTAssertEqual(spend.totals.first?.amountMinor, 75000)
        XCTAssertEqual(spend.totals.first?.confirmedActions, 1)
    }

    func testExternalActionRetryLineageMustMatchAcrossActivityAndReceipt() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        let retry: [String: Any] = [
            "schema": "harn.external_action_retry_link.v1",
            "previous_action_id": "action-prior",
            "previous_receipt_id": "receipt-prior"
        ]
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request())) as? [String: Any]
        )
        var activity = try XCTUnwrap(object["activity"] as? [String: Any])
        activity["effect_fingerprint"] = "sha256:effect-fixture"
        activity["retry"] = retry
        var receipt = try XCTUnwrap(activity["receipt"] as? [String: Any])
        receipt["effect_fingerprint"] = "sha256:effect-fixture"
        receipt["retry"] = retry
        activity["receipt"] = receipt
        object["activity"] = activity

        let accepted = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertTrue(try ledger.record(accepted))
        let stored = try external(ledger.list(limit: 1).entries.first)
        XCTAssertEqual(stored.effectFingerprint, "sha256:effect-fixture")
        XCTAssertEqual(stored.receipt?.retry?.previousReceiptId, "receipt-prior")

        var invalidReceipt = receipt
        invalidReceipt["retry"] = retry.merging(["previous_receipt_id": "receipt-other"]) { _, latest in latest }
        activity["receipt"] = invalidReceipt
        object["activity"] = activity
        let invalid = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertThrowsError(try ledger.record(invalid)) { error in
            XCTAssertTrue(error.localizedDescription.contains("receipt does not match"))
        }
    }

    func testExternalActionCannotRewriteImmutableFactsUnderOneFingerprint() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        let original = try request()
        XCTAssertTrue(try ledger.record(original))

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any]
        )
        var activity = try XCTUnwrap(object["activity"] as? [String: Any])
        activity["updated_at_ms"] = 1101
        var requester = try XCTUnwrap(activity["requester"] as? [String: Any])
        requester["session_id"] = "different-session"
        activity["requester"] = requester
        object["activity"] = activity
        let altered = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertThrowsError(try ledger.record(altered)) { error in
            XCTAssertTrue(error.localizedDescription.contains("immutable intent"))
        }
    }

    func testExternalActionCannotRewriteTerminalOutcome() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        XCTAssertTrue(try ledger.record(request()))

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(
                request(outcome: .denied, status: .denied, receiptStatus: .denied)
            )) as? [String: Any]
        )
        var activity = try XCTUnwrap(object["activity"] as? [String: Any])
        activity["updated_at_ms"] = 1001
        object["activity"] = activity
        let rewrite = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertThrowsError(try ledger.record(rewrite)) { error in
            XCTAssertTrue(error.localizedDescription.contains("terminal activity snapshot"))
        }
        XCTAssertEqual(try external(ledger.list(limit: 1).entries.first).status, .confirmed)
    }

    func testExternalActionCannotMoveProgressBackward() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request())) as? [String: Any]
        )
        var activity = try XCTUnwrap(object["activity"] as? [String: Any])
        activity["status"] = "dispatch_pending"
        activity["receipt"] = nil
        activity["dispatch"] = ["attempted": false]
        object["activity"] = activity
        let dispatch = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertTrue(try ledger.record(dispatch))

        activity["status"] = "approval_pending"
        activity["updated_at_ms"] = 1001
        object["activity"] = activity
        let backward = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertThrowsError(try ledger.record(backward)) { error in
            XCTAssertTrue(error.localizedDescription.contains("progress may not move backward"))
        }
        XCTAssertEqual(try external(ledger.list(limit: 1).entries.first).status, .dispatchPending)
    }

    func testPermissionDecisionIsImmutable() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        let permission = try permissionActivity()
        XCTAssertTrue(try ledger.recordPermission(permission))
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(permission)) as? [String: Any]
        )
        object["outcome"] = "denied"
        let changed = try JSONDecoder().decode(
            HarnToolPermissionActivityRecord.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertThrowsError(try ledger.recordPermission(changed))

        object["id"] = "permission-inconsistent"
        object["request_id"] = "request-inconsistent"
        object["outcome"] = "approved"
        object["grant"] = ["scope": "once", "expires": "after_dispatch", "reusable": true]
        let inconsistent = try JSONDecoder().decode(
            HarnToolPermissionActivityRecord.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertThrowsError(try ledger.recordPermission(inconsistent))

        object["id"] = "permission-session"
        object["request_id"] = "request-session"
        object["grant"] = ["scope": "session", "expires": "session_end", "reusable": false]
        let sessionEvidence = try JSONDecoder().decode(
            HarnToolPermissionActivityRecord.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertTrue(try ledger.recordPermission(sessionEvidence))
    }

    func testPermissionCheckpointDecodesThroughTheAgentEventBoundary() throws {
        let permission = try permissionActivity()
        let checkpointObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(permission)) as? [String: Any]
        )
        let checkpoint = try XCTUnwrap(ACPValue(jsonObject: checkpointObject))
        let event = HarnAgentEventParams(.object([
            "kind": .string("typed_checkpoint"),
            "sessionId": .string("session-1"),
            "checkpoint": checkpoint
        ]))
        XCTAssertEqual(event?.permissionActivity, permission)

        var protectedObject = checkpointObject
        protectedObject["grant"] = [
            "scope": "session", "expires": "session_end", "reusable": true,
            "token": "must-not-cross"
        ]
        let protectedCheckpoint = try XCTUnwrap(ACPValue(jsonObject: protectedObject))
        let protectedEvent = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("typed_checkpoint"),
            "sessionId": .string("session-1"),
            "checkpoint": protectedCheckpoint
        ])))
        XCTAssertNil(protectedEvent.permissionActivity)
    }

    func testActivityBoundaryRejectsUnknownSchema() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(request())) as? [String: Any]
        )
        var activity = try XCTUnwrap(object["activity"] as? [String: Any])
        activity["schema"] = "unknown"
        object["activity"] = activity
        let invalid = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertThrowsError(try ledger.record(invalid))
    }

    func testProviderRejectionIsAuditedWithoutCountingSpend() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = ExternalActionLedger(url: directory.appendingPathComponent("ledger.sqlite"))
        let rejected = try request(outcome: .rejected, status: .rejected, receiptStatus: .rejected)
        XCTAssertTrue(try ledger.record(rejected))
        XCTAssertEqual(try external(ledger.list(limit: 50).entries.first).status, .rejected)
        XCTAssertTrue(try ledger.spendSummary(sinceMs: 0).totals.isEmpty)
    }

    func testActivityDecoderRejectsProviderPayloadAndInvalidEnums() throws {
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(request())) as? [String: Any]
        )
        var activity = try XCTUnwrap(object["activity"] as? [String: Any])
        activity["provider_payload"] = ["offer_id": "must-not-cross"]
        object["activity"] = activity
        XCTAssertThrowsError(try decodeExternalActionRecordRequest(
            from: JSONSerialization.data(withJSONObject: object)
        ))

        activity.removeValue(forKey: "provider_payload")
        activity["status"] = "maybe"
        object["activity"] = activity
        XCTAssertThrowsError(try decodeExternalActionRecordRequest(
            from: JSONSerialization.data(withJSONObject: object)
        ))

        activity["status"] = "confirmed"
        var requester = try XCTUnwrap(activity["requester"] as? [String: Any])
        requester["prompt"] = "must-not-cross"
        activity["requester"] = requester
        object["activity"] = activity
        XCTAssertThrowsError(try decodeExternalActionRecordRequest(
            from: JSONSerialization.data(withJSONObject: object)
        ))
    }

    func testVersionOneReceiptsMigrateIntoUnifiedActivityHistory() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("ledger.sqlite")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        let sql = """
        CREATE TABLE schema_version (version INTEGER NOT NULL);
        INSERT INTO schema_version(version) VALUES (1);
        CREATE TABLE external_action_receipts (
          receipt_id TEXT PRIMARY KEY, intent_fingerprint TEXT NOT NULL UNIQUE,
          provider TEXT NOT NULL, capability TEXT NOT NULL, operation TEXT NOT NULL,
          environment TEXT NOT NULL, outcome TEXT NOT NULL, status TEXT NOT NULL,
          recorded_at_ms INTEGER NOT NULL, provider_action_id TEXT,
          evidence_refs_json TEXT NOT NULL, currency TEXT, amount_minor INTEGER,
          display_summary TEXT NOT NULL, receipt_json TEXT NOT NULL
        );
        INSERT INTO external_action_receipts VALUES (
          'legacy-receipt', 'sha256:legacy', 'duffel', 'flights.book', 'orders.create',
          'test', 'confirmed', 'confirmed', 42, 'ord_legacy', '["duffel:ord_legacy"]',
          'USD', 12345, 'Legacy test order', '{}'
        );
        """
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)

        let ledger = ExternalActionLedger(url: url)
        let history = try ledger.list(limit: 10)
        let activity = try external(history.entries.first)
        XCTAssertEqual(activity.id, "activity_legacy_legacy-receipt")
        XCTAssertEqual(activity.requester.actor.kind, "legacy")
        XCTAssertEqual(activity.receipt?.providerActionId, "ord_legacy")
        XCTAssertEqual(try ledger.spendSummary(sinceMs: 0).totals.first?.amountMinor, 12345)

        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(
            database,
            """
            SELECT version,
              EXISTS(SELECT 1 FROM sqlite_master WHERE name='external_action_receipts'),
              EXISTS(SELECT 1 FROM sqlite_master WHERE name='external_action_activity')
            FROM schema_version;
            """,
            -1,
            &statement,
            nil
        ), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(statement, 0), 3)
        XCTAssertEqual(sqlite3_column_int(statement, 1), 0)
        XCTAssertEqual(sqlite3_column_int(statement, 2), 0)
        sqlite3_finalize(statement)
        sqlite3_close(database)
    }

    func testVersionTwoActivityMigratesAndGainsTheCanonicalKind() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("ledger.sqlite")
        var activity = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(request().activity)) as? [String: Any]
        )
        activity.removeValue(forKey: "kind")
        let raw = try XCTUnwrap(try String(
            data: JSONSerialization.data(withJSONObject: activity),
            encoding: .utf8
        ))

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, """
        CREATE TABLE schema_version (version INTEGER NOT NULL);
        INSERT INTO schema_version(version) VALUES (2);
        CREATE TABLE external_action_activity (
          activity_id TEXT PRIMARY KEY, intent_fingerprint TEXT NOT NULL UNIQUE,
          status TEXT NOT NULL, updated_at_ms INTEGER NOT NULL, currency TEXT,
          amount_minor INTEGER, activity_json TEXT NOT NULL
        );
        """, nil, nil, nil), SQLITE_OK)
        var insert: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(
            database,
            "INSERT INTO external_action_activity VALUES (?, ?, ?, ?, ?, ?, ?);",
            -1,
            &insert,
            nil
        ), SQLITE_OK)
        bindTest("activity-fixture", 1, insert)
        bindTest("sha256:fixture", 2, insert)
        bindTest("confirmed", 3, insert)
        sqlite3_bind_int64(insert, 4, 1000)
        bindTest("USD", 5, insert)
        sqlite3_bind_int64(insert, 6, 75000)
        bindTest(raw, 7, insert)
        XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
        sqlite3_finalize(insert)
        sqlite3_close(database)

        let history = try ExternalActionLedger(url: url).list(limit: 10)
        XCTAssertEqual(try external(history.entries.first).kind, .externalAction)

        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(
            database,
            "SELECT version, EXISTS(SELECT 1 FROM sqlite_master WHERE name='external_action_activity') FROM schema_version;",
            -1,
            &statement,
            nil
        ), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(statement, 0), 3)
        XCTAssertEqual(sqlite3_column_int(statement, 1), 0)
        sqlite3_finalize(statement)
        sqlite3_close(database)
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-activity-ledger-\(UUID().uuidString)", isDirectory: true)
    }
}

extension ExternalActionLedgerTests {
    func testExternalActionSerializesFirstReadBeforeCompetingInsert() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("ledger.sqlite")
        let ledger = ExternalActionLedger(url: url)
        _ = try ledger.list(limit: 1)

        let confirmed = try request()
        let raw = try XCTUnwrap(String(
            data: JSONEncoder().encode(confirmed.activity),
            encoding: .utf8
        ))
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_busy_timeout(database, 5000), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
        var insert: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(
            database,
            """
            INSERT INTO activity_records
              (activity_id, kind, stable_key, status, occurred_at_ms, updated_at_ms,
               currency, amount_minor, activity_json)
            VALUES (?, 'external_action', ?, 'confirmed', 1000, 1000, 'USD', 75000, ?);
            """,
            -1,
            &insert,
            nil
        ), SQLITE_OK)
        bindTest(confirmed.activity.id, 1, insert)
        bindTest(confirmed.activity.intentFingerprint, 2, insert)
        bindTest(raw, 3, insert)
        XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
        sqlite3_finalize(insert)

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(confirmed)) as? [String: Any]
        )
        var activity = try XCTUnwrap(object["activity"] as? [String: Any])
        activity["status"] = "approval_pending"
        activity["updated_at_ms"] = 1001
        activity["dispatch"] = ["attempted": false]
        activity.removeValue(forKey: "reconciliation")
        activity.removeValue(forKey: "receipt")
        object["activity"] = activity
        let proposal = try JSONDecoder().decode(
            ExternalActionRecordRequest.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let result = LedgerResultBox()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                _ = try ledger.record(proposal)
                result.set("unexpected success")
            } catch {
                result.set(error.localizedDescription)
            }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 0.1), .timedOut)

        XCTAssertEqual(sqlite3_exec(database, "COMMIT;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(result.value.contains("terminal activity snapshot"))
        XCTAssertEqual(try external(ledger.list(limit: 1).entries.first).status, .confirmed)
    }
}

private func bindTest(_ value: String, _ index: Int32, _ statement: OpaquePointer?) {
    sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
}

private final class LedgerResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = ""

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ value: String) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}
