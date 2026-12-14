//
//  ExternalActionLedger.swift
//  BurinCore
//
//  One local activity store shared by Burin's product surfaces.
//

import CSQLite
import Foundation

private let activitySchemaVersion: Int64 = 3
private let activitySQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private struct StoredActivitySnapshot {
    let kind: String
    let stableKey: String
    let updatedAtMs: Int64
    let raw: String
}

private struct ActivityRow {
    let id: String
    let kind: String
    let stableKey: String
    let status: String
    let occurredAtMs: Int64
    let updatedAtMs: Int64
    let currency: String?
    let amountMinor: Int64?
    let json: String
}

private struct ValidatedTextField {
    let name: String
    let value: String
    let maximum: Int
}

public final class ExternalActionLedger: Sendable {
    public static let shared = ExternalActionLedger(
        url: URL(fileURLWithPath: BurinPlatformPaths.burinFile("external-actions.sqlite"))
    )

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func record(_ request: ExternalActionRecordRequest) throws -> Bool {
        let activity = request.activity
        try validate(activity)
        let raw = try canonicalJSON(activity)
        return try withWriteTransaction { database in
            if let existing = try existingActivity(activity.id, database: database) {
                guard existing.kind == HarnActivityKind.externalAction.rawValue,
                      existing.stableKey == activity.intentFingerprint
                else {
                    throw ExternalActionLedgerError.invalidInput("activity id is already bound to another intent")
                }
                if existing.raw == raw {
                    return false
                }
                guard sameExternalActionIdentity(existing.raw, activity) else {
                    throw ExternalActionLedgerError.invalidInput(
                        "activity update changes immutable intent or requester facts"
                    )
                }
                guard activity.updatedAtMs >= existing.updatedAtMs else {
                    throw ExternalActionLedgerError.invalidInput("activity update is older than the stored snapshot")
                }
                guard storedExternalAction(existing.raw)?.status.isTerminal != true else {
                    throw ExternalActionLedgerError.invalidInput(
                        "terminal activity snapshot may only replay identically"
                    )
                }
                guard storedExternalAction(existing.raw)?.status.canAdvance(to: activity.status) == true else {
                    throw ExternalActionLedgerError.invalidInput(
                        "activity progress may not move backward"
                    )
                }
            }
            try insert(ActivityRow(
                id: activity.id,
                kind: HarnActivityKind.externalAction.rawValue,
                stableKey: activity.intentFingerprint,
                status: activity.status.rawValue,
                occurredAtMs: activity.updatedAtMs,
                updatedAtMs: activity.updatedAtMs,
                currency: activity.externalSpend?.currency,
                amountMinor: activity.externalSpend?.amountMinor,
                json: raw
            ), database: database)
            return true
        }
    }

    private func sameExternalActionIdentity(
        _ storedJSON: String,
        _ incoming: HarnExternalActionActivityRecord
    ) -> Bool {
        guard let stored = storedExternalAction(storedJSON) else {
            return false
        }
        return stored.actionId == incoming.actionId
            && stored.intentFingerprint == incoming.intentFingerprint
            && stored.provider == incoming.provider
            && stored.capability == incoming.capability
            && stored.operation == incoming.operation
            && stored.environment == incoming.environment
            && stored.summary == incoming.summary
            && stored.externalSpend == incoming.externalSpend
            && stored.requester == incoming.requester
    }

