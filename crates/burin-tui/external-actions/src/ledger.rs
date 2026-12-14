//! Typed activity validation and local SQLite audit persistence.

use std::path::{Path, PathBuf};

use burin_tui_protocol::{
    HarnActivityKind, HarnExternalActionActivityStatus, HarnExternalActionEnvironment,
    HarnExternalActionMoney, HarnExternalActionNextAction, HarnExternalActionOutcome,
    HarnExternalActionReceiptStatus, HarnExternalActionReconciliationStatus,
    HarnToolPermissionActivityRecord,
};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};

use crate::{
    ActivityActor, ActivityDispatch, ActivityEntry, ActivityReconciliation, ActivityRecord,
    ActivityRequester, LedgerView, Money, ReceiptRecord, RecordResult, SpendSummary, SpendTotal,
};

pub const SCHEMA_VERSION: i64 = 3;

/// How long one ledger operation waits for another process's lock.
const BUSY_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

#[derive(Debug)]
pub struct Ledger {
    path: PathBuf,
}

impl Ledger {
    pub fn open_default() -> Result<Self, String> {
        let root = burin_tui_util::paths::burin_home()
            .ok_or_else(|| "Burin home is unavailable; activity was not recorded".to_string())?;
        Self::open(root.join("external-actions.sqlite"))
    }

