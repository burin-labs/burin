use super::*;
use harn_session_store::{AppendEvent, CreateSession, ReadRange, SessionEventKind};

/// Virtual time: sleeping advances it, nothing waits.
struct FakeClock(std::cell::Cell<Instant>);

impl FakeClock {
    fn new() -> Self {
        Self(std::cell::Cell::new(Instant::now()))
    }

    fn now(&self) -> Instant {
        self.0.get()
    }

    fn advance(&self, duration: Duration) {
        self.0.set(self.0.get() + duration);
    }
}

impl LeaseClock for &FakeClock {
    fn now(&self) -> Instant {
        FakeClock::now(self)
    }

    fn sleep(&mut self, duration: Duration) {
        self.advance(duration);
    }
}

// A sibling test's pre-exec child can retain a file-lock descriptor.
// Create these real leases in a fresh process before testing their release.
rusty_fork::rusty_fork_test! {
    #![rusty_fork(timeout_ms = 30_000)]

    #[test]
    fn ordinary_admission_retries_an_observed_maintenance_lease_then_keeps_redaction() {
        assert_observed_maintenance_retry_keeps_redaction(false);
    }

    #[test]
    fn ordinary_admission_retries_until_the_last_maintenance_clone_releases() {
        assert_observed_maintenance_retry_keeps_redaction(true);
    }
}

fn assert_observed_maintenance_retry_keeps_redaction(hold_clone: bool) {
    let root = tempfile::tempdir().expect("root");
    let database = root.path().join("session-store.sqlite");
    let mut maintenance =
        Some(open_canonical_store_for_maintenance(&database).expect("maintenance"));
    let mut retained_clone = hold_clone.then(|| maintenance.as_ref().expect("held").clone());
    let mut attempts = 0;
    let mut observed_contentions = 0;
    let clock = FakeClock::new();
    let store = open_with_lease_budget_on(
        || {
            attempts += 1;
            let result = SqliteSessionStore::open_with_hooks(&database, burin_store_hooks());
            if result.is_err() {
                assert!(matches!(
                    &result,
                    Err(StoreError::Contention {
                        kind: StoreContention::MaintenanceActive,
                        ..
                    })
                ));
                observed_contentions += 1;
            }
            if attempts == 1 {
                assert!(
                    result.is_err(),
                    "the real maintenance lease must be observed"
                );
                // Release only after the real opener observed the incompatible
                // descriptor. No sleep or scheduling guess establishes it.
                drop(maintenance.take());
            }
            if hold_clone && attempts == 2 {
                assert!(result.is_err(), "the retained clone still owns maintenance");
                drop(retained_clone.take());
            }
            result
        },
        StoreOpenAdmission::Ordinary,
        &mut &clock,
    )
    .expect("the observed transient lease must not prevent reopening");
    // The contract bounds typed contention, not the number of OS lock polls.
    // A clone forces a second observed contention before the successful open.
    let minimum_attempts = if hold_clone { 3 } else { 2 };
    assert!(attempts >= minimum_attempts);
    assert_eq!(observed_contentions, attempts - 1);
    let session = block_on(store.create(CreateSession::default())).expect("session");
    block_on(store.append(
        &session.id,
        AppendEvent::new(
            SessionEventKind::Message,
            serde_json::json!({"text": "Authorization: Bearer synthetic-admission-secret"}),
        ),
    ))
    .expect("append");
    drop(store);
    // Read without the host redactor, so read-time defense cannot conceal a
    // failure to redact before persistence.
    let persisted = SqliteSessionStore::open(&database).expect("unhooked verification reader");
    let events = block_on(persisted.read(&session.id, ReadRange::default())).expect("read");
    let text = serde_json::to_string(&events).expect("events");
    assert!(!text.contains("synthetic-admission-secret"));
    assert!(text.contains("[redacted]"));
}