    private func storedExternalAction(_ raw: String) -> HarnExternalActionActivityRecord? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(HarnExternalActionActivityRecord.self, from: data)
    }

    /// Persist one immutable permission decision. The evidence may say that a
    /// session grant was reusable, but no grant token or reusable authority is
    /// stored here.
    public func recordPermission(_ activity: HarnToolPermissionActivityRecord) throws -> Bool {
        try validate(activity)
        guard activity.occurredAtMs >= 0 else {
            throw ExternalActionLedgerError.invalidInput("permission activity time is invalid")
        }
        let occurredAtMs = activity.occurredAtMs
        let raw = try canonicalJSON(activity)
        return try withWriteTransaction { database in
            if let existing = try existingActivity(activity.id, database: database) {
                guard existing.kind == HarnActivityKind.toolPermission.rawValue,
                      existing.stableKey == activity.requestId
                else {
                    throw ExternalActionLedgerError.invalidInput("activity id is already bound to another decision")
                }
                if existing.raw == raw {
                    return false
                }
                throw ExternalActionLedgerError.invalidInput("permission activity is immutable")
            }
            try insert(ActivityRow(
                id: activity.id,
                kind: HarnActivityKind.toolPermission.rawValue,
                stableKey: activity.requestId,
                status: activity.outcome.rawValue,
                occurredAtMs: occurredAtMs,
                updatedAtMs: occurredAtMs,
                currency: nil,
                amountMinor: nil,
                json: raw
            ), database: database)
            return true
        }
    }

    public func list(limit: Int) throws -> ActivityLedgerView {
        try withDatabase { database in
            let statement = try prepare(database, """
            SELECT kind, activity_json FROM activity_records
            ORDER BY updated_at_ms DESC, activity_id DESC LIMIT ?;
            """)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(max(1, min(limit, 200))))
            var entries: [ActivityEntry] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let data = text(statement, 1).data(using: .utf8) else {
                    throw ExternalActionLedgerError.database("stored activity is not UTF-8")
                }
                switch text(statement, 0) {
                case HarnActivityKind.externalAction.rawValue:
                    try entries.append(.externalAction(
                        JSONDecoder().decode(HarnExternalActionActivityRecord.self, from: data)
                    ))
                case HarnActivityKind.toolPermission.rawValue:
                    try entries.append(.toolPermission(
                        JSONDecoder().decode(HarnToolPermissionActivityRecord.self, from: data)
                    ))
                case let kind:
                    throw ExternalActionLedgerError.database("stored activity kind `\(kind)` is unsupported")
                }
            }
            return ActivityLedgerView(entries: entries)
        }
    }

    public func spendSummary(sinceMs: Int64) throws -> ExternalActionSpendSummary {
        try withDatabase { database in
            let statement = try prepare(database, """
            SELECT currency, COALESCE(SUM(amount_minor), 0), COUNT(*)
            FROM activity_records
            WHERE kind = 'external_action' AND updated_at_ms >= ?
              AND status = 'confirmed' AND amount_minor IS NOT NULL
            GROUP BY currency ORDER BY currency;
            """)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, sinceMs)
            var totals: [ExternalActionSpendTotal] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                totals.append(ExternalActionSpendTotal(
                    currency: text(statement, 0),
                    amountMinor: sqlite3_column_int64(statement, 1),
                    confirmedActions: sqlite3_column_int64(statement, 2)
                ))
            }
            return ExternalActionSpendSummary(
                schema: "burin.external_action_spend_summary.v1",
                sinceMs: sinceMs,
                totals: totals
            )
        }
    }

    private func existingActivity(_ id: String, database: OpaquePointer) throws -> StoredActivitySnapshot? {
        let statement = try prepare(database, """
        SELECT kind, stable_key, updated_at_ms, activity_json
        FROM activity_records WHERE activity_id = ?;
        """)
        defer { sqlite3_finalize(statement) }
        bind(id, to: 1, in: statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return StoredActivitySnapshot(
            kind: text(statement, 0),
            stableKey: text(statement, 1),
            updatedAtMs: sqlite3_column_int64(statement, 2),
            raw: text(statement, 3)
        )
    }

    private func insert(_ row: ActivityRow, database: OpaquePointer) throws {
        let statement = try prepare(database, """
        INSERT INTO activity_records
          (activity_id, kind, stable_key, status, occurred_at_ms, updated_at_ms,
           currency, amount_minor, activity_json)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(activity_id) DO UPDATE SET
          status=excluded.status,
          updated_at_ms=excluded.updated_at_ms,
          currency=excluded.currency,
          amount_minor=excluded.amount_minor,
          activity_json=excluded.activity_json;
        """)
        defer { sqlite3_finalize(statement) }
        bind(row.id, to: 1, in: statement)
        bind(row.kind, to: 2, in: statement)
        bind(row.stableKey, to: 3, in: statement)
        bind(row.status, to: 4, in: statement)
        sqlite3_bind_int64(statement, 5, row.occurredAtMs)
        sqlite3_bind_int64(statement, 6, row.updatedAtMs)
        bind(row.currency, to: 7, in: statement)
        bind(row.amountMinor, to: 8, in: statement)
        bind(row.json, to: 9, in: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError(database) }
    }

    private func validate(_ activity: HarnExternalActionActivityRecord) throws {
        guard activity.schema == "harn.external_action_activity.v1",
              activity.kind == .externalAction,
              activity.updatedAtMs >= 0
        else {
            throw ExternalActionLedgerError.invalidInput("unsupported external-action activity")
        }
        try validateTextFields([
            .init(name: "id", value: activity.id, maximum: 512),
            .init(name: "action_id", value: activity.actionId, maximum: 256),
            .init(name: "intent_fingerprint", value: activity.intentFingerprint, maximum: 256),
            .init(name: "provider", value: activity.provider, maximum: 128),
            .init(name: "capability", value: activity.capability, maximum: 128),
            .init(name: "operation", value: activity.operation, maximum: 128),
            .init(name: "summary", value: activity.summary, maximum: 1024),
            .init(name: "requester.actor.kind", value: activity.requester.actor.kind, maximum: 128),
            .init(name: "requester.actor.id", value: activity.requester.actor.id, maximum: 256)
        ])
        if let effectFingerprint = activity.effectFingerprint {
            try validateText("effect_fingerprint", effectFingerprint, maximum: 256)
        }
        guard activity.policyEvaluations.count <= 16 else {
            throw ExternalActionLedgerError.invalidInput("too many policy evaluations")
        }
        for evaluation in activity.policyEvaluations {
            try validateText("policy.reason_code", evaluation.reasonCode, maximum: 256)
            if let id = evaluation.policyId {
                try validateText("policy.policy_id", id, maximum: 256)
            }
        }
        for (name, value) in [
            ("requester.agent_id", activity.requester.agentId),
            ("requester.model_provider", activity.requester.modelProvider),
            ("requester.model_id", activity.requester.modelId),
            ("requester.session_id", activity.requester.sessionId),
            ("requester.run_id", activity.requester.runId)
        ] where value != nil {
            try validateText(name, value!, maximum: 512)
        }
        if let decision = activity.decision {
            try validateText("decision.reason_code", decision.reasonCode, maximum: 256)
            guard decision.decidedAtMs >= 0 else {
                throw ExternalActionLedgerError.invalidInput("decision time is invalid")
            }
        }
        if let authorization = activity.authorization,
           authorization.expiresAtMs < authorization.issuedAtMs || authorization.issuedAtMs < 0 {
            throw ExternalActionLedgerError.invalidInput("authorization lifetime is invalid")
        }
        if let adapter = activity.dispatch.adapterId {
            try validateText("dispatch.adapter_id", adapter, maximum: 256)
        }
        if let money = activity.externalSpend {
            guard money.amountMinor >= 0, money.currency.utf8.count == 3,
                  money.currency.allSatisfy({ $0.isASCII && $0.isLetter })
            else {
                throw ExternalActionLedgerError.invalidInput("external spend is invalid")
            }
        }
        if let disclosure = activity.disclosure {
            try validate(disclosure)
        }
        if let retry = activity.retry {
            try validate(retry)
        }
        if let receipt = activity.receipt {
            try validate(receipt, matches: activity)
        }
    }

    private func validate(_ activity: HarnToolPermissionActivityRecord) throws {
        guard activity.schema == "harn.tool_permission_activity.v1",
              activity.kind == .toolPermission
        else {
            throw ExternalActionLedgerError.invalidInput("unsupported permission activity")
        }
        guard activity.occurredAtMs >= 0 else {
            throw ExternalActionLedgerError.invalidInput("permission activity time is invalid")
        }
        try validateTextFields([
            .init(name: "permission.id", value: activity.id, maximum: 512),
            .init(name: "permission.request_id", value: activity.requestId, maximum: 512),
            .init(name: "permission.tool_name", value: activity.toolName, maximum: 256),
            .init(name: "permission.requester.session_id", value: activity.requester.sessionId, maximum: 512)
        ])
        guard activity.scope.capabilities.count <= 64,
              activity.policyEvaluations.count <= 16
        else {
            throw ExternalActionLedgerError.invalidInput("permission activity evidence is too large")
        }
        for capability in activity.scope.capabilities {
            try validateText("permission.capability", capability, maximum: 256)
        }
        for evaluation in activity.policyEvaluations {
            if let id = evaluation.ruleId {
                try validateText("permission.rule_id", id, maximum: 256)
            }
            guard evaluation.riskLabels.count <= 32 else {
                throw ExternalActionLedgerError.invalidInput("permission risk evidence is too large")
            }
            for label in evaluation.riskLabels {
                try validateText("permission.risk_label", label, maximum: 128)
            }
        }
        if let grant = activity.grant {
            let consistent = switch (grant.scope, grant.expires, grant.reusable) {
            case (.once, .afterDispatch, false), (.session, .sessionEnd, false): true
            default: false
            }
            guard consistent else {
                throw ExternalActionLedgerError.invalidInput(
                    "permission grant evidence is internally inconsistent"
                )
            }
        }
    }

    private func validate(
        _ receipt: HarnExternalActionReceipt,
        matches activity: HarnExternalActionActivityRecord
    ) throws {
        guard receipt.schema == "harn.external_action_receipt.v1",
              receipt.recordedAtMs >= 0,
              receipt.intentFingerprint == activity.intentFingerprint,
              receipt.actionId == activity.actionId,
              (receipt.effectFingerprint ?? receipt.intentFingerprint)
                  == (activity.effectFingerprint ?? activity.intentFingerprint),
              receipt.provider == activity.provider,
              receipt.capability == activity.capability,
              receipt.operation == activity.operation,
              receipt.environment == activity.environment,
              receipt.status.rawValue == activity.status.rawValue,
              receipt.dispatchAttempted == activity.dispatch.attempted,
              receipt.retry == activity.retry
        else {
            throw ExternalActionLedgerError.invalidInput("receipt does not match its activity")
        }
        let statusMatchesOutcome = switch (receipt.outcome, receipt.status) {
        case (.confirmed, .confirmed), (.denied, .denied),
             (.failedBeforeDispatch, .failedBeforeDispatch), (.rejected, .rejected),
             (.indeterminate, .reconciliationRequired): true
        default: false
        }
        let dispatchMatchesOutcome = switch receipt.outcome {
        case .confirmed, .rejected, .indeterminate: receipt.dispatchAttempted
        case .denied, .failedBeforeDispatch: !receipt.dispatchAttempted
        }
        guard statusMatchesOutcome, dispatchMatchesOutcome, receipt.evidenceRefs.count <= 128,
              (receipt.status == .reconciliationRequired) == (receipt.nextAction == .reconcile)
        else {
            throw ExternalActionLedgerError.invalidInput("receipt outcome or recovery state is invalid")
        }
        try validateTextFields([
            .init(name: "receipt.id", value: receipt.id, maximum: 512),
            .init(name: "receipt.action_id", value: receipt.actionId, maximum: 256),
            .init(name: "receipt.idempotency_key", value: receipt.idempotencyKey, maximum: 512),
            .init(name: "receipt.adapter_id", value: receipt.adapterId, maximum: 256)
        ])
        if let effectFingerprint = receipt.effectFingerprint {
            try validateText("receipt.effect_fingerprint", effectFingerprint, maximum: 256)
        }
        for evidence in receipt.evidenceRefs {
            try validateText("evidence_ref", evidence, maximum: 1024)
        }
        if let disclosure = receipt.disclosure {
            try validate(disclosure)
        }
        if let retry = receipt.retry {
            try validate(retry)
            guard retry.previousActionId != receipt.actionId,
                  retry.previousReceiptId != receipt.id
            else {
                throw ExternalActionLedgerError.invalidInput("external-action retry may not link to itself")
            }
        }
    }

    private func validate(_ retry: HarnExternalActionRetryLink) throws {
        guard retry.schema == "harn.external_action_retry_link.v1" else {
            throw ExternalActionLedgerError.invalidInput("external-action retry lineage is invalid")
        }
        try validateTextFields([
            .init(name: "retry.previous_action_id", value: retry.previousActionId, maximum: 256),
            .init(name: "retry.previous_receipt_id", value: retry.previousReceiptId, maximum: 512)
        ])
    }

    private func validate(_ disclosure: HarnExternalActionDisclosureReceipt) throws {
        try validateText("disclosure.recipient", disclosure.recipient, maximum: 300)
        try validateText("disclosure.purpose", disclosure.purpose, maximum: 500)
        guard (1 ... 6).contains(disclosure.fieldClasses.count) else {
            throw ExternalActionLedgerError.invalidInput("disclosure field classes are invalid")
        }
    }

    private func validateText(_ name: String, _ value: String, maximum: Int) throws {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.utf8.count <= maximum,
              normalized.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else {
            throw ExternalActionLedgerError.invalidInput("\(name) is invalid")
        }
    }

    private func validateTextFields(_ fields: [ValidatedTextField]) throws {
        for field in fields {
            try validateText(field.name, field.value, maximum: field.maximum)
        }
    }

    private func canonicalJSON(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        guard data.count <= 131_072, let raw = String(data: data, encoding: .utf8) else {
            throw ExternalActionLedgerError.invalidInput("activity record is too large")
        }
        return raw
    }

    private func withDatabase<Value>(_ body: (OpaquePointer) throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
            defer {
                if let database {
                    sqlite3_close(database)
                }
            }
            throw databaseError(database)
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5000)
        try migrate(database)
        return try body(database)
    }

    /// Acquire SQLite's writer lease before reading a lifecycle. This closes
    /// the absent-row race without duplicating Harn's status-transition policy
    /// in SQL.
    private func withWriteTransaction<Value>(
        _ body: (OpaquePointer) throws -> Value
    ) throws -> Value {
        try withDatabase { database in
            try execute(database, "BEGIN IMMEDIATE;")
            do {
                let result = try body(database)
                try execute(database, "COMMIT;")
                return result
            } catch {
                try? execute(database, "ROLLBACK;")
                throw error
            }
        }
    }
}