    pub fn open(path: impl Into<PathBuf>) -> Result<Self, String> {
        let ledger = Self { path: path.into() };
        if let Some(parent) = ledger.path.parent() {
            std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
        ledger.with_connection(migrate)?;
        Ok(ledger)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Insert or advance the one snapshot for an exact Harn activity id.
    pub fn record(&self, activity: &ActivityRecord) -> Result<RecordResult, String> {
        validate_activity(activity)?;
        let activity_json = serde_json::to_string(activity).map_err(|error| error.to_string())?;
        validate_record_size(&activity_json)?;
        self.with_write_transaction(|connection| {
            if let Some(existing) = existing_activity(connection, &activity.id)? {
                if existing.kind != "external_action"
                    || existing.stable_key != activity.intent_fingerprint
                {
                    return Err("activity id is already bound to another intent".to_string());
                }
                let stored: ActivityRecord = serde_json::from_str(&existing.raw)
                    .map_err(|error| format!("stored activity is invalid: {error}"))?;
                if stored == *activity {
                    return Ok(RecordResult {
                        recorded: false,
                        activity_id: activity.id.clone(),
                    });
                }
                if !same_external_action_identity(&stored, activity) {
                    return Err(
                        "activity update changes immutable intent or requester facts".to_string(),
                    );
                }
                if activity.updated_at_ms < existing.updated_at_ms {
                    return Err("activity update is older than the stored snapshot".to_string());
                }
                if stored.status.is_terminal() {
                    return Err(
                        "terminal activity snapshot may only replay identically".to_string()
                    );
                }
                if !stored.status.can_advance_to(activity.status) {
                    return Err("activity progress may not move backward".to_string());
                }
            }
            insert_external_activity(connection, activity, &activity_json)?;
            Ok(RecordResult {
                recorded: true,
                activity_id: activity.id.clone(),
            })
        })
    }

    /// Persist one immutable, value-free permission decision. A replay of the
    /// same event is a no-op (whether it arrives under the same event id or a
    /// regenerated one); the same id or the same request with different facts
    /// is rejected.
    pub fn record_permission(
        &self,
        activity: &HarnToolPermissionActivityRecord,
    ) -> Result<RecordResult, String> {
        validate_permission_activity(activity)?;
        let activity_json = serde_json::to_string(activity).map_err(|error| error.to_string())?;
        validate_record_size(&activity_json)?;
        let occurred_at_ms = i64::try_from(activity.occurred_at_ms)
            .map_err(|_| "permission activity time is too large".to_string())?;
        let stable_key = permission_stable_key(activity);
        self.with_write_transaction(|connection| {
            if let Some(existing) = existing_activity(connection, &activity.id)? {
                if existing.kind != "tool_permission" || existing.stable_key != stable_key {
                    return Err("activity id is already bound to another decision".to_string());
                }
                let stored: HarnToolPermissionActivityRecord = serde_json::from_str(&existing.raw)
                    .map_err(|error| format!("stored permission activity is invalid: {error}"))?;
                if stored == *activity {
                    return Ok(RecordResult {
                        recorded: false,
                        activity_id: activity.id.clone(),
                    });
                }
                return Err("permission activity is immutable".to_string());
            }
            if let Some(existing) =
                existing_activity_by_stable_key(connection, "tool_permission", &stable_key)?
            {
                let stored: HarnToolPermissionActivityRecord = serde_json::from_str(&existing.raw)
                    .map_err(|error| format!("stored permission activity is invalid: {error}"))?;
                if permission_facts_match(&stored, activity) {
                    return Ok(RecordResult {
                        recorded: false,
                        activity_id: stored.id.clone(),
                    });
                }
                return Err("permission request already has a recorded decision".to_string());
            }
            insert_activity_row(
                connection,
                ActivityRow {
                    id: &activity.id,
                    kind: "tool_permission",
                    stable_key: &stable_key,
                    status: activity.outcome.as_str(),
                    occurred_at_ms,
                    updated_at_ms: occurred_at_ms,
                    currency: None,
                    amount_minor: None,
                    json: &activity_json,
                },
            )?;
            Ok(RecordResult {
                recorded: true,
                activity_id: activity.id.clone(),
            })
        })
    }

    pub fn list(&self, limit: usize) -> Result<LedgerView, String> {
        self.with_connection(|connection| {
            let mut statement = connection
                .prepare(
                    "SELECT kind, activity_json FROM activity_records
                     ORDER BY updated_at_ms DESC, activity_id DESC LIMIT ?1",
                )
                .map_err(|error| error.to_string())?;
            let rows = statement
                .query_map([limit.clamp(1, 200) as i64], |row| {
                    Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
                })
                .map_err(|error| error.to_string())?;
            let entries = rows
                .map(|row| {
                    let (kind, raw) = row.map_err(|error| error.to_string())?;
                    match kind.as_str() {
                        "external_action" => serde_json::from_str::<ActivityRecord>(&raw)
                            .map(Box::new)
                            .map(ActivityEntry::ExternalAction)
                            .map_err(|error| error.to_string()),
                        "tool_permission" => {
                            serde_json::from_str::<HarnToolPermissionActivityRecord>(&raw)
                                .map(Box::new)
                                .map(ActivityEntry::ToolPermission)
                                .map_err(|error| error.to_string())
                        }
                        _ => Err(format!("stored activity kind `{kind}` is unsupported")),
                    }
                })
                .collect::<Result<Vec<_>, _>>()?;
            Ok(LedgerView {
                schema: "burin.activity.v1",
                entries,
            })
        })
    }

    pub fn spend_summary(&self, since_ms: i64) -> Result<SpendSummary, String> {
        self.with_connection(|connection| {
            let mut statement = connection
                .prepare(
                    "SELECT currency, COALESCE(SUM(amount_minor), 0), COUNT(*)
                     FROM activity_records
                     WHERE kind = 'external_action' AND updated_at_ms >= ?1
                       AND status = 'confirmed' AND amount_minor IS NOT NULL
                     GROUP BY currency ORDER BY currency",
                )
                .map_err(|error| error.to_string())?;
            let rows = statement
                .query_map([since_ms], |row| {
                    Ok(SpendTotal {
                        currency: row.get(0)?,
                        amount_minor: row.get(1)?,
                        confirmed_actions: row.get(2)?,
                    })
                })
                .map_err(|error| error.to_string())?;
            let totals = rows
                .collect::<Result<Vec<_>, _>>()
                .map_err(|error| error.to_string())?;
            Ok(SpendSummary {
                schema: "burin.external_action_spend_summary.v1",
                since_ms,
                totals,
            })
        })
    }

    fn with_connection<T>(
        &self,
        operation: impl FnOnce(&Connection) -> Result<T, String>,
    ) -> Result<T, String> {
        let connection = Connection::open(&self.path).map_err(|error| error.to_string())?;
        connection
            .busy_timeout(BUSY_TIMEOUT)
            .map_err(|error| error.to_string())?;
        operation(&connection)
    }

    /// Serialize the lifecycle before its first read, including absent rows.
    fn with_write_transaction<T>(
        &self,
        operation: impl FnOnce(&Connection) -> Result<T, String>,
    ) -> Result<T, String> {
        let mut connection = Connection::open(&self.path).map_err(|error| error.to_string())?;
        connection
            .busy_timeout(BUSY_TIMEOUT)
            .map_err(|error| error.to_string())?;
        let transaction = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|error| error.to_string())?;
        let result = operation(&transaction)?;
        transaction.commit().map_err(|error| error.to_string())?;
        Ok(result)
    }
}

fn same_external_action_identity(left: &ActivityRecord, right: &ActivityRecord) -> bool {
    left.action_id == right.action_id
        && left.intent_fingerprint == right.intent_fingerprint
        && left.provider == right.provider
        && left.capability == right.capability
        && left.operation == right.operation
        && left.environment == right.environment
        && left.summary == right.summary
        && left.external_spend == right.external_spend
        && left.requester == right.requester
}

#[derive(Debug)]
struct StoredActivity {
    kind: String,
    stable_key: String,
    updated_at_ms: i64,
    raw: String,
}

/// A permission decision's ledger-wide identity. `request_id` is a
/// per-session counter (`tc_1`, `tc_2`, ...), and this ledger is shared by
/// every session under one Burin home, so the session id is what makes the
/// key unique across the store; the bare request id collides with the first
/// tool call of any other session.
fn permission_stable_key(activity: &HarnToolPermissionActivityRecord) -> String {
    format!("{}/{}", activity.requester.session_id, activity.request_id)
}

/// Whether two records describe the same permission decision, ignoring the
/// event envelope (`id`, `occurred_at_ms`) so a re-emission of one decision
/// under a fresh event id reads as a replay, not a conflict.
fn permission_facts_match(
    left: &HarnToolPermissionActivityRecord,
    right: &HarnToolPermissionActivityRecord,
) -> bool {
    left.request_id == right.request_id
        && left.tool_name == right.tool_name
        && left.scope == right.scope
        && left.outcome == right.outcome
        && left.decider == right.decider
        && left.policy_evaluations == right.policy_evaluations
        && left.grant == right.grant
        && left.requester == right.requester
}

fn existing_activity_by_stable_key(
    connection: &Connection,
    kind: &str,
    stable_key: &str,
) -> Result<Option<StoredActivity>, String> {
    connection
        .query_row(
            "SELECT kind, stable_key, updated_at_ms, activity_json
             FROM activity_records WHERE kind = ?1 AND stable_key = ?2",
            [kind, stable_key],
            |row| {
                Ok(StoredActivity {
                    kind: row.get(0)?,
                    stable_key: row.get(1)?,
                    updated_at_ms: row.get(2)?,
                    raw: row.get(3)?,
                })
            },
        )
        .optional()
        .map_err(|error| error.to_string())
}

fn existing_activity(connection: &Connection, id: &str) -> Result<Option<StoredActivity>, String> {
    connection
        .query_row(
            "SELECT kind, stable_key, updated_at_ms, activity_json
             FROM activity_records WHERE activity_id = ?1",
            [id],
            |row| {
                Ok(StoredActivity {
                    kind: row.get(0)?,
                    stable_key: row.get(1)?,
                    updated_at_ms: row.get(2)?,
                    raw: row.get(3)?,
                })
            },
        )
        .optional()
        .map_err(|error| error.to_string())
}

fn create_activity_table(connection: &Connection) -> Result<(), String> {
    connection
        .execute_batch(
            "CREATE TABLE IF NOT EXISTS activity_records (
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
               WHERE amount_minor IS NOT NULL;",
        )
        .map_err(|error| error.to_string())
}

/// Put the ledger in WAL mode, waiting out a concurrent opener.
///
/// Switching a fresh database to WAL needs an exclusive lock, and SQLite
/// refuses that switch at once under contention ("database is locked")
/// instead of waiting on the busy timeout. Two workers that record their
/// first activity at the same moment hit exactly that. WAL is persistent, so
/// once any opener switched it there is nothing left to do; until then, retry
/// within the same bound the busy timeout sets for every other statement.
fn ensure_wal(connection: &Connection) -> Result<(), String> {
    let deadline = std::time::Instant::now() + BUSY_TIMEOUT;
    loop {
        let switched =
            connection.query_row("PRAGMA journal_mode=WAL", [], |row| row.get::<_, String>(0));
        match switched {
            Ok(mode) if mode.eq_ignore_ascii_case("wal") => return Ok(()),
            Ok(mode) => return Err(format!("the ledger cannot use WAL mode (got {mode})")),
            Err(rusqlite::Error::SqliteFailure(error, _))
                if error.code == rusqlite::ErrorCode::DatabaseBusy
                    && std::time::Instant::now() < deadline =>
            {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            Err(error) => return Err(error.to_string()),
        }
    }
}

fn migrate(connection: &Connection) -> Result<(), String> {
    ensure_wal(connection)?;
    connection
        .execute_batch("PRAGMA foreign_keys=ON;")
        .map_err(|error| error.to_string())?;
    // IMMEDIATE, not deferred. A deferred transaction reads the schema version
    // and then upgrades to a write; when another process (a second worker
    // starting at the same moment) committed in between, SQLite refuses the
    // upgrade with "database is locked" at once, without waiting on the busy
    // timeout. Taking the write lock first makes the busy timeout apply.
    let transaction =
        rusqlite::Transaction::new_unchecked(connection, TransactionBehavior::Immediate)
            .map_err(|error| error.to_string())?;
    transaction
        .execute_batch("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL);")
        .map_err(|error| error.to_string())?;
    let version: Option<i64> = transaction
        .query_row("SELECT version FROM schema_version LIMIT 1", [], |row| {
            row.get(0)
        })
        .optional()
        .map_err(|error| error.to_string())?;
    match version {
        Some(SCHEMA_VERSION) => create_activity_table(&transaction),
        Some(2) => migrate_v2(&transaction),
        Some(1) | None => migrate_v1(&transaction),
        Some(other) => Err(format!("unsupported external-action ledger schema {other}")),
    }?;
    transaction.commit().map_err(|error| error.to_string())
}

fn migrate_v1(connection: &Connection) -> Result<(), String> {
    create_v2_external_action_table(connection)?;
    if table_exists(connection, "external_action_receipts")? {
        let legacy = read_legacy_rows(connection)?;
        for row in legacy {
            let activity = row.into_activity()?;
            let raw = serde_json::to_string(&activity).map_err(|error| error.to_string())?;
            insert_v2_external_activity(connection, &activity, &raw)?;
        }
        connection
            .execute_batch("DROP TABLE external_action_receipts;")
            .map_err(|error| error.to_string())?;
    }
    connection
        .execute_batch("DELETE FROM schema_version;")
        .map_err(|error| error.to_string())?;
    connection
        .execute("INSERT INTO schema_version(version) VALUES (?1)", [2])
        .map_err(|error| error.to_string())?;
    migrate_v2(connection)
}

fn create_v2_external_action_table(connection: &Connection) -> Result<(), String> {
    connection
        .execute_batch(
            "CREATE TABLE IF NOT EXISTS external_action_activity (
               activity_id TEXT PRIMARY KEY,
               intent_fingerprint TEXT NOT NULL UNIQUE,
               status TEXT NOT NULL,
               updated_at_ms INTEGER NOT NULL,
               currency TEXT,
               amount_minor INTEGER,
               activity_json TEXT NOT NULL
             );",
        )
        .map_err(|error| error.to_string())
}

fn migrate_v2(connection: &Connection) -> Result<(), String> {
    create_activity_table(connection)?;
    if table_exists(connection, "external_action_activity")? {
        let mut statement = connection
            .prepare("SELECT activity_json FROM external_action_activity ORDER BY activity_id")
            .map_err(|error| error.to_string())?;
        let rows = statement
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(|error| error.to_string())?;
        let raw_rows = rows
            .collect::<Result<Vec<_>, _>>()
            .map_err(|error| error.to_string())?;
        drop(statement);
        for raw in raw_rows {
            let mut value: serde_json::Value =
                serde_json::from_str(&raw).map_err(|error| error.to_string())?;
            if value.get("kind").is_none() {
                value["kind"] = serde_json::Value::String("external_action".to_string());
            }
            let activity: ActivityRecord =
                serde_json::from_value(value).map_err(|error| error.to_string())?;
            validate_activity(&activity)?;
            let canonical = serde_json::to_string(&activity).map_err(|error| error.to_string())?;
            insert_external_activity(connection, &activity, &canonical)?;
        }
        connection
            .execute_batch("DROP TABLE external_action_activity;")
            .map_err(|error| error.to_string())?;
    }
    connection
        .execute_batch("DELETE FROM schema_version;")
        .map_err(|error| error.to_string())?;
    connection
        .execute(
            "INSERT INTO schema_version(version) VALUES (?1)",
            [SCHEMA_VERSION],
        )
        .map_err(|error| error.to_string())?;
    Ok(())
}

fn table_exists(connection: &Connection, table: &str) -> Result<bool, String> {
    connection
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
            [table],
            |row| row.get(0),
        )
        .map_err(|error| error.to_string())
}

