use std::fs;

use serde_json::json;

use super::*;

const SENTINEL_NAME: &str = "SentinelSensitiveName";
const SENTINEL_EMAIL: &str = "sentinel-sensitive@example.invalid";

fn profile() -> ProtectedProfile {
    serde_json::from_value(json!({
        "schema": PROFILE_SCHEMA,
        "revision": 3,
        "legal_identity": {"given_name": SENTINEL_NAME, "family_name": "Traveler"},
        "birth_date": "1992-02-29",
        "contact_details": {"email": SENTINEL_EMAIL, "phone": "+15550101000"}
    }))
    .unwrap()
}

fn request(source: DisclosureSource) -> DisclosureRequest {
    DisclosureRequest {
        intent_fingerprint: format!("sha256:{}", "a".repeat(64)),
        provider: "duffel".to_string(),
        operation: "orders.create".to_string(),
        environment: ExternalActionEnvironment::Test,
        recipient: "Duffel test mode".to_string(),
        purpose: "Create the exact approved test order.".to_string(),
        field_classes: vec![
            ProtectedFieldClass::LegalIdentity,
            ProtectedFieldClass::BirthDate,
            ProtectedFieldClass::ContactDetails,
        ],
        source,
        require_reauthentication: false,
    }
}

fn authorization() -> DisclosureAuthorization {
    DisclosureAuthorization {
        method: DisclosureAuthorizationMethod::Manual,
        assurance: AuthenticationAssurance::Session,
    }
}

#[test]
fn encrypted_store_round_trip_never_writes_plaintext() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("protected-profile.json.enc");
    let store = ProtectedProfileStore::new(&path);
    let key = ProfileCipherKey::generate().unwrap();

    store.save(&key, &profile()).unwrap();

    let bytes = fs::read(&path).unwrap();
    let encoded = String::from_utf8(bytes).unwrap();
    assert!(!encoded.contains(SENTINEL_NAME));
    assert!(!encoded.contains(SENTINEL_EMAIL));
    assert_eq!(store.export(&key).unwrap(), profile());
    assert_eq!(
        store.status(Some(&key)).unwrap().available_classes,
        vec![
            ProtectedFieldClass::LegalIdentity,
            ProtectedFieldClass::BirthDate,
            ProtectedFieldClass::ContactDetails,
        ]
    );
}

#[test]
fn explicit_export_is_private_and_never_overwrites() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProtectedProfileStore::new(dir.path().join("profile.enc"));
    let key = ProfileCipherKey::generate().unwrap();
    store.save(&key, &profile()).unwrap();
    let target = dir.path().join("profile-export.json");

    store.export_to(&key, &target).unwrap();
    let exported = fs::read_to_string(&target).unwrap();
    assert!(exported.contains(SENTINEL_NAME));
    assert!(store.export_to(&key, &target).is_err());
    assert_eq!(fs::read_to_string(&target).unwrap(), exported);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(target).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
}

#[test]
fn decrypts_cross_language_aes_gcm_fixture() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("interop.enc");
    fs::write(&path, INTEROP_ENVELOPE).unwrap();
    let key =
        ProfileCipherKey::from_base64("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=").unwrap();
    let profile = ProtectedProfileStore::new(path).export(&key).unwrap();
    assert_eq!(
        profile.legal_identity.unwrap().given_name,
        "InteropSentinel"
    );
}

const INTEROP_ENVELOPE: &str = r#"{"schema":"burin.protected_profile_envelope.v1","algorithm":"AES-256-GCM","revision":3,"field_classes":["legal_identity","birth_date","contact_details"],"nonce":"AAECAwQFBgcICQoL","ciphertext":"PCCleK2Ar3qve7XpxJsRA62m9VuEHjwIXQO69W8GZtttdYCKnuM+ugbBCYT77kdWzGNToXi6xr1e+3VwfIabmplIv1jpqgQGdSLPALDhb4VdqPNAPw0nDY+S7p8dns3kpZ01xIhjrnvzdVLLFxtAEt9FWIm3t0TsKJMyv6CbQizZO3Ky3IivMnyEapsf63X7BNnTBxgjqmigfYsYlKaIjefI+nCdnqUS1EHngf3l69r0ougYqcIdyACtr7cxoM+SfjzmnyO0uL9WOrqCmG379IkRlhMfOpjaQKSv8nF5v8tzE+SNm106HUFcoKM2kaOL3CgYpoN3"}"#;

#[test]
fn wrong_key_and_altered_ciphertext_fail_closed() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("protected-profile.json.enc");
    let store = ProtectedProfileStore::new(&path);
    let key = ProfileCipherKey::generate().unwrap();
    store.save(&key, &profile()).unwrap();

    assert_eq!(
        store.export(&ProfileCipherKey::generate().unwrap()),
        Err(ProfileError::Encryption)
    );
    let mut envelope: serde_json::Value =
        serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    envelope["revision"] = json!(99);
    fs::write(&path, serde_json::to_vec(&envelope).unwrap()).unwrap();
    assert_eq!(store.status(Some(&key)), Err(ProfileError::Encryption));

    store.save(&key, &profile()).unwrap();
    let mut envelope: serde_json::Value =
        serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    envelope["ciphertext"] = json!("AAAA");
    fs::write(&path, serde_json::to_vec(&envelope).unwrap()).unwrap();
    assert_eq!(store.export(&key), Err(ProfileError::Encryption));
}