private func migrate(_ database: OpaquePointer) throws {
    try execute(database, "PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; BEGIN IMMEDIATE;")
    do {
        try execute(database, "CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL);")
        switch try schemaVersion(database) {
        case activitySchemaVersion:
            try createActivityTable(database)
        case 2:
            try migrateVersionTwo(database)
        case 1, nil:
            try migrateVersionOne(database)
        case let version?:
            throw ExternalActionLedgerError.database("unsupported activity ledger schema \(version)")
        }
        try execute(database, "COMMIT;")
    } catch {
        try? execute(database, "ROLLBACK;")
        throw error
    }
}

private func createActivityTable(_ database: OpaquePointer) throws {
    try execute(database, """
    CREATE TABLE IF NOT EXISTS activity_records (
      activity_id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      stable_key TEXT NOT NULL,
      status TEXT NOT NULL,
      occurred_at_ms INTEGER NOT NULL,
      updated_at_ms INTEGER NOT NULL,
      currency TEXT,
      amount_minor INTEGER,
      activity_json TEXT NOT NULL,
      UNIQUE(kind, stable_key)
    );
    CREATE INDEX IF NOT EXISTS activity_records_time
      ON activity_records(updated_at_ms DESC, activity_id DESC);
    CREATE INDEX IF NOT EXISTS activity_records_external_spend
      ON activity_records(kind, status, currency, updated_at_ms)
      WHERE amount_minor IS NOT NULL;
    """)
}