fn insert_v2_external_activity(
    connection: &Connection,
    activity: &ActivityRecord,
    activity_json: &str,
) -> Result<(), String> {
    let money = activity.external_spend.as_ref();
    connection
        .execute(
            "INSERT INTO external_action_activity
               (activity_id, intent_fingerprint, status, updated_at_ms, currency, amount_minor,
                activity_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(activity_id) DO UPDATE SET
               status=excluded.status,
               updated_at_ms=excluded.updated_at_ms,
               currency=excluded.currency,
               amount_minor=excluded.amount_minor,
               activity_json=excluded.activity_json",
            params![
                activity.id,
                activity.intent_fingerprint,
                activity.status.as_str(),
                activity.updated_at_ms,
                money.map(|value| value.currency.as_str()),
                money.map(|value| value.amount_minor),
                activity_json,
            ],
        )
        .map_err(|error| error.to_string())?;
    Ok(())
}

struct ActivityRow<'a> {
    id: &'a str,
    kind: &'a str,
    stable_key: &'a str,
    status: &'a str,
    occurred_at_ms: i64,
    updated_at_ms: i64,
    currency: Option<&'a str>,
    amount_minor: Option<i64>,
    json: &'a str,
}

fn insert_external_activity(
    connection: &Connection,
    activity: &ActivityRecord,
    activity_json: &str,
) -> Result<(), String> {
    let money = activity.external_spend.as_ref();
    insert_activity_row(
        connection,
        ActivityRow {
            id: &activity.id,
            kind: "external_action",
            stable_key: &activity.intent_fingerprint,
            status: activity.status.as_str(),
            occurred_at_ms: activity.updated_at_ms,
            updated_at_ms: activity.updated_at_ms,
            currency: money.map(|value| value.currency.as_str()),
            amount_minor: money.map(|value| value.amount_minor),
            json: activity_json,
        },
    )
}

