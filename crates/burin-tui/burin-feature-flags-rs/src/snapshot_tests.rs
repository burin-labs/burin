use super::*;
use std::time::Duration;

const CACHE: &str = r#"{
    "evaluated_at": "2026-05-27T00:00:00Z",
    "context": {},
    "flags": {
        "cache.only": { "variant": "enabled", "source": "rollout" },
        "shared": { "variant": "server", "source": "override" }
    }
}"#;
const OVERLAY: &str = r#"{"shared":"local-variant","local.only":true}"#;

fn evaluated_at() -> SystemTime {
    SystemTime::from(OffsetDateTime::parse("2026-05-27T00:00:00Z", &Rfc3339).expect("fixture date"))
}

#[test]
fn requested_flags_come_from_the_overlay_and_refused_input_is_not_an_empty_request() {
    let cache = CACHE.replace("rollout", "local");
    let snapshot = FeatureFlagSnapshot::from_contents(Some(&cache), Some(OVERLAY), evaluated_at());
    let requested = snapshot.requested();
    assert!(requested.valid);
    assert_eq!(requested.variants.len(), 2);
    assert_eq!(requested.variants["local.only"], "on");
    assert!(!requested.variants.contains_key("cache.only"));

    let refused = FeatureFlagSnapshot::from_contents(
        Some(CACHE),
        Some(r#"{"local.only":true,"bad":7}"#),
        evaluated_at(),
    );
    assert!(!refused.requested().valid);
    assert!(refused.requested().variants.is_empty());
    assert!(refused.is_enabled("cache.only"));

    let absent = FeatureFlagSnapshot::from_contents(Some(CACHE), None, evaluated_at());
    assert!(absent.requested().valid);
    assert!(absent.requested().variants.is_empty());
}

#[test]
fn cache_response_validation_requires_a_complete_payload_before_replacement() {
    assert!(
        parse_cache_response(CACHE).is_ok(),
        "known response must be admitted"
    );
    for invalid in [
        "{}",
        r#"{"evaluated_at":"2026-05-27T00:00:00Z"}"#,
        r#"{"flags":{}}"#,
        r#"{"evaluated_at":"2026-05-27T00:00:00Z","flags":[]}"#,
        r#"{"evaluated_at":"2026-05-27T00:00:00Z","flags":{"x":{"variant":"on","source":"unknown"}}}"#,
    ] {
        assert!(
            parse_cache_response(invalid).is_err(),
            "invalid response admitted"
        );
    }
    let invalid_date = CACHE.replace("2026-05-27T00:00:00Z", "invalid-date");
    assert!(matches!(
        parse_cache_response(&invalid_date),
        Err(FlagCacheDisposition::InvalidTimestamp)
    ));
}

#[test]
fn dispositions_distinguish_accepted_empty_missing_and_refused_inputs() {
    let ready = FeatureFlagSnapshot::from_contents(Some(CACHE), Some(OVERLAY), evaluated_at());
    assert_eq!(ready.cache_disposition(), FlagCacheDisposition::Ready);
    assert_eq!(ready.overlay_disposition(), FlagOverlayDisposition::Ready);
    assert_eq!(
        ready.resolved().len(),
        3,
        "known nonempty sources must be reached"
    );

    let empty = FeatureFlagSnapshot::from_contents(
        Some(r#"{"evaluated_at":"2026-05-27T00:00:00Z","flags":{}}"#),
        Some("{}"),
        evaluated_at(),
    );
    assert!(empty.resolved().is_empty());
    assert_eq!(empty.cache_disposition(), FlagCacheDisposition::Ready);
    assert_eq!(empty.overlay_disposition(), FlagOverlayDisposition::Ready);

    let missing = FeatureFlagSnapshot::from_contents(None, None, evaluated_at());
    assert_eq!(missing.cache_disposition(), FlagCacheDisposition::Missing);
    assert_eq!(
        missing.overlay_disposition(),
        FlagOverlayDisposition::Missing
    );
    let invalid_date = CACHE.replace("2026-05-27T00:00:00Z", "invalid-date");
    for (raw, now, expected) in [
        ("malformed", evaluated_at(), FlagCacheDisposition::Malformed),
        (
            invalid_date.as_str(),
            evaluated_at(),
            FlagCacheDisposition::InvalidTimestamp,
        ),
        (
            CACHE,
            evaluated_at() + Duration::from_secs(901),
            FlagCacheDisposition::Stale,
        ),
        (
            CACHE,
            evaluated_at() - Duration::from_secs(301),
            FlagCacheDisposition::Future,
        ),
    ] {
        let refused = FeatureFlagSnapshot::from_contents(Some(raw), Some(r#"{"local":17}"#), now);
        assert!(refused.resolved().is_empty());
        assert_eq!(refused.cache_disposition(), expected);
        assert_eq!(
            refused.overlay_disposition(),
            FlagOverlayDisposition::Malformed
        );
    }
}

#[test]
fn bytes_snapshot_reaches_cache_overlay_and_caller_fallback() {
    let snapshot = FeatureFlagSnapshot::from_contents(Some(CACHE), Some(OVERLAY), evaluated_at());
    let resolved = snapshot.resolved();
    assert_eq!(
        resolved.len(),
        3,
        "a nonempty cache and overlay must be reached"
    );
    assert_eq!(resolved["cache.only"].source, FlagSource::Rollout);
    assert!(snapshot.is_enabled("cache.only"));
    assert_eq!(resolved["shared"].variant, "local-variant");
    assert_eq!(resolved["shared"].source, FlagSource::Local);
    assert!(snapshot.is_enabled("local.only"));
    assert_eq!(
        resolved.keys().map(String::as_str).collect::<Vec<_>>(),
        vec!["cache.only", "local.only", "shared"]
    );
    assert!(!resolved.contains_key("absent"));
    assert_eq!(
        snapshot.variant("absent", "caller-default"),
        FlagValue {
            variant: "caller-default".into(),
            source: FlagSource::Default
        }
    );
}

#[test]
fn cache_refusals_leave_local_overrides_and_do_not_admit_server_values() {
    let policy = cache_policy();
    let oldest = evaluated_at() + Duration::from_secs(policy.maximum_cache_age_seconds);
    let newest = evaluated_at() - Duration::from_secs(policy.maximum_future_skew_seconds);
    for now in [oldest, newest] {
        let admitted = FeatureFlagSnapshot::from_contents(Some(CACHE), Some(OVERLAY), now);
        assert!(
            admitted.is_enabled("cache.only"),
            "inclusive freshness limit"
        );
        assert_eq!(admitted.resolved().len(), 3);
    }

    let invalid_date = CACHE.replace("2026-05-27T00:00:00Z", "invalid-date");
    for (cache, now) in [
        (Some(CACHE), oldest + Duration::from_secs(1)),
        (Some(CACHE), newest - Duration::from_secs(1)),
        (Some(invalid_date.as_str()), evaluated_at()),
        (Some("malformed-json"), evaluated_at()),
        (None, evaluated_at()),
    ] {
        let refused = FeatureFlagSnapshot::from_contents(cache, Some(OVERLAY), now);
        assert_eq!(
            refused.resolved().len(),
            2,
            "only the known local keys survive"
        );
        assert!(refused.is_enabled("local.only"));
        assert_eq!(refused.variant("shared", "off").source, FlagSource::Local);
        let server = refused.variant("cache.only", "refused");
        assert_eq!(server.variant, "refused");
        assert_eq!(server.source, FlagSource::Default);
    }
}

#[test]
fn invalid_overlay_refuses_the_whole_overlay_without_discarding_cache() {
    let known_local = FeatureFlagSnapshot::from_contents(
        Some(CACHE),
        Some(r#"{"local.only":true}"#),
        evaluated_at(),
    );
    assert!(
        known_local.is_enabled("local.only"),
        "known overlay must be reached first"
    );
    for overlay in [
        r#"{"local.only":true,"bad":17}"#,
        r#"{"local.only":true,"bad":null}"#,
        r#"["local.only"]"#,
        "malformed-json",
    ] {
        let refused =
            FeatureFlagSnapshot::from_contents(Some(CACHE), Some(overlay), evaluated_at());
        assert_eq!(refused.resolved().len(), 2);
        assert!(refused.is_enabled("cache.only"));
        assert_eq!(refused.variant("shared", "off").variant, "server");
        assert_eq!(
            refused.variant("shared", "off").source,
            FlagSource::Override
        );
        assert!(!refused.is_enabled("local.only"));
    }
}

#[test]
fn filesystem_refresh_uses_the_snapshot_resolver_and_keeps_existing_change_semantics() {
    let dir = tempfile::tempdir().expect("fixture directory");
    let cache_path = dir.path().join("flags.json");
    let overlay_path = dir.path().join("flags.local.json");
    fs::write(&cache_path, CACHE).expect("cache fixture");
    fs::write(&overlay_path, OVERLAY).expect("overlay fixture");
    let mut files =
        FeatureFlags::with_paths_and_clock(cache_path.clone(), overlay_path.clone(), evaluated_at);
    let snapshot = FeatureFlagSnapshot::from_contents(Some(CACHE), Some(OVERLAY), evaluated_at());
    assert_eq!(
        files.resolved().len(),
        3,
        "production file reader must reach known facts"
    );
    assert_eq!(files.resolved(), snapshot.resolved());
    assert!(!files.refresh(), "unchanged files must stay unchanged");

    // An invalid member still refuses the entire overlay through the real adapter.
    let invalid = r#"{"local.only":true,"bad":17}"#;
    fs::write(&overlay_path, invalid).expect("invalid overlay fixture");
    assert!(
        files.is_enabled("local.only"),
        "existing snapshot stays frozen until refresh"
    );
    assert!(files.refresh());
    let refused = FeatureFlagSnapshot::from_contents(Some(CACHE), Some(invalid), evaluated_at());
    assert_eq!(files.resolved(), refused.resolved());
    assert!(!files.is_enabled("local.only"));
    assert!(!files.refresh());

    fs::remove_file(&cache_path).expect("remove cache fixture");
    assert!(files.refresh());
    assert!(
        files.resolved().is_empty(),
        "a measured removal clears the old cache"
    );
    assert!(!files.is_enabled("cache.only"));
    assert!(!files.refresh());
}