private func migrateVersionOne(_ database: OpaquePointer) throws {
    try createVersionTwoTable(database)
    if try tableExists(database, "external_action_receipts") {
        let statement = try prepare(database, """
        SELECT receipt_id, intent_fingerprint, provider, capability, operation, environment,
               outcome, status, recorded_at_ms, provider_action_id, evidence_refs_json,
               currency, amount_minor, display_summary
        FROM external_action_receipts ORDER BY receipt_id;
        """)
        var rows: [[String: Any]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(legacyActivityJSON(statement))
        }
        sqlite3_finalize(statement)
        for json in rows {
            let data = try JSONSerialization.data(withJSONObject: json)
            let activity = try JSONDecoder().decode(HarnExternalActionActivityRecord.self, from: data)
            try insertVersionTwo(activity, raw: canonicalJSON(activity), database: database)
        }
        try execute(database, "DROP TABLE external_action_receipts;")
    }
    try setSchemaVersion(2, database: database)
    try migrateVersionTwo(database)
}

private func migrateVersionTwo(_ database: OpaquePointer) throws {
    try createActivityTable(database)
    if try tableExists(database, "external_action_activity") {
        let statement = try prepare(database, "SELECT activity_json FROM external_action_activity ORDER BY activity_id;")
        var rows: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(text(statement, 0))
        }
        sqlite3_finalize(statement)
        for raw in rows {
            guard let data = raw.data(using: .utf8),
                  var json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                throw ExternalActionLedgerError.database("stored version-two activity is invalid")
            }
            json["kind"] = json["kind"] ?? HarnActivityKind.externalAction.rawValue
            let canonicalData = try JSONSerialization.data(withJSONObject: json)
            let activity = try JSONDecoder().decode(HarnExternalActionActivityRecord.self, from: canonicalData)
            try insertMigrated(activity, raw: canonicalJSON(activity), database: database)
        }
        try execute(database, "DROP TABLE external_action_activity;")
    }
    try setSchemaVersion(activitySchemaVersion, database: database)
}