fn insert_activity_row(connection: &Connection, row: ActivityRow<'_>) -> Result<(), String> {
    connection
        .execute(
            "INSERT INTO activity_records
               (activity_id, kind, stable_key, status, occurred_at_ms, updated_at_ms, currency,
                amount_minor, activity_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
             ON CONFLICT(activity_id) DO UPDATE SET
               status=excluded.status,
               occurred_at_ms=excluded.occurred_at_ms,
               updated_at_ms=excluded.updated_at_ms,
               currency=excluded.currency,
               amount_minor=excluded.amount_minor,
               activity_json=excluded.activity_json",
            params![
                row.id,
                row.kind,
                row.stable_key,
                row.status,
                row.occurred_at_ms,
                row.updated_at_ms,
                row.currency,
                row.amount_minor,
                row.json,
            ],
        )
        .map_err(|error| error.to_string())?;
    Ok(())
}

#[derive(Debug)]
struct LegacyRow {
    receipt_id: String,
    intent_fingerprint: String,
    provider: String,
    capability: String,
    operation: String,
    environment: String,
    outcome: String,
    status: String,
    recorded_at_ms: i64,
    provider_action_id: Option<String>,
    evidence_refs: Vec<String>,
    money: Option<Money>,
    summary: String,
}

fn read_legacy_rows(connection: &Connection) -> Result<Vec<LegacyRow>, String> {
    let mut statement = connection
        .prepare(
            "SELECT receipt_id, intent_fingerprint, provider, capability, operation, environment,
                    outcome, status, recorded_at_ms, provider_action_id, evidence_refs_json,
                    currency, amount_minor, display_summary
             FROM external_action_receipts",
        )
        .map_err(|error| error.to_string())?;
    let rows = statement
        .query_map([], |row| {
            let evidence_json: String = row.get(10)?;
            let currency: Option<String> = row.get(11)?;
            let amount_minor: Option<i64> = row.get(12)?;
            Ok(LegacyRow {
                receipt_id: row.get(0)?,
                intent_fingerprint: row.get(1)?,
                provider: row.get(2)?,
                capability: row.get(3)?,
                operation: row.get(4)?,
                environment: row.get(5)?,
                outcome: row.get(6)?,
                status: row.get(7)?,
                recorded_at_ms: row.get(8)?,
                provider_action_id: row.get(9)?,
                evidence_refs: serde_json::from_str(&evidence_json).unwrap_or_default(),
                money: currency
                    .zip(amount_minor)
                    .map(|(currency, amount_minor)| Money {
                        currency,
                        amount_minor,
                    }),
                summary: row.get(13)?,
            })
        })
        .map_err(|error| error.to_string())?;
    rows.collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())
}

