use burin_tui_protected_profile::{ProfileCipherKey, ProtectedProfile, ProtectedProfileStore};
use burin_tui_protocol::{HostResponder, HostResponse};
use serde_json::json;

use super::credentials::ProviderCredentialStore;
use super::private_file_transaction::FileTransaction;
use super::protected_profile::profile_key_account;
use super::tests::host_call;
use super::tests::test_env::credential_store_resolution;
use super::{BurinHostResponder, HostConfig, ProtectedProfileManager};

fn configured_host() -> (tempfile::TempDir, BurinHostResponder) {
    let dir = tempfile::tempdir().unwrap();
    let credential_path = dir.path().join("credentials.json");
    let profile_path = dir.path().join("protected-profile.enc");
    let key = ProfileCipherKey::generate().unwrap();
    let encoded = key.expose_base64_for_key_store();
    ProviderCredentialStore::file(&credential_path)
        .set(profile_key_account(), &encoded)
        .unwrap();
    let profile: ProtectedProfile = serde_json::from_value(json!({
        "schema": "burin.protected_profile.v1",
        "revision": 1,
        "legal_identity": {"given_name": "HostSentinelName", "family_name": "Traveler"},
        "birth_date": "1990-01-01",
        "contact_details": {"email": "host-sentinel@example.invalid", "phone": "+15550101000"}
    }))
    .unwrap();
    ProtectedProfileStore::new(&profile_path)
        .save(&key, &profile)
        .unwrap();
    let responder = BurinHostResponder::with_config(
        "/tmp",
        HostConfig {
            credential_store_path: Some(credential_path),
            protected_profile_path: Some(profile_path),
            ..HostConfig::default()
        },
    );
    (dir, responder)
}

fn disclosure_args(source: &str, environment: &str) -> serde_json::Value {
    json!({
        "request": {
            "intent_fingerprint": format!("sha256:{}", "a".repeat(64)),
            "provider": "duffel",
            "operation": "orders.create",
            "environment": environment,
            "recipient": "Duffel test mode",
            "purpose": "Create the exact approved test order.",
            "field_classes": ["legal_identity", "birth_date", "contact_details"],
            "source": source,
            "require_reauthentication": false
        },
        "authorization": {"method": "manual", "assurance": "session"}
    })
}

fn host_error(responder: &BurinHostResponder, name: &str, args: serde_json::Value) -> String {
    match responder.respond("host/call", &json!({"name": name, "args": args})) {
        HostResponse::Err { message, .. } => message,
        HostResponse::Ok(value) => panic!("expected host error, got {value}"),
    }
}

#[test]
fn status_projects_only_authenticated_field_classes() {
    let _store_env = credential_store_resolution();
    let (_dir, responder) = configured_host();
    let status = host_call(&responder, "protected_profile.status", json!({}));
    assert_eq!(status["exists"], true);
    assert_eq!(
        status["available_classes"],
        json!(["legal_identity", "birth_date", "contact_details"])
    );
    assert!(!status.to_string().contains("HostSentinelName"));
}

#[test]
fn authorized_disclosure_returns_only_the_requested_value_classes() {
    let _store_env = credential_store_resolution();
    let (_dir, responder) = configured_host();
    let disclosure = host_call(
        &responder,
        "protected_profile.disclose",
        disclosure_args("user_profile", "test"),
    );
    assert_eq!(disclosure["metadata"]["provider"], "duffel");
    assert_eq!(
        disclosure["protected_values"]["legal_identity"]["given_name"],
        "HostSentinelName"
    );
    assert!(disclosure["protected_values"]
        .get("travel_documents")
        .is_none());
}

#[test]
fn malformed_requests_and_live_fixtures_fail_without_sensitive_values() {
    let _store_env = credential_store_resolution();
    let (_dir, responder) = configured_host();
    let malformed = host_error(
        &responder,
        "protected_profile.disclose",
        json!({"unexpected": "HostSentinelName"}),
    );
    assert!(!malformed.contains("HostSentinelName"));

    let live_fixture = host_error(
        &responder,
        "protected_profile.disclose",
        disclosure_args("fictional_test_fixture", "live"),
    );
    assert!(live_fixture.contains("fictional test profile cannot be used for a live action"));
    assert!(!live_fixture.contains("HostSentinelName"));
}