private func createVersionTwoTable(_ database: OpaquePointer) throws {
    try execute(database, """
    CREATE TABLE IF NOT EXISTS external_action_activity (
      activity_id TEXT PRIMARY KEY,
      intent_fingerprint TEXT NOT NULL UNIQUE,
      status TEXT NOT NULL,
      updated_at_ms INTEGER NOT NULL,
      currency TEXT,
      amount_minor INTEGER,
      activity_json TEXT NOT NULL
    );
    """)
}

private func insertVersionTwo(
    _ activity: HarnExternalActionActivityRecord,
    raw: String,
    database: OpaquePointer
) throws {
    let statement = try prepare(database, """
    INSERT INTO external_action_activity
      (activity_id, intent_fingerprint, status, updated_at_ms, currency, amount_minor, activity_json)
    VALUES (?, ?, ?, ?, ?, ?, ?);
    """)
    defer { sqlite3_finalize(statement) }
    bind(activity.id, to: 1, in: statement)
    bind(activity.intentFingerprint, to: 2, in: statement)
    bind(activity.status.rawValue, to: 3, in: statement)
    sqlite3_bind_int64(statement, 4, activity.updatedAtMs)
    bind(activity.externalSpend?.currency, to: 5, in: statement)
    bind(activity.externalSpend?.amountMinor, to: 6, in: statement)
    bind(raw, to: 7, in: statement)
    guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError(database) }
}

