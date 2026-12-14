use std::collections::HashMap;
use std::time::{Duration, UNIX_EPOCH};

use burin_feature_flags::{FeatureFlagSnapshot, FlagValue, ENABLED_VARIANTS};
pub use burin_feature_flags::{FlagCacheDisposition, FlagOverlayDisposition, FlagSource};

#[uniffi::remote(Enum)]
enum FlagSource {
    Rollout,
    Override,
    Default,
    Disabled,
    Local,
}

#[uniffi::remote(Enum)]
enum FlagCacheDisposition {
    Missing,
    Ready,
    Malformed,
    InvalidTimestamp,
    Stale,
    Future,
}

#[uniffi::remote(Enum)]
enum FlagOverlayDisposition {
    Missing,
    Ready,
    Malformed,
}

#[derive(uniffi::Record)]
pub struct ResolvedFeatureFlag {
    pub variant: String,
    pub source: FlagSource,
    pub enabled: bool,
}

#[derive(uniffi::Record)]
pub struct ResolvedFeatureFlagSnapshot {
    pub values: HashMap<String, ResolvedFeatureFlag>,
    pub requested_variants: HashMap<String, String>,
    pub requests_valid: bool,
    pub cache_disposition: FlagCacheDisposition,
    pub overlay_disposition: FlagOverlayDisposition,
}

impl From<FlagValue> for ResolvedFeatureFlag {
    fn from(value: FlagValue) -> Self {
        Self {
            enabled: value.is_on(),
            variant: value.variant,
            source: value.source,
        }
    }
}

#[derive(uniffi::Record)]
pub struct FeatureFlagReadPolicy {
    pub refresh_interval_seconds: u64,
    pub maximum_cache_age_seconds: u64,
    pub maximum_future_skew_seconds: u64,
    pub enabled_variants: Vec<String>,
}

#[uniffi::export]
pub fn feature_flag_read_policy() -> FeatureFlagReadPolicy {
    let cache = burin_feature_flags::cache_policy();
    FeatureFlagReadPolicy {
        refresh_interval_seconds: cache.refresh_interval_seconds,
        maximum_cache_age_seconds: cache.maximum_cache_age_seconds,
        maximum_future_skew_seconds: cache.maximum_future_skew_seconds,
        enabled_variants: ENABLED_VARIANTS
            .iter()
            .map(|value| (*value).into())
            .collect(),
    }
}

#[uniffi::export]
pub fn feature_flag_cache_response_is_valid(raw: String) -> bool {
    burin_feature_flags::parse_cache_response(&raw).is_ok()
}

#[uniffi::export]
pub fn resolve_feature_flag_snapshot(
    cache: Option<String>,
    overlay: Option<String>,
    observed_at_unix_ms: i64,
) -> ResolvedFeatureFlagSnapshot {
    let elapsed = Duration::from_millis(observed_at_unix_ms.unsigned_abs());
    let observed_at = if observed_at_unix_ms < 0 {
        UNIX_EPOCH - elapsed
    } else {
        UNIX_EPOCH + elapsed
    };
    let snapshot =
        FeatureFlagSnapshot::from_contents(cache.as_deref(), overlay.as_deref(), observed_at);
    let requested = snapshot.requested();
    ResolvedFeatureFlagSnapshot {
        values: snapshot
            .resolved()
            .into_iter()
            .map(|(key, value)| (key, value.into()))
            .collect(),
        requested_variants: requested.variants.into_iter().collect(),
        requests_valid: requested.valid,
        cache_disposition: snapshot.cache_disposition(),
        overlay_disposition: snapshot.overlay_disposition(),
    }
}
