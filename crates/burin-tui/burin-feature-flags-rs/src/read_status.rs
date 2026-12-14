use std::collections::HashMap;
use std::time::{Duration, SystemTime};

use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

use super::{cache_policy, FlagCachePayload, OverlayEntry};

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum FlagCacheDisposition {
    #[default]
    Missing,
    Ready,
    Malformed,
    InvalidTimestamp,
    Stale,
    Future,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum FlagOverlayDisposition {
    #[default]
    Missing,
    Ready,
    Malformed,
}

pub(super) fn parse_cache(
    raw: &str,
    now: SystemTime,
) -> Result<FlagCachePayload, FlagCacheDisposition> {
    let (payload, evaluated_at) = parse_response(raw)?;
    let now = OffsetDateTime::from(now);
    let policy = cache_policy();
    if evaluated_at < now - Duration::from_secs(policy.maximum_cache_age_seconds) {
        return Err(FlagCacheDisposition::Stale);
    }
    if evaluated_at > now + Duration::from_secs(policy.maximum_future_skew_seconds) {
        return Err(FlagCacheDisposition::Future);
    }
    Ok(payload)
}

pub(super) fn parse_response(
    raw: &str,
) -> Result<(FlagCachePayload, OffsetDateTime), FlagCacheDisposition> {
    let payload: FlagCachePayload =
        serde_json::from_str(raw).map_err(|_| FlagCacheDisposition::Malformed)?;
    let evaluated_at = OffsetDateTime::parse(&payload.evaluated_at, &Rfc3339)
        .map_err(|_| FlagCacheDisposition::InvalidTimestamp)?;
    Ok((payload, evaluated_at))
}

pub(super) fn resolve_overlay(
    raw: Option<&str>,
) -> (HashMap<String, OverlayEntry>, FlagOverlayDisposition) {
    match raw.map(serde_json::from_str) {
        None => (HashMap::new(), FlagOverlayDisposition::Missing),
        Some(Ok(values)) => (values, FlagOverlayDisposition::Ready),
        Some(Err(_)) => (HashMap::new(), FlagOverlayDisposition::Malformed),
    }
}