private func insertMigrated(
    _ activity: HarnExternalActionActivityRecord,
    raw: String,
    database: OpaquePointer
) throws {
    let statement = try prepare(database, """
    INSERT INTO activity_records
      (activity_id, kind, stable_key, status, occurred_at_ms, updated_at_ms,
       currency, amount_minor, activity_json)
    VALUES (?, 'external_action', ?, ?, ?, ?, ?, ?, ?);
    """)
    defer { sqlite3_finalize(statement) }
    bind(activity.id, to: 1, in: statement)
    bind(activity.intentFingerprint, to: 2, in: statement)
    bind(activity.status.rawValue, to: 3, in: statement)
    sqlite3_bind_int64(statement, 4, activity.updatedAtMs)
    sqlite3_bind_int64(statement, 5, activity.updatedAtMs)
    bind(activity.externalSpend?.currency, to: 6, in: statement)
    bind(activity.externalSpend?.amountMinor, to: 7, in: statement)
    bind(raw, to: 8, in: statement)
    guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError(database) }
}

private func legacyActivityJSON(_ statement: OpaquePointer) -> [String: Any] {
    let receiptID = text(statement, 0)
    let fingerprint = text(statement, 1)
    let outcome = text(statement, 6)
    let status = text(statement, 7)
    let updatedAt = sqlite3_column_int64(statement, 8)
    let dispatched = ["confirmed", "rejected", "indeterminate"].contains(outcome)
    let evidence = (try? JSONSerialization.jsonObject(
        with: Data(text(statement, 10).utf8)
    ) as? [String]) ?? []
    var receipt: [String: Any] = [
        "schema": "harn.external_action_receipt.v1", "id": receiptID,
        "action_id": receiptID, "intent_fingerprint": fingerprint,
        "idempotency_key": "legacy:\(receiptID)", "provider": text(statement, 2),
        "capability": text(statement, 3), "operation": text(statement, 4),
        "environment": text(statement, 5), "adapter_id": "legacy_import",
        "outcome": outcome, "status": status,
        "next_action": status == "reconciliation_required" ? "reconcile" : "none",
        "dispatch_attempted": dispatched, "recorded_at_ms": updatedAt,
        "evidence_refs": evidence
    ]
    if let providerID = optionalText(statement, 9) {
        receipt["provider_action_id"] = providerID
    }
    var activity: [String: Any] = [
        "schema": "harn.external_action_activity.v1", "kind": "external_action",
        "id": "activity_legacy_\(receiptID)", "action_id": receiptID,
        "intent_fingerprint": fingerprint, "provider": text(statement, 2),
        "capability": text(statement, 3), "operation": text(statement, 4),
        "environment": text(statement, 5), "summary": text(statement, 13),
        "status": status, "updated_at_ms": updatedAt,
        "requester": ["actor": ["kind": "legacy", "id": "local"]],
        "policy_evaluations": [], "dispatch": ["attempted": dispatched, "adapter_id": "legacy_import"],
        "reconciliation": [
            "attempted": false,
            "status": status == "reconciliation_required" ? "indeterminate" : "not_needed"
        ],
        "receipt": receipt
    ]
    if let currency = optionalText(statement, 11), let amount = optionalInt64(statement, 12) {
        activity["external_spend"] = ["currency": currency, "amount_minor": amount]
    }
    return activity
}