impl LegacyRow {
    fn into_activity(self) -> Result<ActivityRecord, String> {
        let outcome = parse_outcome(&self.outcome)?;
        let receipt_status = parse_receipt_status(&self.status)?;
        let activity_status = parse_activity_status(&self.status)?;
        let dispatch_attempted = matches!(
            outcome,
            HarnExternalActionOutcome::Confirmed
                | HarnExternalActionOutcome::Rejected
                | HarnExternalActionOutcome::Indeterminate
        );
        let next_action =
            if receipt_status == HarnExternalActionReceiptStatus::ReconciliationRequired {
                HarnExternalActionNextAction::Reconcile
            } else {
                HarnExternalActionNextAction::None
            };
        let receipt = ReceiptRecord {
            schema: "harn.external_action_receipt.v1".to_string(),
            id: self.receipt_id.clone(),
            action_id: self.receipt_id.clone(),
            effect_fingerprint: None,
            intent_fingerprint: self.intent_fingerprint.clone(),
            idempotency_key: format!("legacy:{}", self.receipt_id),
            provider: self.provider.clone(),
            capability: self.capability.clone(),
            operation: self.operation.clone(),
            environment: parse_environment(&self.environment)?,
            adapter_id: "legacy_import".to_string(),
            outcome,
            status: receipt_status,
            next_action,
            dispatch_attempted,
            recorded_at_ms: self.recorded_at_ms,
            provider_action_id: self.provider_action_id,
            evidence_refs: self.evidence_refs,
            error: None,
            reconciliation: None,
            disclosure: None,
            retry: None,
        };
        Ok(ActivityRecord {
            schema: "harn.external_action_activity.v1".to_string(),
            kind: HarnActivityKind::ExternalAction,
            id: format!("activity_legacy_{}", self.receipt_id),
            action_id: self.receipt_id,
            effect_fingerprint: None,
            intent_fingerprint: self.intent_fingerprint,
            provider: self.provider,
            capability: self.capability,
            operation: self.operation,
            environment: parse_environment(&self.environment)?,
            summary: self.summary,
            external_spend: self.money.map(|money| HarnExternalActionMoney {
                currency: money.currency,
                amount_minor: money.amount_minor,
            }),
            status: activity_status,
            updated_at_ms: self.recorded_at_ms,
            requester: ActivityRequester {
                actor: ActivityActor {
                    kind: "legacy".to_string(),
                    id: "local".to_string(),
                },
                agent_id: None,
                model_provider: None,
                model_id: None,
                session_id: None,
                run_id: None,
            },
            policy_evaluations: vec![],
            decision: None,
            authorization: None,
            disclosure: None,
            dispatch: ActivityDispatch {
                attempted: dispatch_attempted,
                adapter_id: Some("legacy_import".to_string()),
            },
            reconciliation: Some(ActivityReconciliation {
                attempted: false,
                status: if receipt_status == HarnExternalActionReceiptStatus::ReconciliationRequired
                {
                    HarnExternalActionReconciliationStatus::Indeterminate
                } else {
                    HarnExternalActionReconciliationStatus::NotNeeded
                },
                attempt_id: None,
                previous_receipt_id: None,
            }),
            receipt: Some(receipt),
            retry: None,
        })
    }
}