#[test]
fn disclosure_is_exact_and_debug_output_is_redacted() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProtectedProfileStore::new(dir.path().join("profile.enc"));
    let key = ProfileCipherKey::generate().unwrap();
    store.save(&key, &profile()).unwrap();

    let disclosure = store
        .disclose(
            Some(&key),
            &request(DisclosureSource::UserProfile),
            DisclosurePolicy::default(),
            authorization(),
        )
        .unwrap();

    assert_eq!(disclosure.metadata.field_classes.len(), 3);
    let debug = format!("{disclosure:?} {key:?}");
    assert!(!debug.contains(SENTINEL_NAME));
    assert!(!debug.contains(SENTINEL_EMAIL));
    assert!(debug.contains("[REDACTED]"));
}

#[test]
fn missing_fields_fail_before_disclosure_with_plain_guidance() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProtectedProfileStore::new(dir.path().join("profile.enc"));
    let key = ProfileCipherKey::generate().unwrap();
    store.save(&key, &profile()).unwrap();
    let mut request = request(DisclosureSource::UserProfile);
    request
        .field_classes
        .push(ProtectedFieldClass::TravelDocuments);

    let error = store
        .disclose(
            Some(&key),
            &request,
            DisclosurePolicy::default(),
            authorization(),
        )
        .unwrap_err();

    assert_eq!(
        error,
        ProfileError::MissingFields(vec![ProtectedFieldClass::TravelDocuments])
    );
    assert!(error
        .to_string()
        .starts_with("Add the missing protected profile fields"));
}

#[test]
fn fictional_fixture_is_explicit_and_cannot_satisfy_live_action() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProtectedProfileStore::new(dir.path().join("profile.enc"));
    let fixture = store
        .disclose(
            None,
            &request(DisclosureSource::FictionalTestFixture),
            DisclosurePolicy::default(),
            DisclosureAuthorization {
                method: DisclosureAuthorizationMethod::TestFixture,
                assurance: AuthenticationAssurance::None,
            },
        )
        .unwrap();
    assert_eq!(
        fixture.metadata.source,
        DisclosureSource::FictionalTestFixture
    );

    let mut live = request(DisclosureSource::FictionalTestFixture);
    live.environment = ExternalActionEnvironment::Live;
    assert_eq!(
        store.disclose(
            None,
            &live,
            DisclosurePolicy::default(),
            DisclosureAuthorization {
                method: DisclosureAuthorizationMethod::TestFixture,
                assurance: AuthenticationAssurance::None,
            },
        ),
        Err(ProfileError::FixtureForLiveAction)
    );
}

#[test]
fn managed_policy_can_require_reauthentication_or_manual_disclosure() {
    let dir = tempfile::tempdir().unwrap();
    let store = ProtectedProfileStore::new(dir.path().join("profile.enc"));
    let key = ProfileCipherKey::generate().unwrap();
    store.save(&key, &profile()).unwrap();
    let request = request(DisclosureSource::UserProfile);

    assert_eq!(
        store.disclose(
            Some(&key),
            &request,
            DisclosurePolicy {
                require_reauthentication: true,
                forbid_automatic_disclosure: false,
            },
            authorization(),
        ),
        Err(ProfileError::ReauthenticationRequired)
    );
    assert_eq!(
        store.disclose(
            Some(&key),
            &request,
            DisclosurePolicy {
                require_reauthentication: false,
                forbid_automatic_disclosure: true,
            },
            DisclosureAuthorization {
                method: DisclosureAuthorizationMethod::AdversarialAuto,
                assurance: AuthenticationAssurance::Session,
            },
        ),
        Err(ProfileError::AutomaticDisclosureForbidden)
    );
}

#[test]
fn duplicate_classes_and_unknown_fields_are_rejected_at_io_seams() {
    let mut duplicate = request(DisclosureSource::UserProfile);
    duplicate
        .field_classes
        .push(ProtectedFieldClass::LegalIdentity);
    assert_eq!(
        duplicate.validate(),
        Err(ProfileError::InvalidRequest(
            "protected field classes must not repeat"
        ))
    );

    let malformed = json!({
        "schema": PROFILE_SCHEMA,
        "revision": 1,
        "birth_date": "1990-01-01",
        "unexpected": "must fail"
    });
    assert!(serde_json::from_value::<ProtectedProfile>(malformed).is_err());
}

#[test]
fn deletion_is_idempotent_and_removes_the_encrypted_envelope() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("profile.enc");
    let store = ProtectedProfileStore::new(&path);
    let key = ProfileCipherKey::generate().unwrap();
    store.save(&key, &profile()).unwrap();

    assert!(store.delete().unwrap());
    assert!(!path.exists());
    assert!(!store.delete().unwrap());
}