private func canonicalJSON(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(value)
    guard let raw = String(data: data, encoding: .utf8) else {
        throw ExternalActionLedgerError.database("could not encode migrated activity")
    }
    return raw
}

private func schemaVersion(_ database: OpaquePointer) throws -> Int64? {
    let statement = try prepare(database, "SELECT version FROM schema_version LIMIT 1;")
    defer { sqlite3_finalize(statement) }
    return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int64(statement, 0) : nil
}

private func setSchemaVersion(_ version: Int64, database: OpaquePointer) throws {
    try execute(database, "DELETE FROM schema_version;")
    let statement = try prepare(database, "INSERT INTO schema_version(version) VALUES (?);")
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_int64(statement, 1, version)
    guard sqlite3_step(statement) == SQLITE_DONE else { throw databaseError(database) }
}

private func tableExists(_ database: OpaquePointer, _ name: String) throws -> Bool {
    let statement = try prepare(database, """
    SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?);
    """)
    defer { sqlite3_finalize(statement) }
    bind(name, to: 1, in: statement)
    return sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1
}

private func execute(_ database: OpaquePointer, _ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(database, sql, nil, nil, &error) == SQLITE_OK else {
        let detail = error.map { String(cString: $0) } ?? "unknown SQLite error"
        sqlite3_free(error)
        throw ExternalActionLedgerError.database(detail)
    }
}

private func prepare(_ database: OpaquePointer, _ sql: String) throws -> OpaquePointer {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
        throw databaseError(database)
    }
    return statement
}

private func databaseError(_ database: OpaquePointer?) -> ExternalActionLedgerError {
    guard let database else { return .database("could not open database") }
    return .database(String(cString: sqlite3_errmsg(database)))
}

private func bind(_ value: String?, to index: Int32, in statement: OpaquePointer) {
    guard let value else { sqlite3_bind_null(statement, index); return }
    sqlite3_bind_text(statement, index, value, -1, activitySQLiteTransient)
}

private func bind(_ value: Int64?, to index: Int32, in statement: OpaquePointer) {
    guard let value else { sqlite3_bind_null(statement, index); return }
    sqlite3_bind_int64(statement, index, value)
}

private func text(_ statement: OpaquePointer, _ column: Int32) -> String {
    guard let value = sqlite3_column_text(statement, column) else { return "" }
    return String(cString: value)
}

private func optionalText(_ statement: OpaquePointer, _ column: Int32) -> String? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
    return text(statement, column)
}

private func optionalInt64(_ statement: OpaquePointer, _ column: Int32) -> Int64? {
    guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
    return sqlite3_column_int64(statement, column)
}