#[test]
fn headless_reauthentication_requirement_fails_even_if_the_caller_claims_assurance() {
    let _store_env = credential_store_resolution();
    let (_dir, responder) = configured_host();
    let mut args = disclosure_args("user_profile", "test");
    args["request"]["require_reauthentication"] = json!(true);
    args["authorization"]["assurance"] = json!("os_reauthenticated");

    let error = host_error(&responder, "protected_profile.disclose", args);

    assert!(error.contains("Device authentication is unavailable"));
    assert!(!error.contains("HostSentinelName"));
}

#[test]
fn manager_owns_key_creation_and_deletion() {
    let _store_env = credential_store_resolution();
    let dir = tempfile::tempdir().unwrap();
    let credential_path = dir.path().join("credentials.json");
    let profile_path = dir.path().join("protected-profile.enc");
    let manager = ProtectedProfileManager::new(&profile_path, Some(&credential_path)).unwrap();
    let profile: ProtectedProfile = serde_json::from_value(json!({
        "schema": "burin.protected_profile.v1",
        "revision": 1,
        "legal_identity": {"given_name": "ManagerSentinel", "family_name": "Traveler"}
    }))
    .unwrap();

    manager.save(&profile).unwrap();
    assert!(manager.status().unwrap().exists);
    assert!(!std::fs::read_to_string(&profile_path)
        .unwrap()
        .contains("ManagerSentinel"));
    assert!(ProviderCredentialStore::file(&credential_path)
        .get(profile_key_account())
        .unwrap()
        .is_some());

    assert!(manager.delete().unwrap());
    assert!(!profile_path.exists());
    assert!(ProviderCredentialStore::file(&credential_path)
        .get(profile_key_account())
        .unwrap()
        .is_none());
}

#[test]
fn profile_transaction_serializes_key_and_envelope_mutations() {
    use std::sync::mpsc;
    use std::time::Duration;

    let dir = tempfile::tempdir().unwrap();
    let profile_path = dir.path().join("protected-profile.enc");
    let first = FileTransaction::private(&profile_path);
    let second = FileTransaction::private(&profile_path);
    assert_eq!(
        first.path(),
        dir.path()
            .join("protected-profile.enc.lock.sqlite3")
            .as_path()
    );

    let (first_entered_tx, first_entered_rx) = mpsc::channel();
    let (release_first_tx, release_first_rx) = mpsc::channel();
    let first_thread = std::thread::spawn(move || {
        first
            .with_lock(
                || {
                    first_entered_tx.send(()).unwrap();
                    release_first_rx.recv().unwrap();
                    Ok::<(), std::io::Error>(())
                },
                std::convert::identity,
            )
            .unwrap();
    });
    first_entered_rx
        .recv_timeout(Duration::from_secs(10))
        .unwrap();

    let (second_started_tx, second_started_rx) = mpsc::channel();
    let (second_entered_tx, second_entered_rx) = mpsc::channel();
    let second_thread = std::thread::spawn(move || {
        second_started_tx.send(()).unwrap();
        second
            .with_lock(
                || {
                    second_entered_tx.send(()).unwrap();
                    Ok::<(), std::io::Error>(())
                },
                std::convert::identity,
            )
            .unwrap();
    });
    second_started_rx
        .recv_timeout(Duration::from_secs(10))
        .unwrap();
    assert!(second_entered_rx
        .recv_timeout(Duration::from_millis(100))
        .is_err());
    release_first_tx.send(()).unwrap();
    second_entered_rx
        .recv_timeout(Duration::from_secs(10))
        .unwrap();
    first_thread.join().unwrap();
    second_thread.join().unwrap();

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(dir.path().join("protected-profile.enc.lock.sqlite3"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
    }
}