fn parse_outcome(value: &str) -> Result<HarnExternalActionOutcome, String> {
    match value {
        "confirmed" => Ok(HarnExternalActionOutcome::Confirmed),
        "denied" => Ok(HarnExternalActionOutcome::Denied),
        "failed_before_dispatch" => Ok(HarnExternalActionOutcome::FailedBeforeDispatch),
        "rejected" => Ok(HarnExternalActionOutcome::Rejected),
        "indeterminate" => Ok(HarnExternalActionOutcome::Indeterminate),
        _ => Err("legacy receipt outcome is invalid".to_string()),
    }
}

fn parse_receipt_status(value: &str) -> Result<HarnExternalActionReceiptStatus, String> {
    match value {
        "confirmed" => Ok(HarnExternalActionReceiptStatus::Confirmed),
        "denied" => Ok(HarnExternalActionReceiptStatus::Denied),
        "failed_before_dispatch" => Ok(HarnExternalActionReceiptStatus::FailedBeforeDispatch),
        "rejected" => Ok(HarnExternalActionReceiptStatus::Rejected),
        "reconciliation_required" => Ok(HarnExternalActionReceiptStatus::ReconciliationRequired),
        _ => Err("legacy receipt status is invalid".to_string()),
    }
}

fn parse_environment(value: &str) -> Result<HarnExternalActionEnvironment, String> {
    match value {
        "mock" => Ok(HarnExternalActionEnvironment::Mock),
        "test" => Ok(HarnExternalActionEnvironment::Test),
        "live" => Ok(HarnExternalActionEnvironment::Live),
        _ => Err("legacy receipt environment is invalid".to_string()),
    }
}

fn parse_activity_status(value: &str) -> Result<HarnExternalActionActivityStatus, String> {
    match value {
        "confirmed" => Ok(HarnExternalActionActivityStatus::Confirmed),
        "denied" => Ok(HarnExternalActionActivityStatus::Denied),
        "failed_before_dispatch" => Ok(HarnExternalActionActivityStatus::FailedBeforeDispatch),
        "rejected" => Ok(HarnExternalActionActivityStatus::Rejected),
        "reconciliation_required" => Ok(HarnExternalActionActivityStatus::ReconciliationRequired),
        _ => Err("legacy activity status is invalid".to_string()),
    }
}

fn validate_record_size(activity_json: &str) -> Result<(), String> {
    if activity_json.len() > 131_072 {
        return Err("activity record is too large".to_string());
    }
    Ok(())
}

fn validate_permission_activity(activity: &HarnToolPermissionActivityRecord) -> Result<(), String> {
    if activity.schema != "harn.tool_permission_activity.v1"
        || activity.kind != HarnActivityKind::ToolPermission
    {
        return Err("unsupported permission activity schema or kind".to_string());
    }
    for (field, value, maximum) in [
        ("id", activity.id.as_str(), 512),
        ("request_id", activity.request_id.as_str(), 512),
        ("tool_name", activity.tool_name.as_str(), 256),
        (
            "requester.session_id",
            activity.requester.session_id.as_str(),
            512,
        ),
    ] {
        validate_text(field, value, maximum)?;
    }
    if activity.scope.capabilities.len() > 64
        || activity.policy_evaluations.len() > 16
        || activity
            .scope
            .capabilities
            .iter()
            .any(|value| validate_text("scope.capability", value, 256).is_err())
    {
        return Err("permission activity scope or policy evidence is too large".to_string());
    }
    for evidence in &activity.policy_evaluations {
        if let Some(rule_id) = &evidence.rule_id {
            validate_text("policy.rule_id", rule_id, 256)?;
        }
        if evidence.risk_labels.len() > 32
            || evidence
                .risk_labels
                .iter()
                .any(|value| validate_text("policy.risk_label", value, 128).is_err())
        {
            return Err("permission activity risk evidence is too large".to_string());
        }
    }
    if let Some(grant) = &activity.grant {
        let consistent = matches!(
            (grant.scope.as_str(), grant.expires.as_str(), grant.reusable),
            ("once", "after_dispatch", false) | ("session", "session_end", false)
        );
        if !consistent {
            return Err("permission grant evidence is internally inconsistent".to_string());
        }
    }
    for (field, value) in [
        ("requester.agent_id", activity.requester.agent_id.as_deref()),
        (
            "requester.model_provider",
            activity.requester.model_provider.as_deref(),
        ),
        ("requester.model_id", activity.requester.model_id.as_deref()),
    ] {
        if let Some(value) = value {
            validate_text(field, value, 512)?;
        }
    }
    Ok(())
}