#[test]
fn a_slow_first_open_does_not_spend_the_contention_budget() {
    let root = tempfile::tempdir().expect("root");
    let database = root.path().join("session-store.sqlite");
    let clock = FakeClock::new();
    let mut attempts = 0;
    let store = open_with_lease_budget_on(
        || {
            attempts += 1;
            if attempts == 1 {
                // The first open consumes twice the budget before it observes
                // the lease.
                clock.advance(SESSION_LEASE_BUDGET * 2);
                return Err(StoreError::Contention {
                    kind: StoreContention::MaintenanceActive,
                    message: "observed after a slow open".into(),
                });
            }
            SqliteSessionStore::open_with_hooks(&database, burin_store_hooks())
        },
        StoreOpenAdmission::Ordinary,
        &mut &clock,
    )
    .expect("contention observed late still earns its retry");
    assert_eq!(attempts, 2);
    drop(store);
}

#[test]
fn a_slow_first_maintenance_open_keeps_its_entry_budget() {
    let clock = FakeClock::new();
    let mut attempts = 0;
    let result = open_with_lease_budget_on(
        || {
            attempts += 1;
            clock.advance(SESSION_LEASE_BUDGET * 2);
            Err(StoreError::Contention {
                kind: StoreContention::ProjectLeaseHeld,
                message: "observed after a slow maintenance open".into(),
            })
        },
        StoreOpenAdmission::Maintenance,
        &mut &clock,
    );
    assert!(matches!(
        result,
        Err(StoreError::Contention {
            kind: StoreContention::ProjectLeaseHeld,
            ..
        })
    ));
    assert_eq!(attempts, 1);
}

#[test]
fn canonical_opener_reports_a_maintenance_lease_still_held_after_the_budget() {
    let root = tempfile::tempdir().expect("root");
    let database = root.path().join("session-store.sqlite");
    let maintenance = open_canonical_store_for_maintenance(&database).expect("maintenance");
    let clock = FakeClock::new();
    let started = clock.now();
    let result = open_with_lease_budget_on(
        || SqliteSessionStore::open_with_hooks(&database, burin_store_hooks()),
        StoreOpenAdmission::Ordinary,
        &mut &clock,
    );
    assert!(matches!(
        result,
        Err(StoreError::Contention {
            kind: StoreContention::MaintenanceActive,
            ..
        })
    ));
    assert!(clock.now() - started >= SESSION_LEASE_BUDGET);
    drop(maintenance);
    open_canonical_store(&database).expect("release permits the next ordinary open");
}

#[test]
fn ordinary_admission_does_not_retry_other_typed_contention() {
    for kind in [
        StoreContention::DatabaseBusy,
        StoreContention::DatabaseLocked,
        StoreContention::ProjectLeaseHeld,
    ] {
        let mut attempts = 0;
        let result = open_with_lease_budget(
            || {
                attempts += 1;
                Err(StoreError::Contention {
                    kind,
                    message: "typed non-maintenance failure".into(),
                })
            },
            StoreOpenAdmission::Ordinary,
        );
        assert!(
            matches!(result, Err(StoreError::Contention { kind: observed, .. }) if observed == kind)
        );
        assert_eq!(attempts, 1);
    }
}

#[test]
fn malformed_database_failure_is_not_retried_or_replaced() {
    let root = tempfile::tempdir().expect("root");
    let database = root.path().join("session-store.sqlite");
    std::fs::write(&database, b"not a sqlite database").expect("malformed fixture");
    let mut attempts = 0;
    let result = open_with_lease_budget(
        || {
            attempts += 1;
            SqliteSessionStore::open_with_hooks(&database, burin_store_hooks())
        },
        StoreOpenAdmission::Ordinary,
    );
    assert!(matches!(result, Err(StoreError::Backend(_))));
    assert_eq!(attempts, 1);
    assert_eq!(
        std::fs::read(&database).expect("fixture"),
        b"not a sqlite database"
    );
}