fn validate_activity(activity: &ActivityRecord) -> Result<(), String> {
    if activity.schema != "harn.external_action_activity.v1" {
        return Err("unsupported activity schema".to_string());
    }
    if activity.kind != HarnActivityKind::ExternalAction {
        return Err("activity kind is invalid".to_string());
    }
    for (field, value, maximum) in [
        ("id", activity.id.as_str(), 512),
        ("action_id", activity.action_id.as_str(), 256),
        (
            "intent_fingerprint",
            activity.intent_fingerprint.as_str(),
            256,
        ),
        ("provider", activity.provider.as_str(), 128),
        ("capability", activity.capability.as_str(), 128),
        ("operation", activity.operation.as_str(), 128),
        ("summary", activity.summary.as_str(), 1024),
        (
            "requester.actor.kind",
            activity.requester.actor.kind.as_str(),
            128,
        ),
        (
            "requester.actor.id",
            activity.requester.actor.id.as_str(),
            256,
        ),
    ] {
        validate_text(field, value, maximum)?;
    }
    if let Some(effect_fingerprint) = &activity.effect_fingerprint {
        validate_text("effect_fingerprint", effect_fingerprint, 256)?;
    }
    if activity.updated_at_ms < 0 {
        return Err("updated_at_ms must not be negative".to_string());
    }
    if activity.policy_evaluations.len() > 16 {
        return Err("too many policy evaluations".to_string());
    }
    for evaluation in &activity.policy_evaluations {
        validate_text("policy.reason_code", &evaluation.reason_code, 256)?;
        if let Some(policy_id) = &evaluation.policy_id {
            validate_text("policy.policy_id", policy_id, 256)?;
        }
    }
    for (field, value) in [
        ("requester.agent_id", activity.requester.agent_id.as_deref()),
        (
            "requester.model_provider",
            activity.requester.model_provider.as_deref(),
        ),
        ("requester.model_id", activity.requester.model_id.as_deref()),
        (
            "requester.session_id",
            activity.requester.session_id.as_deref(),
        ),
        ("requester.run_id", activity.requester.run_id.as_deref()),
    ] {
        if let Some(value) = value {
            validate_text(field, value, 512)?;
        }
    }
    if let Some(money) = &activity.external_spend {
        validate_money(money)?;
    }
    if let Some(decision) = &activity.decision {
        validate_text("decision.reason_code", &decision.reason_code, 256)?;
        if decision.decided_at_ms < 0 {
            return Err("decision time must not be negative".to_string());
        }
    }
    if let Some(authorization) = &activity.authorization {
        validate_text("authorization.method", authorization.method.as_str(), 128)?;
        validate_text(
            "authorization.authentication_assurance",
            authorization.authentication_assurance.as_str(),
            128,
        )?;
        if authorization.issued_at_ms < 0
            || authorization.expires_at_ms < authorization.issued_at_ms
        {
            return Err("authorization lifetime is invalid".to_string());
        }
    }
    if let Some(disclosure) = &activity.disclosure {
        validate_disclosure(disclosure)?;
    }
    if let Some(retry) = &activity.retry {
        validate_retry(retry)?;
    }
    if let Some(adapter_id) = &activity.dispatch.adapter_id {
        validate_text("dispatch.adapter_id", adapter_id, 256)?;
    }
    if let Some(reconciliation) = &activity.reconciliation {
        if let Some(attempt_id) = &reconciliation.attempt_id {
            validate_text("reconciliation.attempt_id", attempt_id, 256)?;
        }
        if let Some(previous_receipt_id) = &reconciliation.previous_receipt_id {
            validate_text(
                "reconciliation.previous_receipt_id",
                previous_receipt_id,
                512,
            )?;
        }
    }
    if let Some(receipt) = &activity.receipt {
        validate_receipt(receipt)?;
        if receipt.intent_fingerprint != activity.intent_fingerprint
            || receipt.action_id != activity.action_id
            || receipt
                .effect_fingerprint
                .as_deref()
                .unwrap_or(&receipt.intent_fingerprint)
                != activity
                    .effect_fingerprint
                    .as_deref()
                    .unwrap_or(&activity.intent_fingerprint)
            || receipt.provider != activity.provider
            || receipt.capability != activity.capability
            || receipt.operation != activity.operation
            || receipt.environment != activity.environment
            || receipt.status.as_str() != activity.status.as_str()
            || receipt.retry != activity.retry
        {
            return Err("receipt does not match its activity".to_string());
        }
        if receipt.dispatch_attempted != activity.dispatch.attempted {
            return Err("dispatch record does not match the receipt".to_string());
        }
    }
    Ok(())
}

fn validate_receipt(receipt: &ReceiptRecord) -> Result<(), String> {
    if receipt.schema != "harn.external_action_receipt.v1" {
        return Err("unsupported receipt schema".to_string());
    }
    for (field, value, maximum) in [
        ("receipt.id", receipt.id.as_str(), 512),
        ("receipt.action_id", receipt.action_id.as_str(), 256),
        (
            "receipt.idempotency_key",
            receipt.idempotency_key.as_str(),
            512,
        ),
        ("receipt.adapter_id", receipt.adapter_id.as_str(), 256),
    ] {
        validate_text(field, value, maximum)?;
    }
    if let Some(effect_fingerprint) = &receipt.effect_fingerprint {
        validate_text("receipt.effect_fingerprint", effect_fingerprint, 256)?;
    }
    if receipt.recorded_at_ms < 0 || receipt.evidence_refs.len() > 128 {
        return Err("receipt bounds are invalid".to_string());
    }
    let status_matches_outcome = matches!(
        (receipt.outcome, receipt.status),
        (
            HarnExternalActionOutcome::Confirmed,
            HarnExternalActionReceiptStatus::Confirmed
        ) | (
            HarnExternalActionOutcome::Denied,
            HarnExternalActionReceiptStatus::Denied
        ) | (
            HarnExternalActionOutcome::FailedBeforeDispatch,
            HarnExternalActionReceiptStatus::FailedBeforeDispatch
        ) | (
            HarnExternalActionOutcome::Rejected,
            HarnExternalActionReceiptStatus::Rejected
        ) | (
            HarnExternalActionOutcome::Indeterminate,
            HarnExternalActionReceiptStatus::ReconciliationRequired
        )
    );
    if !status_matches_outcome {
        return Err("receipt status does not match its outcome".to_string());
    }
    let dispatch_matches_outcome = match receipt.outcome {
        HarnExternalActionOutcome::Confirmed
        | HarnExternalActionOutcome::Rejected
        | HarnExternalActionOutcome::Indeterminate => receipt.dispatch_attempted,
        HarnExternalActionOutcome::Denied | HarnExternalActionOutcome::FailedBeforeDispatch => {
            !receipt.dispatch_attempted
        }
    };
    let next_action_matches_status =
        if receipt.status == HarnExternalActionReceiptStatus::ReconciliationRequired {
            receipt.next_action == HarnExternalActionNextAction::Reconcile
        } else {
            receipt.next_action == HarnExternalActionNextAction::None
        };
    if !dispatch_matches_outcome || !next_action_matches_status {
        return Err("receipt dispatch or recovery state is invalid".to_string());
    }
    if receipt
        .evidence_refs
        .iter()
        .any(|value| validate_text("evidence_ref", value, 1024).is_err())
    {
        return Err("evidence_refs are invalid".to_string());
    }
    if let Some(disclosure) = &receipt.disclosure {
        validate_disclosure(disclosure)?;
    }
    if let Some(retry) = &receipt.retry {
        validate_retry(retry)?;
        if retry.previous_action_id == receipt.action_id || retry.previous_receipt_id == receipt.id
        {
            return Err("external-action retry may not link to itself".to_string());
        }
    }
    if let Some(provider_action_id) = &receipt.provider_action_id {
        validate_text("receipt.provider_action_id", provider_action_id, 512)?;
    }
    if let Some(error) = &receipt.error {
        validate_text("receipt.error.kind", error.kind.as_str(), 128)?;
        validate_text("receipt.error.code", &error.code, 256)?;
        validate_text("receipt.error.message", &error.message, 1024)?;
    }
    Ok(())
}

fn validate_retry(retry: &crate::RetryLink) -> Result<(), String> {
    if retry.schema != "harn.external_action_retry_link.v1" {
        return Err("external-action retry lineage is invalid".to_string());
    }
    validate_text("retry.previous_action_id", &retry.previous_action_id, 256)?;
    validate_text("retry.previous_receipt_id", &retry.previous_receipt_id, 512)
}

fn validate_disclosure(disclosure: &crate::ActivityDisclosure) -> Result<(), String> {
    validate_text("disclosure.recipient", &disclosure.recipient, 300)?;
    validate_text("disclosure.purpose", &disclosure.purpose, 500)?;
    validate_text(
        "disclosure.authentication_assurance",
        disclosure.authentication_assurance.as_str(),
        128,
    )?;
    if disclosure.field_classes.is_empty() || disclosure.field_classes.len() > 6 {
        return Err("disclosure field classes are invalid".to_string());
    }
    Ok(())
}

fn validate_money(money: &HarnExternalActionMoney) -> Result<(), String> {
    if money.amount_minor < 0
        || money.currency.len() != 3
        || !money
            .currency
            .bytes()
            .all(|byte| byte.is_ascii_alphabetic())
    {
        return Err("external spend is invalid".to_string());
    }
    Ok(())
}

fn validate_text(field: &str, value: &str, maximum: usize) -> Result<(), String> {
    let normalized = value.trim();
    if normalized.is_empty()
        || normalized.len() > maximum
        || normalized.chars().any(char::is_control)
    {
        return Err(format!("{field} is invalid"));
    }
    Ok(())
}
